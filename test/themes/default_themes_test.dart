import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/app_config.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/stack_theme.dart';
import 'package:stackwallet/themes/theme_service.dart';
import 'package:stackwallet/utilities/stack_file_system.dart';

import '../support/isar_test_utils.dart';

/// The default themes of a Stack Wallet build, which the build links to
/// assets/default_themes.
const _bundled = 'asset_sources/default_themes/stack_wallet';

const _addedCoins = ['zcash', 'grin'];

Map<String, dynamic> _themeJson(Archive archive) => jsonDecode(
  utf8.decode(archive.findFile('theme.json')!.content as List<int>),
) as Map<String, dynamic>;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final themeIds = [
    'light',
    if (AppConfig.hasFeature(AppFeature.themeSelection)) 'dark',
  ];
  final previousThemesDir = StackFileSystem.themesDir;
  final loaded = <String>[];
  late Directory directory;
  late Isar isar;

  setUpAll(initializeTestIsar);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('default_themes_');
    isar = await Isar.open(
      [StackThemeSchema],
      directory: directory.path,
      name: 'default-themes',
      inspector: false,
    );
    await MainDB.instance.initMainDB(mock: isar);
    ThemeService.instance.init(MainDB.instance);
    StackFileSystem.themesDir = Directory('${directory.path}/themes');

    loaded.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (message) async {
          final key = utf8.decode(
            message!.buffer.asUint8List(
              message.offsetInBytes,
              message.lengthInBytes,
            ),
          );
          loaded.add(key);
          const prefix = 'assets/default_themes/';
          if (!key.startsWith(prefix)) return null;
          final file = File('$_bundled/${key.substring(prefix.length)}');
          return ByteData.sublistView(file.readAsBytesSync());
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', null);
    StackFileSystem.themesDir = previousThemesDir;
    await isar.close();
    await directory.delete(recursive: true);
  });

  StackTheme installed(String themeId) =>
      ThemeService.instance.getTheme(themeId: themeId)!;

  // The installed files of a coin's icon, image and secondary image.
  List<File> coinFiles(String themeId, String coin) {
    final assets = installed(themeId).assetsV3!;
    return [
      for (final string in [
        assets.coinIconsString,
        assets.coinImagesString,
        assets.coinSecondaryImagesString,
      ])
        File(
          '${StackFileSystem.themesDir!.path}/'
          '${(jsonDecode(string) as Map)[coin]}',
        ),
    ];
  }

  test('a first start installs the default themes with the Zcash and Grin '
      'coin colours and images', () async {
    await ThemeService.instance.checkDefaultThemesOnStartup();

    expect(loaded, [
      for (final id in themeIds) 'assets/default_themes/$id.zip',
    ]);
    for (final id in themeIds) {
      expect(await ThemeService.instance.verifyInstalled(themeId: id), isTrue);
      final colors = jsonDecode(installed(id).coinColorsJsonString) as Map;
      for (final coin in _addedCoins) {
        expect(colors[coin], isNotNull, reason: '$id $coin');
        for (final file in coinFiles(id, coin)) {
          expect(file.existsSync(), isTrue, reason: file.path);
        }
      }
    }
  });

  test('a later start leaves the default themes as they are', () async {
    await ThemeService.instance.checkDefaultThemesOnStartup();
    final removed = coinFiles('light', 'zcash').first..deleteSync();
    loaded.clear();

    await ThemeService.instance.checkDefaultThemesOnStartup();

    // The bundled themes are not older than the version the app asks for,
    // or every start would install them again.
    expect(loaded, isEmpty);
    expect(removed.existsSync(), isFalse);
  });

  test('a start replaces a default theme that is older than the bundled '
      'one', () async {
    await ThemeService.instance.checkDefaultThemesOnStartup();
    final versions = {for (final id in themeIds) id: installed(id).version!};
    // As installed by the app before Zcash and Grin were added to the themes.
    for (final id in themeIds) {
      final archive = ZipDecoder().decodeBytes(
        File('$_bundled/$id.zip').readAsBytesSync(),
      );
      final json = _themeJson(archive)..['version'] = 18;
      await isar.writeTxn(
        () => isar.stackThemes.put(StackTheme.fromJson(json: json)),
      );
      expect(installed(id).version, 18);
    }
    loaded.clear();

    await ThemeService.instance.checkDefaultThemesOnStartup();

    expect(loaded, [
      for (final id in themeIds) 'assets/default_themes/$id.zip',
    ]);
    for (final id in themeIds) {
      expect(installed(id).version, versions[id]);
      expect(versions[id], greaterThan(18));
    }
  });

  test(
    'a start installs a default theme again when its files are gone',
    () async {
      await ThemeService.instance.checkDefaultThemesOnStartup();
      File('${StackFileSystem.themesDir!.path}/light/theme.json').deleteSync();
      expect(
        await ThemeService.instance.verifyInstalled(themeId: 'light'),
        isFalse,
      );
      loaded.clear();

      await ThemeService.instance.checkDefaultThemesOnStartup();

      expect(loaded, ['assets/default_themes/light.zip']);
      expect(
        await ThemeService.instance.verifyInstalled(themeId: 'light'),
        isTrue,
      );
    },
  );

  test('every bundled default theme has the Zcash and Grin coin colours and '
      'images, at one version', () {
    // Campfire's theme has neither coin.
    final zips = [
      for (final app in ['stack_wallet', 'stack_duo'])
        for (final id in ['light', 'dark'])
          File('asset_sources/default_themes/$app/$id.zip'),
    ];

    final versions = <int>{};
    for (final zip in zips) {
      final archive = ZipDecoder().decodeBytes(zip.readAsBytesSync());
      final json = _themeJson(archive);
      versions.add(json['version'] as int);
      final colors = (json['colors'] as Map)['coin'] as Map;
      for (final coin in _addedCoins) {
        expect(colors[coin], isNotNull, reason: '${zip.path} colour $coin');
      }
      final coins = (json['assets'] as Map)['coins'] as Map;
      for (final kind in ['icons', 'images', 'secondaries']) {
        for (final coin in _addedCoins) {
          final path = (coins[kind] as Map)[coin] as String?;
          expect(path, isNotNull, reason: '${zip.path} $kind $coin');
          expect(
            archive.findFile('assets/$path'),
            isNotNull,
            reason: '${zip.path} assets/$path',
          );
        }
      }
    }
    expect(versions, hasLength(1));
  });
}
