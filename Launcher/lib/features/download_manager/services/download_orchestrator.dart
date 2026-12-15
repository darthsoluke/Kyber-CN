import 'package:kyber_launcher/core/services/user_failure.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:background_downloader/background_downloader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/routing/app_router.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/download_manager/models/download_link_type.dart';
import 'package:kyber_launcher/features/download_manager/models/download_request.dart';
import 'package:kyber_launcher/features/download_manager/services/archive_extractor.dart'
    show ArchiveExtractor;
import 'package:kyber_launcher/features/download_manager/services/download_link_resolver.dart';
import 'package:kyber_launcher/features/download_manager/services/download_post_processor.dart';
import 'package:kyber_launcher/features/download_manager/services/platform/download_platform_integration.dart';
import 'package:kyber_launcher/features/download_manager/services/platform/windows_taskbar_integration.dart';
import 'package:kyber_launcher/features/download_manager/services/server_hosted_mod_file_service.dart';
import 'package:kyber_launcher/features/mods/helper/mod_helper.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/nexusmods/dialogs/nexusmods_login.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart';

class ProgressUpdate {
  ProgressUpdate(this.extracted, this.total);

  final int extracted;
  final int total;
}

@pragma('vm:entry-point')
Future<Task?> _onTaskStart(Task task) async {
  try {
    final localCa = File(
      join(dirname(Platform.resolvedExecutable), 'module', 'ca_root.pem'),
    );
    if (!localCa.existsSync()) {
      return task;
    }

    final certificate = localCa.readAsBytesSync();
    SecurityContext.defaultContext.setTrustedCertificatesBytes(certificate);
  } catch (_) {
    // Don't fail the download task if the certificate file is missing or unreadable.
  }

  return task;
}

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _onBeforeStart(Task task) {
  final parsed = Uri.parse(task.url);
  if (parsed.queryParameters.containsKey('expires')) {
    final expires = int.tryParse(parsed.queryParameters['expires']!);
    if (expires == null) {
      return Future.value();
    }

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (expires < now) {
      return Future.value(
        TaskStatusUpdate(
          task,
          TaskStatus.canceled,
          TaskException('Download link expired'),
        ),
      );
    }
  }

  return Future.value();
}

@pragma('vm:entry-point')
class DownloadOrchestrator with ChangeNotifier {
  DownloadOrchestrator._({
    required DownloadLinkResolver linkResolver,
    required DownloadPlatformIntegration platformIntegration,
  }) : _linkResolver = linkResolver,
       _platformIntegration = platformIntegration,
       _serverHostedModFiles = const ServerHostedModFileService();

  final DownloadLinkResolver _linkResolver;
  final DownloadPlatformIntegration _platformIntegration;
  final ServerHostedModFileService _serverHostedModFiles;
  final Logger _logger = Logger('download_orchestrator');

  final StreamController<TaskStatusUpdate> _statusUpdates =
      StreamController<TaskStatusUpdate>.broadcast();
  final StreamController<TaskProgressUpdate> _progressUpdates =
      StreamController<TaskProgressUpdate>.broadcast();
  final StreamController<ProgressUpdate> _extractionProgressUpdates =
      StreamController<ProgressUpdate>.broadcast();
  final Set<String> _rejectedServerHostedTasks = {};
  final _pending = PendingDownloads();

  Future<List<TaskRecord>> activeDownloads() async =>
      _pending.merge(await FileDownloader().database.allRecords());

  Stream<TaskStatusUpdate> get statusUpdates => _statusUpdates.stream;

  Stream<TaskProgressUpdate> get progressUpdates => _progressUpdates.stream;

  Stream<ProgressUpdate> get extractionProgressUpdates =>
      _extractionProgressUpdates.stream;

