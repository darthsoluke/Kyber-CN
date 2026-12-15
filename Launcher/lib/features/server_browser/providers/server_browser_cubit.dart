import 'package:kyber_launcher/core/services/user_failure.dart';
import 'dart:async';
import 'dart:convert';

import 'package:background_downloader/background_downloader.dart';
import 'package:collection/collection.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:grpc/grpc.dart' hide Server;
import 'package:kyber/gen/Proto/mod_bridge.pb.dart' as mb;
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/routing/app_router.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/download_manager/models/download_link_type.dart'
    as dl;
import 'package:kyber_launcher/features/download_manager/models/download_request.dart';
import 'package:kyber_launcher/features/download_manager/repositories/download_repository.dart';
import 'package:kyber_launcher/features/download_manager/services/download_orchestrator.dart';
import 'package:kyber_launcher/features/download_manager/services/mod_bridge_service.dart';
import 'package:kyber_launcher/features/kyber/helper/kyber_server_helper.dart';
import 'package:kyber_launcher/features/mods/helper/mod_helper.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/nexusmods/dialogs/nexusmods_login.dart';
import 'package:kyber_launcher/features/nexusmods/exceptions/missing_nexus_auth_exception.dart';
import 'package:kyber_launcher/features/nexusmods/services/mod_finder_service.dart';
import 'package:kyber_launcher/features/server_browser/dialogs/join_server_dialog.dart';
import 'package:kyber_launcher/features/server_browser/helpers/lan_server_helper.dart';
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/models/server_filter.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_list_cubit.dart';
import 'package:kyber_launcher/features/server_browser/services/direct_mod_sync_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:logging/logging.dart';

part 'server_browser_state.dart';

class ServerBrowserCubit extends Cubit<ServerBrowserState> {
  ServerBrowserCubit() : super(const .new());

  static final _logger = Logger('server_browser');

  Timer? _downloadChecker;
  bool _running = false;
  int _joinOperation = 0;

  @override
  Future<void> close() {
    _invalidateJoinOperation();
    return super.close();
  }

  void selectServer(Object? server) {
    if (!identical(state.selectedServer, server)) {
      _invalidateJoinOperation();
    }
    emit(state.copyWith(selectedServer: server, joiningServer: null));
  }

  void clearServer() {
    _invalidateJoinOperation();
    emit(const .new());
  }

  void joinServer({bool enabledDownload = true}) {
    final selectedServer = state.selectedServer;
    if (selectedServer == null) {
      return;
    }
    final operation = _beginJoinOperation();
    _logger.info(
      'LAN_STAGE[browser.join.requested] '
      'operation=$operation '
      'enabledDownload=$enabledDownload '
      'selectedType=${selectedServer.runtimeType}',
    );
    final serverInfo = _concreteServer(selectedServer);
    if (serverInfo == null) {
      return;
    }
    final requiresAsyncModSyncCheck =
        serverInfo.meta[LanServerMetadata.modSyncEnabledKey] == '1';

    if (requiresAsyncModSyncCheck) {
      emit(state.copyWith(joiningServer: serverInfo));
      unawaited(
        _startDownloads(
          selectedServer: selectedServer,
          operation: operation,
          allowDownloads: enabledDownload,
        ),
      );
      return;
    }

    if (hasAllRequiredMods(selectedServer: selectedServer)) {
      _logger.info('LAN_STAGE[browser.join.mods.ready]');
      unawaited(
        _joinServer(
          selectedServer: selectedServer,
          operation: operation,
        ),
      );
    } else if (enabledDownload) {
      _logger.info('LAN_STAGE[browser.join.downloads.required]');
      emit(state.copyWith(joiningServer: serverInfo));
      unawaited(
        _startDownloads(
          selectedServer: selectedServer,
          operation: operation,
        ),
      );
    } else {
      final missingCount = serverInfo.mods
          .where(
            (mod) => !ModHelper.isInstalled(mod.name, mod.version),
          )
          .length;
      NotificationService.error(
        title: Localization.current.text('serverBrowser.missingMods'),
        message: Localization.current.text(
          'serverBrowser.missingModsMessage',
          params: {'count': missingCount},
        ),
      );
      _finishJoinOperation(operation);
    }
  }

