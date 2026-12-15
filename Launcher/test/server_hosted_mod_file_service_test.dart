import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/download_manager/services/server_hosted_mod_file_service.dart';
import 'package:path/path.dart' as p;

void main() {
  const service = ServerHostedModFileService();
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('kyber_mod_install_test_');
  });

  tearDown(() {
    tempDir.deleteSync(recursive: true);
  });

  test('promotes a verified partial file and removes the old backup', () async {
    final finalFile = File(p.join(tempDir.path, 'mod.fbmod'))
      ..writeAsStringSync('old');
    final partialFile = File(
      '${finalFile.path}${ServerHostedModFileService.partialSuffix}',
    )..writeAsStringSync('new');

    await service.promote(partialFile: partialFile, finalFile: finalFile);

    expect(finalFile.readAsStringSync(), 'new');
    expect(partialFile.existsSync(), isFalse);
    expect(
      File(
        '${finalFile.path}${ServerHostedModFileService.backupSuffix}',
      ).existsSync(),
      isFalse,
    );
  });

  test('recovers an interrupted replacement before a new download', () async {
    final finalFile = File(p.join(tempDir.path, 'mod.fbmod'));
    final backupFile = File(
      '${finalFile.path}${ServerHostedModFileService.backupSuffix}',
    )..writeAsStringSync('recover-me');
    File(
      '${finalFile.path}${ServerHostedModFileService.partialSuffix}',
    ).writeAsStringSync('stale-partial');

    final recovered = await service.prepare(finalFile);

    expect(recovered, isTrue);
    expect(finalFile.readAsStringSync(), 'recover-me');
    expect(backupFile.existsSync(), isFalse);
    expect(
      File(
        '${finalFile.path}${ServerHostedModFileService.partialSuffix}',
      ).existsSync(),
      isFalse,
    );
  });

  test('refuses to promote an unrelated partial file', () async {
    final finalFile = File(p.join(tempDir.path, 'mod.fbmod'));
    final partialFile = File(p.join(tempDir.path, 'other.partial'))
      ..writeAsStringSync('untrusted');

    await expectLater(
      service.promote(partialFile: partialFile, finalFile: finalFile),
      throwsArgumentError,
    );
    expect(partialFile.existsSync(), isTrue);
    expect(finalFile.existsSync(), isFalse);
  });
}