  static Future<DownloadOrchestrator> getInstance({
    DownloadLinkResolver? linkResolver,
    DownloadPlatformIntegration? platformIntegration,
  }) async {
    final now = DateTime.now();

    final platform =
        platformIntegration ??
        switch (Platform.operatingSystem) {
          'windows' => const WindowsTaskbarIntegration(),
          _ => const NoOpPlatformIntegration(),
        };

    final orchestrator = DownloadOrchestrator._(
      linkResolver: linkResolver ?? DownloadLinkResolver(),
      platformIntegration: platform,
    );

    Localstore.instance.databaseDirectory = Future.value(
      Directory(join(FileHelper.getLauncherDirectory().path, 'Downloads')),
    );

    PluginUtilities.getCallbackHandle(_onBeforeStart)?.toRawHandle();

    await FileDownloader().configure(
      globalConfig: (Config.holdingQueue, (1, 1, 1)),
    );

    await FileDownloader().ready;

    FileDownloader().registerCallbacks(
      taskStatusCallback: orchestrator._taskStatusCallback,
      taskProgressCallback: orchestrator._taskProgressCallback,
    );

    await FileDownloader().start();

    final tasks = await FileDownloader().database.allRecords();
    orchestrator._logger.info(
      'Download orchestrator initialized. '
      'Loaded ${tasks.length} tasks '
      '(Took ${DateTime.now().difference(now).inMilliseconds}ms)',
    );

    return orchestrator;
  }

  Future<bool> enqueueDownload(DownloadRequest request) async {
    try {
      final resolved = await _linkResolver.resolve(request);
      final tasks = await activeDownloads();
      if (tasks.any(
        (record) => request.linkType == DownloadLinkType.serverHosted
            ? _isSameServerHostedDownload(record.task, request)
            : record.task.url == resolved.url,
      )) {
        _logger.info('Download already in progress: ${resolved.filename}');
        return true;
      }

      final target = await _resolveDownloadTarget(request, resolved.filename);
      final isServerHosted = request.linkType == DownloadLinkType.serverHosted;
      final taskFilename = isServerHosted
          ? _serverHostedModFiles.partialFilename(target.filename)
          : target.filename;
      if (isServerHosted) {
        await _prepareServerHostedDownloadTarget(target, taskFilename);
      }

      final task = DownloadTask(
        url: resolved.url,
        directory: target.directory,
        filename: taskFilename,
        displayName: request.displayName,
        updates: Updates.statusAndProgress,
        retries: 1,
        priority: request.priority,
        allowPause: true,
        baseDirectory: BaseDirectory.root,
        metaData: _encodeMetadata(request.metadata),
        options: TaskOptions(
          beforeTaskStart: _onBeforeStart,
          onTaskStart: _onTaskStart,
        ),
      );
      _pending.track(task);
      var accepted = false;
      try {
        accepted = await FileDownloader().enqueue(task);
      } finally {
        if (!accepted) _pending.finish(task);
      }
      if (!accepted) {
        NotificationService.error(
          message: Localization.current.text('failure.download'),
        );
        return false;
      }

      _logger.info('Enqueued download: ${request.displayName}');
      return true;
    } on Exception catch (e, s) {
      if (e.toString().contains('LoginError')) {
        await showKyberDialog(
          context: navigatorKey.currentContext!,
          builder: (context) => const NexusmodsLogin(),
        );
        if (!Preferences.nexusMods.isLoggedIn) {
          NotificationService.error(
            title: 'Failed to download mod',
            message: Localization.current.text('failure.nexus'),
          );
          _logger.severe('Could not prepare download', e, s);
          return false;
        }

        return enqueueDownload(request);
      } else {
        NotificationService.error(
          title: 'Failed to prepare download',
          message: FailureArea.download.describe(e),
        );
        _logger.severe('Could not prepare download', e, s);
        return false;
      }
    } catch (e, s) {
      _logger.severe(
        'Could not enqueue download: ${request.displayName}',
        e,
        s,
      );
      NotificationService.error(
        message: FailureArea.download.describe(e),
      );
      return false;
    }
  }

  Future<bool> pauseDownload(String taskId) async {
    try {
      final record = await FileDownloader().database.recordForId(taskId);
      if (record == null || record.task is! DownloadTask) {
        return false;
      }

      return await FileDownloader().pause(record.task as DownloadTask);
    } catch (e, s) {
      _logger.warning('Failed to pause download', e, s);
      return false;
    }
  }

