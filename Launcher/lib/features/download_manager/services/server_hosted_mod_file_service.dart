import 'dart:io';

class ServerHostedModFileService {
  const ServerHostedModFileService();

  static const partialSuffix = '.kyber-partial';
  static const backupSuffix = '.kyber-backup';

  String partialFilename(String finalFilename) =>
      '$finalFilename$partialSuffix';

  Future<bool> prepare(File finalFile) async {
    final partialFile = File('${finalFile.path}$partialSuffix');
    final backupFile = File('${finalFile.path}$backupSuffix');
    var recoveredBackup = false;

    if (!finalFile.existsSync() && backupFile.existsSync()) {
      await backupFile.rename(finalFile.path);
      recoveredBackup = true;
    } else if (finalFile.existsSync() && backupFile.existsSync()) {
      await backupFile.delete();
    }
    if (partialFile.existsSync()) {
      await partialFile.delete();
    }
    return recoveredBackup;
  }

  Future<void> promote({
    required File partialFile,
    required File finalFile,
  }) async {
    if (partialFile.path != '${finalFile.path}$partialSuffix') {
      throw ArgumentError.value(
        partialFile.path,
        'partialFile',
        'Partial Mod path does not match the final install path',
      );
    }
    if (!partialFile.existsSync()) {
      throw FileSystemException(
        'Verified partial Mod file is missing',
        partialFile.path,
      );
    }

    final backupFile = File('${finalFile.path}$backupSuffix');
    if (backupFile.existsSync()) {
      await backupFile.delete();
    }

    var movedExisting = false;
    try {
      if (finalFile.existsSync()) {
        await finalFile.rename(backupFile.path);
        movedExisting = true;
      }
      await partialFile.rename(finalFile.path);
      if (movedExisting && backupFile.existsSync()) {
        await backupFile.delete();
      }
    } on Object {
      if (!finalFile.existsSync() && movedExisting && backupFile.existsSync()) {
        await backupFile.rename(finalFile.path);
      }
      rethrow;
    }
  }
}
