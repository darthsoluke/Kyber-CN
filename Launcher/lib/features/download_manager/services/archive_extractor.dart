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
  const ArchiveExtractor({required this.basePath});

  final String basePath;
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
          : await _handleRegularMods(files);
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
      if (staging != null && await staging.exists()) {
        await staging.delete(recursive: true);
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

      _logger.info('Extracting Frosty Collection to $newDir');
      Directory(tmpDir).renameSync(newDir);

      final pluginsInstalled = await _extractPlugins(newDir);

      return ExtractionResult(
        success: true,
        extractedFiles: [newDir],
        isFrostyCollection: true,
        pluginsInstalled: pluginsInstalled,
      );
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

  Future<ExtractionResult> _handleRegularMods(
    Iterable<File> files,
  ) async {
    try {
      final extractedFiles = <String>[];
      final relevantFiles = files.where((file) {
        final lower = file.path.toLowerCase();
        return lower.endsWith('.fbmod') || lower.endsWith('.dll');
      });

      if (relevantFiles.isEmpty) {
        return const ExtractionResult(
          success: false,
          extractedFiles: [],
          error: 'Archive does not contain installable mods',
        );
      }

      final pending = <String, File>{};
      for (final file in relevantFiles) {
        final name = basename(file.path);
        final dest = join(basePath, name);
        if (await File(dest).exists() ||
            pending.containsKey(dest.toLowerCase())) {
          throw FileSystemException('Already installed', name);
        }
        if (extension(name).toLowerCase() == '.fbmod' &&
            ModReader(file.openSync(), name).readMod() == null) {
          throw const FormatException('Invalid Frosty Mod file');
        }
        pending[dest.toLowerCase()] = file;
      }
      for (final file in pending.values) {
        final dest = join(basePath, basename(file.path));
        await file.rename(dest);
        extractedFiles.add(dest);
      }
      final pluginsInstalled = await _extractPlugins(
        basePath,
        files: extractedFiles,
      );

      return ExtractionResult(
        success: true,
        extractedFiles: extractedFiles,
        pluginsInstalled: pluginsInstalled,
      );
    } catch (e, s) {
      _logger.severe('Failed to handle regular mod extraction', e, s);
      return ExtractionResult(
        success: false,
        extractedFiles: [],
        error: 'Failed to extract mods: $e',
      );
    }
  }

  Future<int> _extractPlugins(String searchPath, {List<String>? files}) async {
    try {
      final launcherDir = FileHelper.getLauncherDirectory().path;
      final candidates = files == null
          ? Directory(
              searchPath,
            ).listSync(recursive: true, followLinks: false).whereType<File>()
          : files.map(File.new);
      final pluginFiles = candidates
          .where((file) => extension(file.path).toLowerCase() == '.dll')
          .toList();

      if (pluginFiles.isEmpty) {
        return 0;
      }

      await Directory(join(launcherDir, 'Plugins')).create(recursive: true);
      var installed = 0;
      for (final file in pluginFiles) {
        final dest = join(launcherDir, 'Plugins', basename(file.path));
        if (await File(dest).exists()) {
          throw FileSystemException('Already installed', basename(dest));
        }
        await file.copy(dest);
        await file.delete();
        installed++;
        _logger.info('Installed plugin: ${basename(file.path)}');
      }

      return installed;
    } catch (e, s) {
      _logger.warning('Failed to extract plugins', e, s);
      rethrow;
    }
  }
}
