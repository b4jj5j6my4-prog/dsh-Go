import 'dart:async';

import 'package:dsh_app/launch/startup_trace.dart';
import 'package:dsh_app/state/android_features.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _secure = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final stalled in <String?>[null, 'read', 'readAll', 'both']) {
    testWidgets('iOS settings loads with stalled credential operation: $stalled', (tester) async {
      SharedPreferences.setMockInitialValues({'theme_mode': 'dark'});
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final originalLimit = StartupTrace.limit;
      StartupTrace.limit = const Duration(milliseconds: 100);
      StartupTrace.reset();
      final pending = <String, Completer<Object?>>{};
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_secure, (call) async {
        calls.add(call.method);
        if (call.method == stalled || (stalled == 'both' && call.method != 'write')) {
          final reply = Completer<Object?>();
          pending[call.method] = reply;
          return reply.future;
        }
        return switch (call.method) {
          'read' => 'synthetic-existing-key',
          'readAll' => <String, String>{'provider_key_custom': 'synthetic-provider-key'},
          'write' => null,
          _ => throw StateError('Unexpected credential operation ${call.method}'),
        };
      });
      final container = ProviderContainer(overrides: [operatingSystemProvider.overrideWithValue('ios')]);
      addTearDown(() {
        container.dispose();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(_secure, null);
        StartupTrace.limit = originalLimit;
        StartupTrace.reset();
      });

      try {
        container.read(settingsProvider);
        for (var i = 0; i < 20 && !container.read(settingsProvider).loaded; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        final settings = container.read(settingsProvider);
        expect(settings.loaded, isTrue);
        expect(settings.themeMode, ThemeMode.dark);
        expect(settings.apiKey, stalled == 'read' || stalled == 'both' ? '' : 'synthetic-existing-key');
        expect(settings.customProviderIds, stalled == 'readAll' || stalled == 'both' ? isEmpty : {'custom'});
        expect(calls, ['read', 'readAll']);

        // Timed-out native replies must not overwrite credentials entered later.
        await container.read(settingsProvider.notifier).setApiKey('synthetic-new-key');
        for (final entry in pending.entries) {
          entry.value.complete(entry.key == 'read' ? 'synthetic-late-key' : <String, String>{});
        }
        await tester.pump();
        expect(container.read(settingsProvider).apiKey, 'synthetic-new-key');
        expect(container.read(settingsProvider).loaded, isTrue);
      } finally {
        // Flutter checks platform overrides before addTearDown callbacks run.
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }
}