  Future<bool> resumeDownload(String taskId) async {
    try {
      final record = await FileDownloader().database.recordForId(taskId);
      if (record == null || record.task is! DownloadTask) {
        return false;
      }

      return await FileDownloader().resume(record.task as DownloadTask);
    } catch (e, s) {
      _logger.warning('Failed to resume download', e, s);
      return false;
    }
  }

  Future<bool> cancelDownload(String taskId) async {
    try {
      return await FileDownloader().cancelTaskWithId(taskId);
    } catch (e, s) {
      _logger.warning('Failed to cancel download', e, s);
      return false;
    }
  }

  Future<void> _taskStatusCallback(TaskStatusUpdate update) async {
    _logger.fine(
      'Task status update: ${update.task.taskId} - ${update.status}',
    );

    // The downloader marks a transfer complete before verification and installation.
    if (update.status == .complete) _pending.track(update.task);
    try {
      await _processStatus(update);
    } on Object catch (error, stack) {
      _logger.warning('Download processing failed', error, stack);
      if (update.status == .complete) {
        _statusUpdates.add(
          TaskStatusUpdate(
            update.task,
            TaskStatus.failed,
            TaskException('Mod installation failed'),
          ),
        );
        NotificationService.error(
          message: FailureArea.importMod.describe(error),
        );
      }
    } finally {
      if (update.status.isFinalState || update.status == .paused) {
        _pending.finish(update.task);
        _rejectedServerHostedTasks.remove(update.task.taskId);
      }
    }
  }

  Future<void> _processStatus(TaskStatusUpdate update) async {
    if (update.status == .complete) {
      final verified = await _verifyCompletedDownload(update);
      if (!verified || !await _installDownload(update)) {
        await FileDownloader().database.deleteRecordWithId(update.task.taskId);
        await _platformIntegration.clear();
        _statusUpdates.add(
          TaskStatusUpdate(
            update.task,
            TaskStatus.failed,
            TaskException('Server Mod verification or installation failed'),
          ),
        );
        notifyListeners();
        return;
      }

      // Server files are read directly from their manifest, not the local library.
      if (_decodeMetadata(update.task.metaData)?['source'] != 'serverHosted') {
        await sl.isReady<ModService>();
        await sl.get<ModService>().refresh();
        await _checkAndCancelDuplicates(update);
      }
    } else if (update.status == .failed) {
      if (_decodeMetadata(update.task.metaData)?['source'] == 'serverHosted') {
        await _deleteRejectedDownload(
          File(join(update.task.directory, update.task.filename)),
        );
      }
      await _handleFailedDownload(update);
    } else if (update.status == .running) {
      await _platformIntegration.updateProgress(0);
    }

    if (update.status == .canceled ||
        update.status == .complete ||
        update.status == .failed ||
        update.status == .paused) {
      await _platformIntegration.clear();
    }

    _statusUpdates.add(update);
    notifyListeners();
  }

  Future<bool> _installDownload(TaskStatusUpdate update) async {
    final extractor = ArchiveExtractor(basePath: update.task.directory);
    if (!extractor.isArchive(update.task.filename)) return true;
    try {
      await DownloadPostProcessor(
        platformIntegration: _platformIntegration,
      ).processCompletedDownload(
        update,
        onProgress: (current, total) {
          _extractionProgressUpdates.add(ProgressUpdate(current, total));
        },
      );
      return true;
    } on Object catch (error, stack) {
      _logger.warning('Mod installation failed', error, stack);
      NotificationService.error(message: FailureArea.importMod.describe(error));
      return false;
    }
  }

