import 'dart:async';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/download_manager/services/archive_extractor.dart';
import 'package:path/path.dart' as p;

void main() {
  test('plugin conflict leaves no loose mods or plugins behind', () async {
    final dir = await Directory.systemTemp.createTemp('kyber_plugins_');
    addTearDown(() => dir.delete(recursive: true));
    final plugins = await dir.createTemp('plugins_');
    final existing = File(p.join(plugins.path, 'duplicate.dll'));
    await existing.writeAsString('original');
    final extractor = ArchiveExtractor(
      basePath: dir.path,
      pluginsPath: plugins.path,
    );
    final source = File(p.join(dir.path, 'mods.zip'));
    const profile = 'StarWarsBattlefrontII';
    // Frosty v1 gameplay header with no resources.
    final mod = [
      ...'FROSTY\x00\x01'.codeUnits,
      1, ...List.filled(15, 0),
      profile.length, ...profile.codeUnits,
      ...List.filled(4, 0),
      ...'Demo\x00Author\x00Gameplay\x001\x00Description\x00'.codeUnits,
      ...List.filled(4, 0),
    ];
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('demo.fbmod', mod))
      ..addFile(ArchiveFile.bytes('new.dll', [1]))
      ..addFile(ArchiveFile.bytes('sub/duplicate.dll', [2]));
    await source.writeAsBytes(ZipEncoder().encode(archive));
    final result = await extractor.extract(source.path);
    expect(result.success, isFalse);
    expect(result.error, contains('Already installed'));
    expect(await existing.readAsString(), 'original');
    expect(await source.exists(), isTrue);
    expect(await dir.list().length, 2);
    expect(await plugins.list().length, 1);

    await existing.delete();
    // A second installer claims the remaining DLL after the first copy.
    final other = File(p.join(plugins.path, 'new.dll'));
    File? concurrent;
    final interrupted = await IOOverrides.runZoned(
      () => extractor.extract(source.path),
      createDirectory: (path) {
        if (p.equals(path, plugins.path) &&
            concurrent == null &&
            existing.existsSync() != other.existsSync()) {
          concurrent = existing.existsSync() ? other : existing;
          concurrent!.writeAsStringSync('concurrent');
        }
        return Zone.root.run(() => Directory(path));
      },
    );
    expect(interrupted.success, isFalse);
    expect(await concurrent!.readAsString(), 'concurrent');
    expect(await plugins.list().length, 1);
    expect(await dir.list().length, 2);
    await concurrent!.delete();

    final retry = await extractor.extract(source.path);
    expect(retry.success, isTrue);
    expect(retry.pluginsInstalled, 2);
    expect(await File(p.join(dir.path, 'demo.fbmod')).readAsBytes(), mod);
    expect(await existing.readAsBytes(), [2]);
  });

  test(
    'corrupt archives and filename conflicts leave library and source intact',
    () async {
      final dir = await Directory.systemTemp.createTemp('kyber_mod_import_');
      addTearDown(() => dir.delete(recursive: true));
      final extractor = ArchiveExtractor(basePath: dir.path);
      final source = File(p.join(dir.path, 'mods.ZIP'));
      final original = File(p.join(dir.path, 'demo.fbmod'));
      await original.writeAsString('original');
      for (final name in [
        'demo.fbmod',
        'invalid.FBMOD',
        'broken.FBCOLLECTION',
      ]) {
        final archive = Archive()
          ..addFile(ArchiveFile.bytes(name, List.filled(32, 0)));
        await source.writeAsBytes(ZipEncoder().encode(archive));
        final result = await extractor.extract(source.path);
        expect(result.success, isFalse);
        if (name == 'demo.fbmod')
          expect(result.error, contains('Already installed'));
        expect(await original.readAsString(), 'original');
        expect(await source.exists(), isTrue);
        expect(await dir.list().length, 2);
      }
    },
  );
}
