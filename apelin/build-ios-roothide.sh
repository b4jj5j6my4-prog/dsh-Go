#!/bin/sh
set -eu

: "${APELIN_PACKAGE_DIR:?run this through apelin_project_build}"
: "${APELIN_PROJECT_ROOT:?}" "${APELIN_BOOTSTRAP:?}" "${APELIN_ARCHITECTURE:?}"
: "${APELIN_BUILD_ID:?}" "${TMPDIR:?}"
: "${APELIN_PREFIX?}"

if [ "$APELIN_BOOTSTRAP" != "roothide" ]; then
  echo "dsh-Go iOS package supports RootHide only" >&2
  exit 1
fi
if [ "$APELIN_ARCHITECTURE" != "iphoneos-arm64e" ]; then
  echo "unexpected package architecture: $APELIN_ARCHITECTURE" >&2
  exit 1
fi

ipa="$APELIN_PROJECT_ROOT/dsh-go-startup-fixed.ipa"
expected_sha256="efbf999e0ce8baffd0e9cd00e1fa1f776c081057d9c29068cc19b250dbf5b93c"
if [ ! -f "$ipa" ]; then
  echo "missing upstream unsigned IPA: $ipa" >&2
  exit 1
fi
actual_sha256="$(sha256sum "$ipa" | awk '{print $1}')"
if [ "$actual_sha256" != "$expected_sha256" ]; then
  echo "upstream IPA SHA-256 mismatch" >&2
  exit 1
fi

stage="$(mktemp -d "${TMPDIR:?}dsh-go-stage.XXXXXX")"
unpack="$(mktemp -d "${TMPDIR:?}dsh-go-unpack.XXXXXX")"
cleanup() {
  rm -rf -- "${stage:?}" "${unpack:?}"
}
trap cleanup EXIT HUP INT TERM

unzip -q "$ipa" -d "$unpack"
source_app="$unpack/Payload/Runner.app"
if [ ! -x "$source_app/Runner" ]; then
  echo "invalid IPA: Runner executable is missing" >&2
  exit 1
fi

app="$stage/Applications/DSHGo.app"
mkdir -p "$stage/Applications" "$stage/DEBIAN"
cp -R "$source_app" "$app"
rm -rf -- "$app/_CodeSignature" "$app/embedded.mobileprovision"

sign_plain() {
  binary="$1"
  if [ ! -f "$binary" ]; then
    echo "missing Mach-O for signing: $binary" >&2
    exit 1
  fi
  ldid -S "$binary"
}

for binary in \
  "$app/Frameworks/objective_c.framework/objective_c" \
  "$app/Frameworks/DshFlock.framework/DshFlock" \
  "$app/Frameworks/sqlite3.framework/sqlite3" \
  "$app/Frameworks/Flutter.framework/Flutter" \
  "$app/Frameworks/WebRTC.framework/WebRTC" \
  "$app/Frameworks/DshGuest.framework/DshGuest" \
  "$app/Frameworks/DshNodeHost.framework/DshNodeHost" \
  "$app/Frameworks/DshRequireBuiltin.framework/DshRequireBuiltin" \
  "$app/Frameworks/SherpaOnnxC.framework/SherpaOnnxC" \
  "$app/Frameworks/DshGuestBridge.framework/DshGuestBridge" \
  "$app/Frameworks/App.framework/App" \
  "$app/Frameworks/NodeMobile.framework/NodeMobile"
do
  sign_plain "$binary"
done

ldid -S"$APELIN_PROJECT_ROOT/apelin/entitlements/CompanionWidget.plist" \
  "$app/PlugIns/CompanionWidget.appex/CompanionWidget"
ldid -S"$APELIN_PROJECT_ROOT/apelin/entitlements/ShareExtension.plist" \
  "$app/PlugIns/ShareExtension.appex/ShareExtension"
ldid -S"$APELIN_PROJECT_ROOT/apelin/entitlements/Runner.plist" "$app/Runner"

cat > "$stage/DEBIAN/control" <<EOF
Package: io.github.ccch1mneyyy.dshgo
Name: DSH Go
Version: 1.7.0-1
Architecture: $APELIN_ARCHITECTURE
Depends: roothide, firmware (>= 15.0)
Maintainer: ccch1mneyyy
Author: ccch1mneyyy
Description: DeepSeek Harness mobile client and embedded iOS runtime
Section: Applications
Priority: optional
EOF

find "$app" -type d -exec chmod 0755 {} +
chmod 0755 \
  "$app/Runner" \
  "$app/PlugIns/CompanionWidget.appex/CompanionWidget" \
  "$app/PlugIns/ShareExtension.appex/ShareExtension"

dpkg-deb -b --root-owner-group "$stage" \
  "$APELIN_PACKAGE_DIR/io.github.ccch1mneyyy.dshgo_1.7.0-1_${APELIN_ARCHITECTURE}.deb"