  bool hasAllRequiredMods({Object? selectedServer}) {
    final server = _concreteServer(selectedServer ?? state.selectedServer);
    if (server == null) return false;

    return server.mods.every(
      (mod) => ModHelper.isInstalled(mod.name, mod.version),
    );
  }

  Server? _concreteServer(Object? targetServer) {
    if (targetServer == null) {
      return null;
    }

    return targetServer is ServerGroup
        ? targetServer.getPreferredServer()
        : targetServer as Server;
  }

  int _beginJoinOperation() {
    _downloadChecker?.cancel();
    _downloadChecker = null;
    return ++_joinOperation;
  }

  void _invalidateJoinOperation() {
    _joinOperation++;
    _downloadChecker?.cancel();
    _downloadChecker = null;
  }

  bool _isCurrentJoinOperation(int operation, Object selectedServer) {
    return !isClosed &&
        operation == _joinOperation &&
        identical(state.selectedServer, selectedServer);
  }

  void _finishJoinOperation(int operation) {
    if (!isClosed && operation == _joinOperation) {
      emit(state.copyWith(joiningServer: null));
    }
  }

  Future<void> _joinServer({
    required Object selectedServer,
    required int operation,
    DirectModSyncManifest? modSyncManifest,
  }) async {
    if (!_isCurrentJoinOperation(operation, selectedServer)) {
      return;
    }
    try {
      final dialogCompleted = Completer<JoinDialogResult?>();
      final server = selectedServer;
      final initialServerData = (server is ServerGroup)
          ? server.getPreferredServer()
          : server as Server;
      final initialIsLan = LanServerHelper.isLanServer(initialServerData);
      final initialApiBacked = LanServerHelper.hasApiBackedJoin(
        initialServerData,
      );
      _logger.info(
        'LAN_STAGE[browser.join.dialog.open] '
        'id=${initialServerData.id} isLan=$initialIsLan '
        'apiBackedJoin=$initialApiBacked '
        'requiresPassword=${initialServerData.requiresPassword}',
      );

      unawaited(
        showKyberDialog<JoinDialogResult?>(
          context: navigatorKey.currentContext!,
          builder: (context) => CosmeticModsDialog(
            server: server,
          ),
        ).then(dialogCompleted.complete),
      );

      if (!initialIsLan || initialApiBacked) {
        _logger.info(
          'LAN_STAGE[browser.join.api_preflight.start] '
          'id=${initialServerData.id} isLan=$initialIsLan',
        );
        await sl
            .get<KyberGRPCService>()
            .serverBrowserClient
            .getServer(ServerRequest(id: initialServerData.id))
            .then((_) => null)
            .onError((e, s) {
              _logger.warning(
                'LAN_STAGE[browser.join.api_preflight.error] '
                'id=${initialServerData.id} error=$e',
              );
              if (dialogCompleted.isCompleted) {
                return;
              }

              if (e is GrpcError && e.code == StatusCode.notFound) {
                unawaited(
                  BlocProvider.of<ServerListCubit>(
                    navigatorKey.currentContext!,
                  ).loadServers(),
                );
                Navigator.pop(navigatorKey.currentContext!);
                NotificationService.showNotification(
                  message: Localization.current.text('failure.gone'),
                  severity: InfoBarSeverity.error,
                );
              } else {
                Navigator.pop(navigatorKey.currentContext!);
                NotificationService.showNotification(
                  title: Localization.current.text(
                    'serverBrowser.directConnectFailed',
                  ),
                  message: FailureArea.join.describe(e),
                  severity: InfoBarSeverity.error,
                );
              }
            });
      } else {
        _logger.info(
          'LAN_STAGE[browser.join.api_preflight.skip] '
          'id=${initialServerData.id} reason=lan_direct',
        );
      }

      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        _logger.info(
          'LAN_STAGE[browser.join.cancelled] operation=$operation '
          'stage=api_preflight',
        );
        return;
      }

      final result = await dialogCompleted.future;

      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        _logger.info(
          'LAN_STAGE[browser.join.cancelled] operation=$operation '
          'stage=dialog_result',
        );
        return;
      }