  Future<bool> _verifyCompletedDownload(TaskStatusUpdate update) async {
    final metadata = _decodeMetadata(update.task.metaData);
    final expectedHash = metadata?['sha256']?.toString().trim();
    final isServerHosted = metadata?['source'] == 'serverHosted';
    if (expectedHash == null || expectedHash.isEmpty) {
      if (!isServerHosted) {
        return true;
      }
      _logger.severe(
        'MOD_SYNC[client.download.verify.missing_hash] '
        'task=${update.task.taskId}',
      );
      NotificationService.error(
        title: Localization.current.text(
          'serverBrowser.modVerificationFailed',
        ),
        message: Localization.current.text(
          'serverBrowser.modChecksumMissingMessage',
        ),
      );
      return false;
    }

    final sourcePath = join(update.task.directory, update.task.filename);
    final sourceFile = File(sourcePath);
    if (!sourceFile.existsSync()) {
      _logger.severe(
        'MOD_SYNC[client.download.verify.missing] path=$sourcePath',
      );
      NotificationService.error(
        title: Localization.current.text(
          'serverBrowser.modVerificationFailed',
        ),
        message: Localization.current.text(
          'serverBrowser.modDownloadedFileMissingMessage',
          params: {'mod': update.task.displayName},
        ),
      );
      return false;
    }

    final expectedSize = switch (metadata?['fileSize']) {
      final int value => value,
      final num value => value.toInt(),
      final Object value => int.tryParse(value.toString()),
      null => null,
    };
    final actualSize = await sourceFile.length();
    if (isServerHosted &&
        (expectedSize == null ||
            expectedSize <= 0 ||
            actualSize != expectedSize)) {
      _logger.severe(
        'MOD_SYNC[client.download.verify.size_failed] '
        'name=${metadata?['name']} expected=$expectedSize '
        'actual=$actualSize path=$sourcePath',
      );
      await _deleteRejectedDownload(sourceFile);
      NotificationService.error(
        title: Localization.current.text(
          'serverBrowser.modVerificationFailed',
        ),
        message: Localization.current.text('failure.hash'),
      );
      return false;
    }

    final actualHash = (await sha256.bind(sourceFile.openRead()).first)
        .toString();
    if (actualHash.toLowerCase() != expectedHash.toLowerCase()) {
      _logger.severe(
        'MOD_SYNC[client.download.verify.failed] '
        'name=${metadata?['name']} expected=$expectedHash actual=$actualHash '
        'path=$sourcePath',
      );
      await _deleteRejectedDownload(sourceFile);
      NotificationService.error(
        title: Localization.current.text(
          'serverBrowser.modVerificationFailed',
        ),
        message: Localization.current.text(
          'serverBrowser.modHashMismatchMessage',
          params: {'mod': update.task.displayName},
        ),
      );
      return false;
    }

    _logger.info(
      'MOD_SYNC[client.download.verified] '
      'name=${metadata?['name']} sha256=$actualHash',
    );
    if (isServerHosted) {
      try {
        await _promoteVerifiedServerHostedDownload(update, metadata!);
      } on Object catch (error, stackTrace) {
        _logger.severe(
          'MOD_SYNC[client.download.promote_failed] path=$sourcePath',
          error,
          stackTrace,
        );
        await _deleteRejectedDownload(sourceFile);
        NotificationService.error(
          title: Localization.current.text(
            'serverBrowser.modVerificationFailed',
          ),
          message: Localization.current.text('failure.import'),
        );
        return false;
      }
    }
    return true;
  }

  Future<void> _prepareServerHostedDownloadTarget(
    _DownloadTarget target,
    String taskFilename,
  ) async {
    final finalFile = File(join(target.directory, target.filename));
    final expectedTaskFilename = _serverHostedModFiles.partialFilename(
      target.filename,
    );
    if (taskFilename != expectedTaskFilename) {
      throw StateError('Invalid server-hosted Mod partial filename.');
    }
    final recoveredBackup = await _serverHostedModFiles.prepare(finalFile);
    if (recoveredBackup) {
      _logger.warning(
        'MOD_SYNC[client.download.recovered_backup] path=${finalFile.path}',
      );
    }
  }

