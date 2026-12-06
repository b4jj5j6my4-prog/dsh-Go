#!/usr/bin/env bash
# 将云端无签名归档签为 TrollStore 可安装的 IPA。
set -euo pipefail
: "${RUNNER_TEMP:?}"
trap 'echo "::error title=TrollStore packaging::failed at line $LINENO" >&2' ERR
source_app="$RUNNER_TEMP/Runner.xcarchive/Products/Applications/Runner.app"
stage="$RUNNER_TEMP/trollstore-ipa"
[[ -f "$source_app/Runner" ]] || { echo 'Runner archive missing' >&2; exit 1; }
mkdir -p "$stage/Payload"
cp -R "$source_app" "$stage/Payload/"
app="$stage/Payload/Runner.app"
# 从内向外签名。扩展与主程序各自使用原有共享权限。
for framework in "$app/Frameworks/"*.framework; do
  codesign --force --sign - "$framework"
done
codesign --force --sign - --entitlements startup-fix/apelin/entitlements/CompanionWidget.plist "$app/PlugIns/CompanionWidget.appex"
codesign --force --sign - --entitlements startup-fix/apelin/entitlements/ShareExtension.plist "$app/PlugIns/ShareExtension.appex"
codesign --force --sign - --entitlements startup-fix/apelin/entitlements/Runner.plist "$app"
codesign --verify --deep --strict --all-architectures "$app"
for target in "$app" "$app/PlugIns/CompanionWidget.appex" "$app/PlugIns/ShareExtension.appex"; do
  name="$(basename "$target")"
  codesign --verify --strict --all-architectures "$target"
  codesign -d --entitlements - --xml "$target" > "$RUNNER_TEMP/$name-entitlements.plist"
done
python3 - "$RUNNER_TEMP" "$app" <<'PY'
import pathlib, plistlib, sys
root, app = map(pathlib.Path, sys.argv[1:])
def load(path):
    with path.open('rb') as stream:
        return plistlib.load(stream)
shared = 'io.github.ccch1mneyyy.dshgo.companion-widget'
group = ['group.io.github.ccch1mneyyy.dshgo']
runner = load(root / 'Runner.app-entitlements.plist')
widget = load(root / 'CompanionWidget.appex-entitlements.plist')
share = load(root / 'ShareExtension.appex-entitlements.plist')
assert load(app / 'Info.plist')['CFBundleIdentifier'] == 'io.github.ccch1mneyyy.dshgo'
assert runner['com.apple.security.application-groups'] == group
assert share['com.apple.security.application-groups'] == group
assert shared in runner['keychain-access-groups']
assert shared in widget['keychain-access-groups']
PY
(cd "$stage" && /usr/bin/ditto -c -k --keepParent Payload "$RUNNER_TEMP/DSH-Go-TrollStore.ipa")
shasum -a 256 "$RUNNER_TEMP/DSH-Go-TrollStore.ipa"