      if (result == null) {
        _logger.info(
          'LAN_STAGE[browser.join.dialog.cancelled] id=${initialServerData.id}',
        );
        _finishJoinOperation(operation);
        return;
      }
      _logger.info(
        'LAN_STAGE[browser.join.dialog.completed] '
        'id=${initialServerData.id} spectator=${result.spectator} '
        'passwordPresent=${result.password.isNotEmpty}',
      );

      final targetServer = server is! ServerGroup
          ? server as Server
          : server.servers.firstWhere(
              (e) => e.meta['instance_id'] == result.instanceId,
            );
      if (modSyncManifest != null) {
        final syncService = DirectModSyncService();
        for (final mod in targetServer.mods) {
          final valid = await syncService.isInstalled(
            mod,
            modSyncManifest,
            forceRehash: true,
          );
          if (!valid) {
            throw DirectModSyncException(
              'A verified Mod changed before BFII startup: '
              '${mod.name} ${mod.version}. Download it again.',
            );
          }
        }
        if (!_isCurrentJoinOperation(operation, selectedServer)) {
          return;
        }
      }
      _logger.info(
        'LAN_STAGE[browser.join.dispatch] '
        'id=${targetServer.id} ip=${targetServer.ip} '
        'port=${targetServer.port}',
      );
      final dispatched = await KyberServerHelper.joinServer(
        targetServer,
        selectedCollection: result.collection,
        modSyncManifest: modSyncManifest,
        spectator: result.spectator,
        password: result.password,
      );
      if (!dispatched) {
        if (_isCurrentJoinOperation(operation, selectedServer)) {
          emit(ServerBrowserState(selectedServer: server));
        }
        return;
      }

