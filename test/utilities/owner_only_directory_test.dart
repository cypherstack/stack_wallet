import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/utilities/owner_only_directory.dart';

void main() {
  final unix = Platform.isLinux || Platform.isMacOS;
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('owner_only_');
  });
  tearDown(() async {
    debugChmod = null;
    await root.delete(recursive: true);
  });

  int mode(String path) => FileStat.statSync(path).mode & 0x1FF;

  Future<void> setMode(String path, String octal) async {
    final r = await Process.run('chmod', [octal, path]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
  }

  test('a new directory is owner-only', () async {
    final dir = await createOwnerOnlyDirectory(p.join(root.path, 'a', 'b'));
    expect(mode(dir.path), 0x1C0);
  }, skip: !unix);

  test('a refused mode change is accepted only for an owner-only '
      'directory', () async {
    debugChmod = (_, _) => -1;
    final locked = Directory(p.join(root.path, 'locked'))..createSync();
    await setMode(locked.path, '700');
    await createOwnerOnlyDirectory(locked.path);

    final open = Directory(p.join(root.path, 'open'))..createSync();
    await setMode(open.path, '755');
    await expectLater(
      createOwnerOnlyDirectory(open.path),
      throwsA(isA<FileSystemException>()),
    );
  }, skip: !unix);
}
