import 'dart:io';
import 'dart:math';

import 'package:archive/archive_io.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/services/unzip_helper.dart';
import 'package:kyber_launcher/features/download_manager/models/extraction_result.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart';
import 'package:slugify/slugify.dart';

typedef ProgressCallback = void Function(int current, int total);

class ArchiveExtractor {
  const ArchiveExtractor({required this.basePath, this.pluginsPath});

  final String basePath;
  final String? pluginsPath;
  static final Logger _logger = Logger.detached('archive_extractor');

  bool isArchive(String filename) {
    const archiveExtensions = ['.zip', '.rar', '.7z'];
    return archiveExtensions.contains(extension(filename).toLowerCase());
  }

  Future<ExtractionResult> extract(
    String filename, {
    bool deleteSource = true,
    ProgressCallback? onProgress,
  }) async {
    Directory? staging;
    try {
      if (!isArchive(filename)) {
        return const ExtractionResult(
          success: false,
          extractedFiles: [],
          error: 'File is not a supported archive format',
        );
      }

      final source = isAbsolute(filename) ? filename : join(basePath, filename);
      staging = await Directory(basePath).createTemp('.kyber-import-');
      final tmpDir = staging.path;
      if (extension(source).toLowerCase() == '.zip') {
        await _extractZip(source, tmpDir, onProgress: onProgress);
      } else {
        await UnzipHelper.unrar(File(source), staging, onProgress: onProgress);
      }
      final files = staging
          .listSync(recursive: true, followLinks: false)
          .whereType<File>();
      if (files.isEmpty) {
        return const ExtractionResult(
          success: false,
          extractedFiles: [],
          error: 'Archive extraction produced no files',
        );
      }

      final isFrostyCollection = files.any(
        (e) => e.path.toLowerCase().endsWith('.fbcollection'),
      );

      final result = isFrostyCollection
          ? await _handleFrostyCollection(tmpDir, files)
          : await _install(files);
      if (result.success && deleteSource) {
        try {
          await File(source).delete();
        } on FileSystemException catch (error) {
          _logger.warning('Could not remove installed archive', error);
        }
      }
      return result;
    } catch (e, s) {
      final errorMessage = 'An error occurred while unpacking the archive: $e';
      _logger.severe('Could not extract $filename', e, s);
      return ExtractionResult(
        success: false,
        extractedFiles: [],
        error: errorMessage,
      );
    } finally {
      try {
        if (staging != null && await staging.exists()) {
          await staging.delete(recursive: true);
        }
      } on FileSystemException catch (error) {
        _logger.warning('Could not remove import staging directory', error);
      }
    }
  }

  Future<void> _extractZip(
    String filePath,
    String targetDir, {
    ProgressCallback? onProgress,
  }) async {
    final countStream = InputFileStream(filePath);
    final int total;
    try {
      final archive = ZipDecoder().decodeStream(countStream);
      total = archive.where((entry) => entry.isFile).length;
      await archive.clear();
    } finally {
      await countStream.close();
    }

    var extracted = 0;
    await extractFileToDisk(
      filePath,
      targetDir,
      callback: (entry) {
        if (!entry.isFile) {
          return;
        }

        extracted++;
        onProgress?.call(extracted, total == 0 ? extracted : total);
      },
    );
  }

  Future<ExtractionResult> _handleFrostyCollection(
    String tmpDir,
    Iterable<File> files,
  ) async {
    try {
      final collectionFile = files.firstWhere(
        (e) => e.path.toLowerCase().endsWith('.fbcollection'),
      );

      final collection = FrostyCollectionReader(
        collectionFile.openSync(),
        collectionFile.path,
      ).readMod();

      if (collection == null ||
          collection.mods == null ||
          collection.mods!.isEmpty) {
        throw const FormatException('Invalid Frosty collection');
      }
      for (final dependency in collection.mods!) {
        final path = normalize(join(dirname(collectionFile.path), dependency));
        if (!isWithin(tmpDir, path) || !File(path).existsSync()) {
          throw const FormatException('Missing collection dependency');
        }
      }
      final random = String.fromCharCodes(
        List.generate(8, (index) => Random().nextInt(26) + 97),
      );

      final newDir = join(
        basePath,
        slugify(
          '${collection.details.name} ${collection.details.version} $random',
        ),
      );

      return await _install(files, staging: tmpDir, collectionPath: newDir);
    } catch (e, s) {
      _logger.severe('Failed to handle Frosty Collection', e, s);
      return ExtractionResult(
        success: false,
        extractedFiles: [],
        error: 'Failed to process Frosty Collection: $e',
        isFrostyCollection: true,
      );
    }
  }

  Future<ExtractionResult> _install(
    Iterable<File> files, {
    String? staging,
    String? collectionPath,
  }) async {
    final pending = <({File source, File target, bool plugin})>[];
    final destinations = <String>{};
    var plugins = 0;

    Future<void> checkTarget(String path) async {
      if (!destinations.add(normalize(path).toLowerCase()) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw FileSystemException('Already installed', basename(path));
      }
    }

    if (collectionPath != null) await checkTarget(collectionPath);
    for (final file in files) {
      final name = basename(file.path);
      final ext = extension(name).toLowerCase();
      final plugin = ext == '.dll';
      if (!plugin && (collectionPath != null || ext != '.fbmod')) continue;

      final directory = plugin
          ? pluginsPath ??
                join(FileHelper.getLauncherDirectory().path, 'Plugins')
          : basePath;
      final target = File(join(directory, name));
      await checkTarget(target.path);
      if (plugin) {
        plugins++;
      } else if (ModReader(file.openSync(), name).readMod() == null) {
        throw const FormatException('Invalid Frosty Mod file');
      }
      pending.add((source: file, target: target, plugin: plugin));
    }
    if (pending.isEmpty && collectionPath == null) {
      throw const FormatException('Archive does not contain installable mods');
    }

    final created = <File>[];
    try {
      for (final item in pending) {
        if (item.plugin) await item.target.parent.create(recursive: true);
        // Reserve each destination before copy/rename can overwrite it.
        await item.target.create(exclusive: true);
        created.add(item.target);
        if (item.plugin) {
          await item.source.copy(item.target.path);
          await item.source.delete();
        } else {
          await item.source.rename(item.target.path);
        }
      }
      if (collectionPath != null) {
        await Directory(staging!).rename(collectionPath);
      }
    } catch (_) {
      for (final file in created.reversed) {
        try {
          await file.delete();
        } on FileSystemException catch (error) {
          _logger.warning('Failed to roll back ${file.path}', error);
        }
      }
      rethrow;
    }

    return ExtractionResult(
      success: true,
      extractedFiles: collectionPath == null
          ? [for (final file in created) file.path]
          : [collectionPath],
      isFrostyCollection: collectionPath != null,
      pluginsInstalled: plugins,
    );
  }
}