      if (_isCurrentJoinOperation(operation, selectedServer)) {
        emit(ServerBrowserState(selectedServer: server));
      }
    } on Object catch (e, s) {
      _logger.severe('LAN_STAGE[browser.join.error]', e, s);
      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        return;
      }
      emit(ServerBrowserState(selectedServer: selectedServer));
      if (e is GrpcError) {
        if (e.code == StatusCode.notFound) {
          return NotificationService.showNotification(
            message: Localization.current.text('failure.gone'),
            severity: InfoBarSeverity.error,
          );
        }
      }

      NotificationService.showNotification(
        title: Localization.current.text('serverBrowser.directConnectFailed'),
        message: FailureArea.join.describe(e),
        severity: InfoBarSeverity.error,
      );
    }
  }

  Future<bool> _nexusLogin() async {
    if (!Preferences.nexusMods.isLoggedIn) {
      final result = await showKyberDialog<bool?>(
        context: navigatorKey.currentContext!,
        routeSettings: const RouteSettings(name: 'nexusmods_login'),
        builder: (_) => const NexusmodsLogin(),
      );

      if (result == null || !result) {
        NotificationService.showNotification(
          message: Localization.current.text('failure.nexus'),
        );
        return false;
      }
    }

    return true;
  }

  Future<bool> _handleDownload(
    mb.Mod mod, {
    required String serverId,
    required ServerMod serverMod,
    DirectModSyncEntry? hostedEntry,
  }) async {
    try {
      final downloadUrl = mod.link.contains('https://www.nexusmods')
          ? '${mod.link}&file_id=${mod.fileId}'
          : mod.link;
      final filename = mod.link.split('/').last.split('?').first;

      if (downloadUrl.startsWith('https://www.nexusmods')) {
        final result = await _nexusLogin();
        if (!result) {
          throw MissingNexusAuthException();
        }
      }

      const repository = DownloadRepository();
      final tasks = await repository.getActiveTasks();
      final existingTask = tasks.firstWhereOrNull(
        (record) => hostedEntry != null
            ? _serverHostedTaskMatches(record.task, hostedEntry)
            : record.task.displayName == mod.name,
      );
      if (existingTask != null) {
        if (existingTask.status == TaskStatus.paused) {
          final resumed = await sl.get<DownloadOrchestrator>().resumeDownload(
            existingTask.taskId,
          );
          if (!resumed) {
            _logger.warning(
              'MOD_SYNC[client.download.resume_failed] '
              'task=${existingTask.taskId} server=$serverId',
            );
            return false;
          }
        }
        return true;
      }

      final request = DownloadRequest(
        link: downloadUrl,
        displayName: hostedEntry == null
            ? mod.name
            : hostedEntry.fileRole == DirectModSyncFileRole.root
            ? serverMod.name
            : '${serverMod.name} / ${hostedEntry.fileName}',
        linkType: hostedEntry != null
            ? dl.DownloadLinkType.serverHosted
            : downloadUrl.startsWith('https://www.nexusmods')
            ? dl.DownloadLinkType.nexus
            : dl.DownloadLinkType.direct,
        size: hostedEntry?.fileSize ?? mod.fileSize.toInt(),
        filename: hostedEntry?.fileName ?? filename,
        priority: 1,
        metadata: {
          'serverId': serverId,
          'name': serverMod.name,
          'version': serverMod.version,
          'link': serverMod.link,
          'fileSize': hostedEntry?.fileSize ?? serverMod.fileSize.toInt(),
          if (hostedEntry != null) ...{
            'source': 'serverHosted',
            'sha256': hostedEntry.sha256,
            'relativePath': hostedEntry.relativePath,
            'fileRole': hostedEntry.fileRole.name,
            'entryId': hostedEntry.id,
          },
        },
      );

      return sl.get<DownloadOrchestrator>().enqueueDownload(request);
    } on MissingNexusAuthException {
      rethrow;
    } on Object catch (e, s) {
      Logger(
        'server_browser',
      ).severe('Error finding download for ${mod.name}', e, s);
      NotificationService.showNotification(
        message: 'Error finding download for ${mod.name}',
      );
      return false;
    }
  }

  bool _serverHostedTaskMatches(Task task, DirectModSyncEntry entry) {
    try {
      final metadata = jsonDecode(task.metaData);
      return metadata is Map &&
          metadata['source'] == 'serverHosted' &&
          metadata['sha256'] == entry.sha256 &&
          metadata['relativePath'] == entry.relativePath;
    } on FormatException {
      return false;
    }
  }

  Future<void> _startDownloads({
    required Object selectedServer,
    required int operation,
    bool allowDownloads = true,
  }) async {
    try {
      await _runDownloads(
        selectedServer: selectedServer,
        operation: operation,
        allowDownloads: allowDownloads,
      );
    } on Object catch (error, stackTrace) {
      _logger.severe(
        'MOD_SYNC[client.operation.failed] operation=$operation',
        error,
        stackTrace,
      );
      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        return;
      }
      _finishJoinOperation(operation);
      NotificationService.error(
        title: Localization.current.text('serverBrowser.modSyncFailed'),
        message: FailureArea.modSync.describe(error),
      );
    }
  }

  Future<void> _runDownloads({
    required Object selectedServer,
    required int operation,
    required bool allowDownloads,
  }) async {
    if (!_isCurrentJoinOperation(operation, selectedServer)) {
      return;
    }

    var failedMods = 0;

    final serverInfo = _concreteServer(selectedServer)!;

    final modSyncService = DirectModSyncService();
    late final DirectModSyncManifest? modSyncManifest;
    try {
      modSyncManifest = await modSyncService.fetchManifest(serverInfo);
    } on DirectModSyncException catch (e) {
      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        return;
      }
      NotificationService.error(
        title: Localization.current.text('serverBrowser.modSyncFailed'),
        message: FailureArea.modSync.describe(e),
      );
      _finishJoinOperation(operation);
      return;
    }

    if (!_isCurrentJoinOperation(operation, selectedServer)) {
      return;
    }

    final missingServerMods = <ServerMod>[];
    for (final mod in serverInfo.mods) {
      final installed = await modSyncService.isInstalled(mod, modSyncManifest);
      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        return;
      }
      if (!installed) {
        missingServerMods.add(mod);
      }
    }

    if (missingServerMods.isEmpty) {
      _logger.info('MOD_SYNC[client.ready] server=${serverInfo.id}');
      _finishJoinOperation(operation);
      await _joinServer(
        selectedServer: selectedServer,
        operation: operation,
        modSyncManifest: modSyncManifest,
      );
      return;
    }

    if (!allowDownloads) {
      NotificationService.error(
        title: Localization.current.text('serverBrowser.missingMods'),
        message: Localization.current.text(
          'serverBrowser.missingModsMessage',
          params: {'count': missingServerMods.length},
        ),
      );
      _finishJoinOperation(operation);
      return;
    }

    if (modSyncManifest != null) {
      var queuedFiles = 0;
      for (final serverMod in missingServerMods) {
        final entries = modSyncManifest.entriesFor(serverMod);
        for (final entry in entries) {
          final queued = await _handleDownload(
            mb.Mod(
              name: entry.fileRole == DirectModSyncFileRole.root
                  ? serverMod.name
                  : entry.fileName,
              link: entry.downloadUrl,
              id: serverInfo.mods.indexOf(serverMod).toString(),
            ),
            serverId: serverInfo.id,
            serverMod: serverMod,
            hostedEntry: entry,
          );
          if (!_isCurrentJoinOperation(operation, selectedServer)) {
            return;
          }
          if (!queued) {
            NotificationService.error(
              title: Localization.current.text(
                'serverBrowser.serverDownloadFailed',
              ),
              message: Localization.current.text(
                'serverBrowser.serverDownloadQueueFailed',
                params: {'file': entry.fileName},
              ),
            );
            _finishJoinOperation(operation);
            return;
          }
          queuedFiles++;
        }
      }

      NotificationService.info(
        message: Localization.current.text(
          'serverBrowser.serverDownloadStarted',
          params: {'count': queuedFiles, 'server': serverInfo.name},
        ),
      );
      _startDownloadChecker(
        selectedServer: selectedServer,
        operation: operation,
        serverInfo: serverInfo,
        modSyncService: modSyncService,
        manifest: modSyncManifest,
        requiredUrls: {
          for (final mod in missingServerMods)
            for (final entry in modSyncManifest.entriesFor(mod))
              entry.downloadUrl,
        },
      );
      return;
    }

    final modsToDownload = <mb.Mod>[];
    final missingMods = missingServerMods.map(
      (m) => mb.BridgeMod(
        name: m.name,
        version: m.version,
        id: serverInfo.mods.indexOf(m).toString(),
      ),
    );

    final chunks = missingMods.slices(50);
    final notFound = <mb.BridgeMod>[];
    for (final chunk in chunks) {
      final resp = await sl.get<ModBridgeGRPCService>().searchClient.searchMods(
        mb.SearchModsRequest(mods: chunk),
      );

      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        return;
      }

      if (resp.mods.isEmpty && resp.notFound.isEmpty) {
        failedMods += chunk.length;
        continue;
      }

      modsToDownload.addAll(resp.mods);
      notFound.addAll(resp.notFound);
    }

    final finderService = ModFinderService();
    for (final mod in notFound) {
      final serverMod = serverInfo.mods.firstWhere(
        (e) => e.name == mod.name && e.version == mod.version,
      );

      if (serverMod.link.isEmpty) {
        failedMods++;
        continue;
      }

      final resp = await finderService.searchMod(serverMod.link, mod.version);
      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        return;
      }
      if (resp.$2.isEmpty) {
        failedMods++;
        continue;
      }

      final modId = resp.$1;
      final file = resp.$2.first;
      final link =
          'https://www.nexusmods.com/starwarsbattlefront22017/mods/'
          '$modId?tab=files&file_id=${file.fileId}';
      final fMod = mb.Mod(
        name: file.name,
        link: link,
        modId: .parse(modId),
        fileId: .parse(file.fileId),
        id: serverInfo.mods.indexOf(serverMod).toString(),
      );

      modsToDownload.add(fMod);
    }

    var nexusLoginPrompted = false;
    for (final mod in modsToDownload) {
      final serverMod = serverInfo.mods[int.parse(mod.id)];

      if (mod.link.contains('nexusmods') && nexusLoginPrompted) {
        continue;
      }

      try {
        final queued = await _handleDownload(
          mod,
          serverId: serverInfo.id,
          serverMod: serverMod,
        );
        if (!_isCurrentJoinOperation(operation, selectedServer)) {
          return;
        }
        if (!queued) {
          failedMods++;
        }
      } on MissingNexusAuthException {
        nexusLoginPrompted = true;
        failedMods++;
        continue;
      }
    }

    if (failedMods > 0) {
      _finishJoinOperation(operation);
      NotificationService.error(
        message: Localization.current.text(
          nexusLoginPrompted ? 'failure.nexus' : 'failure.noModLink',
          params: {'count': failedMods},
        ),
      );
      return;
    }

    _startDownloadChecker(
      selectedServer: selectedServer,
      operation: operation,
      serverInfo: serverInfo,
      modSyncService: modSyncService,
      manifest: null,
      requiredUrls: const <String>{},
    );
  }

  void _startDownloadChecker({
    required Object selectedServer,
    required int operation,
    required Server serverInfo,
    required DirectModSyncService modSyncService,
    required DirectModSyncManifest? manifest,
    required Set<String> requiredUrls,
  }) {
    _downloadChecker?.cancel();
    _downloadChecker = Timer.periodic(const Duration(seconds: 1), (
      timer,
    ) async {
      if (!_isCurrentJoinOperation(operation, selectedServer)) {
        timer.cancel();
        if (identical(_downloadChecker, timer)) {
          _downloadChecker = null;
        }
        return;
      }
      if (_running) {
        return;
      }

      _running = true;
      try {
        const repository = DownloadRepository();
        final activeTasks = await repository.getActiveTasks();
        if (!_isCurrentJoinOperation(operation, selectedServer)) {
          timer.cancel();
          return;
        }
        final requiredTasks = activeTasks.where(
          (record) =>
              record.task.priority == 1 &&
              (_taskBelongsToServer(record, serverInfo.id) ||
                  requiredUrls.contains(record.task.url)),
        );
        if (requiredTasks.any(
          (record) => record.status == TaskStatus.paused,
        )) {
          timer.cancel();
          _downloadChecker = null;
          _finishJoinOperation(operation);
          NotificationService.error(
            title: Localization.current.text(
              'serverBrowser.requiredDownloadPaused',
            ),
            message: Localization.current.text(
              'serverBrowser.requiredDownloadPausedMessage',
            ),
          );
          return;
        }
        if (requiredTasks.isNotEmpty) {
          return;
        }

        await sl.get<ModService>().refresh();
        if (!_isCurrentJoinOperation(operation, selectedServer)) {
          timer.cancel();
          return;
        }
        var ready = true;
        for (final mod in serverInfo.mods) {
          final installed = manifest == null
              ? ModHelper.isInstalled(mod.name, mod.version)
              : await modSyncService.isInstalled(
                  mod,
                  manifest,
                  forceRehash: true,
                );
          if (!installed) {
            ready = false;
            break;
          }
        }

        if (!ready) {
          _logger.warning(
            'MOD_SYNC[client.downloads.finished_incomplete] '
            'server=${serverInfo.id}',
          );
          timer.cancel();
          _downloadChecker = null;
          _finishJoinOperation(operation);
          NotificationService.error(
            title: Localization.current.text(
              'serverBrowser.requiredModsIncomplete',
            ),
            message: Localization.current.text(
              'serverBrowser.requiredModsIncompleteMessage',
            ),
          );
          return;
        }

        timer.cancel();
        _downloadChecker = null;
        NotificationService.showNotification(
          message: Localization.current.text(
            'serverBrowser.allModsVerified',
            params: {'server': serverInfo.name},
          ),
        );

        if (router.routeInformationProvider.value.uri.toString() != '/home') {
          await router.pushReplacement('/home');
        }
        if (!_isCurrentJoinOperation(operation, selectedServer)) {
          return;
        }
        _finishJoinOperation(operation);
        await _joinServer(
          selectedServer: selectedServer,
          operation: operation,
          modSyncManifest: manifest,
        );
      } on Object catch (error, stackTrace) {
        _logger.severe(
          'MOD_SYNC[client.download_checker.failed]',
          error,
          stackTrace,
        );
        timer.cancel();
        _downloadChecker = null;
        if (_isCurrentJoinOperation(operation, selectedServer)) {
          _finishJoinOperation(operation);
          NotificationService.error(
            title: Localization.current.text(
              'serverBrowser.modVerificationFailed',
            ),
            message: FailureArea.modSync.describe(error),
          );
        }
      } finally {
        _running = false;
      }
    });
  }

  bool _taskBelongsToServer(TaskRecord record, String serverId) {
    final rawMetadata = record.task.metaData;
    if (rawMetadata.isEmpty) {
      return false;
    }
    try {
      final metadata = jsonDecode(rawMetadata);
      return metadata is Map && metadata['serverId'] == serverId;
    } on FormatException {
      return false;
    }
  }
}
