import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/pages/settings_views/global_settings_view/stack_backup_views/auto_backup_view.dart';
import 'package:stackwallet/providers/global/locale_provider.dart';
import 'package:stackwallet/providers/global/prefs_provider.dart';
import 'package:stackwallet/services/locale_service.dart';
import 'package:stackwallet/themes/stack_colors.dart';
import 'package:stackwallet/themes/theme_providers.dart';
import 'package:stackwallet/utilities/enums/backup_frequency_type.dart';
import 'package:stackwallet/utilities/prefs.dart';

import '../../sample_data/theme_json.dart';

class _Locale extends LocaleService {
  @override
  String get locale => 'en_US@decimal=,;group=.';
}

class _Prefs extends ChangeNotifier implements Prefs {
  @override
  bool get isAutoBackupEnabled => true;

  @override
  String? get autoBackupLocation => '/tmp/backup.swb';

  @override
  BackupFrequencyType get backupFrequencyType =>
      BackupFrequencyType.everyAppStart;

  @override
  DateTime? get lastAutoBackup => DateTime(2024);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('custom number formats do not break the backup date', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final theme = StackTheme.fromJson(json: lightThemeJsonMap);
    final container = ProviderContainer(
      overrides: [
        prefsChangeNotifierProvider.overrideWithValue(_Prefs()),
        localeServiceChangeNotifierProvider.overrideWithValue(_Locale()),
        themeProvider.overrideWithProvider(
          StateProvider<StackTheme>((ref) => theme),
        ),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: ThemeData(
            extensions: [StackColors.fromStackColorTheme(theme)],
          ),
          home: const AutoBackupView(),
        ),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.textContaining('Backed up'), findsOneWidget);
  });
}