  Future<void> _promoteVerifiedServerHostedDownload(
    TaskStatusUpdate update,
    Map<String, dynamic> metadata,
  ) async {
    final relativePath = metadata['relativePath']?.toString() ?? '';
    final finalFilename = posix.basename(relativePath.replaceAll(r'\', '/'));
    final expectedTaskFilename = _serverHostedModFiles.partialFilename(
      finalFilename,
    );
    if (finalFilename.isEmpty || update.task.filename != expectedTaskFilename) {
      throw StateError(
        'Server-hosted Mod download target does not match its manifest path.',
      );
    }

    final partialFile = File(join(update.task.directory, update.task.filename));
    final finalFile = File(join(update.task.directory, finalFilename));
    await _serverHostedModFiles.promote(
      partialFile: partialFile,
      finalFile: finalFile,
    );

    _logger.info(
      'MOD_SYNC[client.download.promoted] path=${finalFile.path}',
    );
  }

  Future<void> _taskProgressCallback(TaskProgressUpdate update) async {
    _logger.finest(
      'Task progress: ${update.task.taskId} - ${(update.progress * 100).toStringAsFixed(1)}%',
    );

    final metadata = _decodeMetadata(update.task.metaData);
    if (metadata?['source'] == 'serverHosted') {
      final declaredSize = int.tryParse(metadata?['fileSize'].toString() ?? '');
      if (declaredSize == null ||
          declaredSize <= 0 ||
          (update.hasExpectedFileSize &&
              update.expectedFileSize != declaredSize)) {
        if (_rejectedServerHostedTasks.add(update.task.taskId)) {
          _logger.severe(
            'MOD_SYNC[client.download.reject_size] '
            'task=${update.task.taskId} declared=$declaredSize '
            'response=${update.expectedFileSize}',
          );
          await FileDownloader().cancelTaskWithId(update.task.taskId);
          await _deleteRejectedDownload(
            File(join(update.task.directory, update.task.filename)),
          );
          NotificationService.error(
            title: Localization.current.text(
              'serverBrowser.modVerificationFailed',
            ),
            message: Localization.current.text('failure.hash'),
          );
        }
        return;
      }
    }

    if (update.progress > 0 && update.progress < 1) {
      await _platformIntegration.updateProgress(update.progress);
    }

    _progressUpdates.add(update);
  }

  Future<void> _deleteRejectedDownload(File file) async {
    try {
      if (file.existsSync()) {
        await file.delete();
      }
    } on FileSystemException catch (error, stackTrace) {
      _logger.warning(
        'MOD_SYNC[client.download.verify.delete_failed] path=${file.path}',
        error,
        stackTrace,
      );
    }
  }

  Future<void> _checkAndCancelDuplicates(TaskStatusUpdate update) async {
    final tasks = await FileDownloader().database.allRecords();
    final queuedTasks = tasks.where(
      (e) =>
          (e.status == .enqueued || e.status == .running) &&
          e.task.priority == 1,
    );

    for (final task in queuedTasks) {
      final metadata = _decodeMetadata(task.task.metaData);
      if (metadata == null || metadata.isEmpty) {
        continue;
      }
      if (metadata['source'] == 'serverHosted') {
        continue;
      }

      final name = metadata['name']?.toString();
      final version = metadata['version']?.toString();
      if (name == null || name.isEmpty || version == null || version.isEmpty) {
        continue;
      }

      _logger.info('Processing queued download for $name ($version)');

      if (ModHelper.isInstalled(name, version)) {
        _logger.info(
          'Mod $name is already installed. Skipping download.',
        );
        await FileDownloader().cancelTaskWithId(task.task.taskId);
      }
    }
  }

  Future<void> _handleFailedDownload(TaskStatusUpdate update) async {
    final exception = update.exception;
    if (exception != null) {
      _logger.severe('Download failed: ${update.task.displayName}', exception);
    }

    final errorDescription = exception?.description.toLowerCase();
    if (errorDescription != null) {
      if (errorDescription.endsWith('link expired') ||
          errorDescription.contains('requested range')) {
        await FileDownloader().cancelTaskWithId(update.task.taskId);
        NotificationService.error(
          message: Localization.current.text('failure.expired'),
        );
      } else {
        NotificationService.error(
          message: FailureArea.download.describe(errorDescription),
        );
      }
    } else {
      NotificationService.error(
        message: Localization.current.text('failure.download'),
      );
    }
  }

  String _encodeMetadata(Map<String, dynamic>? metadata) {
    if (metadata == null || metadata.isEmpty) {
      return '';
    }

    try {
      return jsonEncode(metadata);
    } catch (e) {
      _logger.warning('Failed to encode metadata: $e');
      return '';
    }
  }

  Map<String, dynamic>? _decodeMetadata(String metaDataString) {
    if (metaDataString.isEmpty) {
      return null;
    }

    try {
      final json = jsonDecode(metaDataString);
      if (json is Map<String, dynamic>) {
        return json;
      }
      if (json is Map) {
        return json.map((key, value) => MapEntry(key.toString(), value));
      }
    } catch (_) {
      // Fall through to the legacy protobuf JSON metadata decoder.
    }

    try {
      final serverMod = ServerMod.fromJson(metaDataString);
      return {
        'name': serverMod.name,
        'version': serverMod.version,
        'link': serverMod.link,
        'fileSize': serverMod.fileSize.toInt(),
      };
    } catch (e) {
      return null;
    }
  }

  Future<_DownloadTarget> _resolveDownloadTarget(
    DownloadRequest request,
    String resolvedFilename,
  ) async {
    final basePath = ModService.getBasePath();
    if (request.linkType != DownloadLinkType.serverHosted) {
      return _DownloadTarget(
        directory: '${Platform.isMacOS ? '/' : ''}$basePath',
        filename: resolvedFilename,
      );
    }

    final rawRelativePath = request.metadata?['relativePath']?.toString() ?? '';
    final relativePath = rawRelativePath.replaceAll('\\', '/');
    final normalized = posix.normalize(relativePath);
    if (relativePath.isEmpty ||
        posix.isAbsolute(relativePath) ||
        windows.isAbsolute(relativePath) ||
        normalized != relativePath ||
        normalized == '..' ||
        normalized.startsWith('../')) {
      throw ArgumentError.value(
        rawRelativePath,
        'relativePath',
        'Unsafe server-hosted Mod install path',
      );
    }

    final segments = posix.split(normalized);
    if (segments.length < 3 ||
        segments.first != '.kyber_server_mods' ||
        !RegExp(r'^mod-[0-9a-f]{32}$').hasMatch(segments[1])) {
      throw ArgumentError.value(
        rawRelativePath,
        'relativePath',
        'Server-hosted Mods must use the dedicated install namespace',
      );
    }
    final targetPath = joinAll([basePath, ...segments]);
    final targetDirectory = dirname(targetPath);
    await Directory(targetDirectory).create(recursive: true);
    return _DownloadTarget(
      directory: targetDirectory,
      filename: basename(targetPath),
    );
  }

  bool _isSameServerHostedDownload(Task task, DownloadRequest request) {
    if (request.linkType != DownloadLinkType.serverHosted) {
      return false;
    }
    final existing = _decodeMetadata(task.metaData);
    if (existing?['source'] != 'serverHosted') {
      return false;
    }
    return existing?['sha256'] == request.metadata?['sha256'] &&
        existing?['relativePath'] == request.metadata?['relativePath'];
  }

  @override
  void dispose() {
    _statusUpdates.close();
    _progressUpdates.close();
    _extractionProgressUpdates.close();
    super.dispose();
  }
}

class PendingDownloads {
  final _tasks = <String, Task>{};

  void track(Task task) => _tasks[task.taskId] = task;
  void finish(Task task) => _tasks.remove(task.taskId);

  List<TaskRecord> merge(Iterable<TaskRecord> records) {
    final active = {
      for (final record in records)
        if (record.status.isNotFinalState) record.taskId: record,
    };
    for (final task in _tasks.values) {
      active.putIfAbsent(
        task.taskId,
        () => TaskRecord(task, TaskStatus.running, 0, -1),
      );
    }
    return active.values.toList();
  }
}

class _DownloadTarget {
  const _DownloadTarget({required this.directory, required this.filename});

  final String directory;
  final String filename;
}
