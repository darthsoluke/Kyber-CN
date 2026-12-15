import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/download_manager/services/archive_extractor.dart';
import 'package:path/path.dart' as p;

void main() {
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
