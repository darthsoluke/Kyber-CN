import 'package:kyber_launcher/core/services/user_failure.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_selector/file_selector.dart' show getDirectoryPath;
import 'package:kyber_launcher/features/server_browser/dialogs/mod_source_dialog.dart';
import 'package:kyber_launcher/features/server_browser/services/mod_package_service.dart';

import 'package:background_downloader/background_downloader.dart';
import 'package:collection/collection.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:grpc/grpc.dart' hide Server;
import 'package:go_router/go_router.dart';
import 'package:kyber/gen/Proto/mod_bridge.pb.dart' as mb;
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/routing/app_router.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/download_manager/models/download_link_type.dart'
    as dl;
import 'package:kyber_launcher/features/download_manager/models/download_request.dart';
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
import 'package:kyber_launcher/features/server_browser/services/direct_mod_sync_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:logging/logging.dart';

part 'server_browser_state.dart';

class ServerBrowserCubit extends Cubit<ServerBrowserState> {
  ServerBrowserCubit() : super(const .new());

  static final _logger = Logger('server_browser');

  int _joinOperation = 0;

  @override
  Future<void> close() {
    _invalidateJoinOperation();
    return super.close();
  }

  void selectServer(Object? server) {
    if (identical(state.selectedServer, server)) return;
    _invalidateJoinOperation();
    emit(ServerBrowserState(selectedServer: server));
  }

  // A refresh is not a user selection. Keep the pinned target during a join,
  // including direct invitations which may never appear in a LAN broadcast.
  void refreshSelection(Object? snapshot) {
    final active = state.joiningServer;
    if (active == null) {
      selectServer(snapshot);
      return;
    }
    if (snapshot == null) return;
    final target = snapshot is ServerGroup
        ? snapshot.servers.firstWhereOrNull((s) => s.id == active.id)
        : snapshot as Server;
    if (target != null && _sameJoinTarget(active, target)) return;
    selectServer(snapshot);
  }

  static bool _sameJoinTarget(Server a, Server b) =>
      a.id == b.id &&
      a.ip == b.ip &&
      a.port == b.port &&
      a.requiresPassword == b.requiresPassword &&
      LanServerHelper.isJoinable(a) == LanServerHelper.isJoinable(b) &&
      LanServerHelper.hasApiBackedJoin(a) ==
          LanServerHelper.hasApiBackedJoin(b) &&
      a.meta[LanServerMetadata.modMirrorKey] ==
          b.meta[LanServerMetadata.modMirrorKey] &&
      a.meta[LanServerMetadata.modPackageKey] ==
          b.meta[LanServerMetadata.modPackageKey] &&
      a.meta[LanServerMetadata.modSyncEnabledKey] ==
          b.meta[LanServerMetadata.modSyncEnabledKey] &&
      a.meta[LanServerMetadata.modSyncManifestUrlKey] ==
          b.meta[LanServerMetadata.modSyncManifestUrlKey] &&
      a.meta[LanServerMetadata.modSyncManifestSha256Key] ==
          b.meta[LanServerMetadata.modSyncManifestSha256Key] &&
      const ListEquality<ServerMod>().equals(a.mods, b.mods);

  void clearServer() {
    _invalidateJoinOperation();
    emit(const .new());
  }

  void joinServer({bool enabledDownload = true}) {
    final selectedServer = state.selectedServer;
    if (selectedServer == null || state.joiningServer != null) {
      return;
    }
    final operation = ++_joinOperation;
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
    emit(state.copyWith(joiningServer: serverInfo));
    final requiresAsyncModSyncCheck =
        serverInfo.meta[LanServerMetadata.modSyncEnabledKey] == '1' ||
        serverInfo.meta[LanServerMetadata.modPackageKey] == '1';

    if (requiresAsyncModSyncCheck) {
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

  void cancelJoin() {
    if (state.progress == null) return;
    _invalidateJoinOperation();
    emit(state.copyWith(joiningServer: null));
  }

  void _progress(int operation, String stage, [int done = 0, int total = 0]) {
    if (isClosed || _joinOperation != operation || state.joiningServer == null)
      return;
    final value = (stage: stage, done: done, total: total);
    if (state.progress != value) emit(state.copyWith(progress: value));
  }

  void _invalidateJoinOperation() {
    _joinOperation++;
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

      if (!initialIsLan || initialApiBacked) {
        _progress(operation, 'motion.probe');
        await sl.get<KyberGRPCService>().serverBrowserClient.getServer(
          ServerRequest(id: initialServerData.id),
        );
        if (!_isCurrentJoinOperation(operation, selectedServer)) return;
      }
      emit(state.copyWith(progress: null));
      final result = await showKyberDialog<JoinDialogResult?>(
        context: navigatorKey.currentContext!,
        builder: (_) => CosmeticModsDialog(server: server),
      );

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
        final entries = modSyncManifest.entries;
        _progress(operation, 'motion.verify', 0, entries.length);
        for (final entry in entries) {
          if (!_isCurrentJoinOperation(operation, selectedServer)) return;
          if (!await syncService.hasFile(entry, forceRehash: true)) {
            throw const DirectModSyncException('Mod file hash mismatch');
          }
          _progress(operation, 'motion.verify', entry.id + 1, entries.length);
        }
        if (!_isCurrentJoinOperation(operation, selectedServer)) return;
        emit(state.copyWith(progress: null));
      }
      _logger.info(
        'LAN_STAGE[browser.join.dispatch] '
        'id=${targetServer.id} ip=${targetServer.ip} '
        'port=${targetServer.port}',
      );
      await KyberServerHelper.joinServer(
        targetServer,
        selectedCollection: result.collection,
        modSyncManifest: modSyncManifest,
        spectator: result.spectator,
        password: result.password,
      );
      _finishJoinOperation(operation);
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
    required int operation,
    required String serverId,
    required ServerMod serverMod,
    DirectModSyncEntry? hostedEntry,
  }) async {
    try {
      final downloadUrl =
          hostedEntry == null && mod.link.contains('https://www.nexusmods')
          ? '${mod.link}&file_id=${mod.fileId}'
          : mod.link;
      final filename = mod.link.split('/').last.split('?').first;

      if (hostedEntry == null &&
          downloadUrl.startsWith('https://www.nexusmods')) {
        final result = await _nexusLogin();
        if (!result) {
          throw MissingNexusAuthException();
        }
      }

      if (isClosed || operation != _joinOperation) return false;
      final tasks = await sl.get<DownloadOrchestrator>().activeDownloads();
      if (isClosed || operation != _joinOperation) return false;
      final existingTask = tasks.firstWhereOrNull(
        (record) => hostedEntry != null
            ? _serverHostedTaskMatches(record.task, hostedEntry)
            : record.task.displayName == mod.name,
      );
      if (existingTask != null) {
        if (hostedEntry != null &&
            existingTask.task.url != hostedEntry.downloadUrl) {
          throw const DirectModSyncException('Mod transfer conflict');
        }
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
    } on DirectModSyncException {
      rethrow;
    } on MissingNexusAuthException {
      rethrow;
    } on Object catch (e, s) {
      Logger(
        'server_browser',
      ).severe('Error finding download for ${mod.name}', e, s);
      NotificationService.showNotification(
        message: FailureArea.download.describe(e),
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

    _progress(operation, 'motion.manifest');
    void report(int done, int total) =>
        _progress(operation, 'motion.scan', done, total);
    final modSyncService = DirectModSyncService();
    bool active() => _isCurrentJoinOperation(operation, selectedServer);
    await sl.isReady<ModService>();
    if (!active()) return;
    late final packages = ModPackageService(
      modSyncService,
      ModService.getBasePathAsDir(),
    );
    final viaInvite = serverInfo.meta[LanServerMetadata.modPackageKey] == '1';
    DirectModSyncManifest? modSyncManifest;
    var localPackage = false;
    if (viaInvite) {
      final source = serverInfo.meta[LanServerMetadata.modMirrorKey];
      final cached = await packages.cached(serverInfo);
      if (cached != null) {
        await packages.reuseLocal(cached, active: active, progress: report);
        if (!active()) return;
        var complete = true;
        for (final mod in serverInfo.mods) {
          if (!await modSyncService.isInstalled(mod, cached)) {
            complete = false;
            break;
          }
        }
        if (complete) {
          modSyncManifest = cached;
          localPackage = true;
        }
      }
      if (!active()) return;
      if (modSyncManifest == null &&
          (cached != null ||
              source != null ||
              !hasAllRequiredMods(selectedServer: selectedServer))) {
        final mirror = source == null ? null : Uri.parse(source);
        emit(state.copyWith(progress: null));
        final choice = await showKyberDialog<ModSource>(
          context: navigatorKey.currentContext!,
          builder: (_) =>
              ModSourceDialog(mirror: mirror, allowDownload: allowDownloads),
        );
        if (!active()) return;
        if (choice == null) {
          _finishJoinOperation(operation);
          return;
        }
        if (choice == ModSource.folder) {
          final path = await getDirectoryPath();
          if (!active()) return;
          if (path == null) {
            _finishJoinOperation(operation);
            return;
          }
          localPackage = true;
          modSyncManifest = await showKyberDialog<DirectModSyncManifest>(
            context: navigatorKey.currentContext!,
            barrierDismissible: false,
            dismissWithEsc: false,
            builder: (_) => ModImportDialog(
              packages: packages,
              server: serverInfo,
              folder: Directory(path),
              active: active,
            ),
          );
          if (modSyncManifest == null) {
            _finishJoinOperation(operation);
            return;
          }
        } else if (choice == ModSource.mirror) {
          _progress(operation, 'motion.manifest');
          modSyncManifest = await modSyncService.fetchManifest(
            serverInfo,
            approvedMirror: mirror!,
          );
          if (!active()) return;
          if (modSyncManifest == null)
            throw const DirectModSyncException('Missing external manifest');
          await packages.remember(serverInfo);
          await packages.reuseLocal(
            modSyncManifest,
            active: active,
            progress: report,
          );
        }
      }
    } else {
      modSyncManifest = await modSyncService.fetchManifest(serverInfo);
      if (modSyncManifest != null && active()) {
        await packages.remember(serverInfo);
        await packages.reuseLocal(
          modSyncManifest,
          active: active,
          progress: report,
        );
      }
    }
    if (!active()) return;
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
      await _joinServer(
        selectedServer: selectedServer,
        operation: operation,
        modSyncManifest: modSyncManifest,
      );
      return;
    }

    if (localPackage)
      throw const DirectModSyncException('Missing package file');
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

    _progress(operation, 'motion.queue');
    await sl.isReady<DownloadOrchestrator>();
    if (!_isCurrentJoinOperation(operation, selectedServer)) return;
    if (modSyncManifest != null) {
      var queuedFiles = 0;
      for (final serverMod in missingServerMods) {
        final entries = modSyncManifest.entriesFor(serverMod);
        for (final entry in entries) {
          final installed = await modSyncService.hasFile(entry);
          if (!_isCurrentJoinOperation(operation, selectedServer)) return;
          if (installed) continue;
          if (entry.downloadUrl.isEmpty)
            throw const DirectModSyncException('Missing package file');
          final queued = await _handleDownload(
            mb.Mod(
              name: entry.fileRole == DirectModSyncFileRole.root
                  ? serverMod.name
                  : entry.fileName,
              link: entry.downloadUrl,
              id: serverInfo.mods.indexOf(serverMod).toString(),
            ),
            operation: operation,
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
      await _waitForDownloads(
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
          operation: operation,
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

    await _waitForDownloads(
      selectedServer: selectedServer,
      operation: operation,
      serverInfo: serverInfo,
      modSyncService: modSyncService,
      manifest: null,
      requiredUrls: const <String>{},
    );
  }

  Future<void> _waitForDownloads({
    required Object selectedServer,
    required int operation,
    required Server serverInfo,
    required DirectModSyncService modSyncService,
    required DirectModSyncManifest? manifest,
    required Set<String> requiredUrls,
  }) async {
    final downloads = sl.get<DownloadOrchestrator>();
    while (_isCurrentJoinOperation(operation, selectedServer)) {
      final tasks = await downloads.activeDownloads();
      if (!_isCurrentJoinOperation(operation, selectedServer)) return;
      final required = tasks.where(
        (record) =>
            _taskBelongsToServer(record, serverInfo.id) ||
            requiredUrls.contains(record.task.url) ||
            (manifest != null && _belongsToManifest(record.task, manifest)),
      );
      if (required.any((task) => task.status == TaskStatus.paused)) {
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
      if (required.isEmpty) break;
      _progress(operation, 'motion.remaining', required.length);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (!_isCurrentJoinOperation(operation, selectedServer)) return;

    _progress(operation, 'motion.manifest');
    if (manifest == null) await sl.get<ModService>().refresh();
    for (final mod in serverInfo.mods) {
      final ready = await modSyncService.isInstalled(
        mod,
        manifest,
      );
      if (!_isCurrentJoinOperation(operation, selectedServer)) return;
      if (!ready) {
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
    }
    await returnToLobby(router);
    if (!_isCurrentJoinOperation(operation, selectedServer)) return;
    await _joinServer(
      selectedServer: selectedServer,
      operation: operation,
      modSyncManifest: manifest,
    );
  }

  @visibleForTesting
  static Future<void> returnToLobby(GoRouter navigation) async {
    if (navigation.routerDelegate.currentConfiguration.last.matchedLocation ==
        '/home')
      return;
    navigation.go('/home');
    await WidgetsBinding.instance.endOfFrame;
  }

  bool _belongsToManifest(Task task, DirectModSyncManifest manifest) {
    try {
      final data = jsonDecode(task.metaData);
      return data is Map &&
          data['source'] == 'serverHosted' &&
          manifest.entries.any(
            (entry) =>
                data['sha256'] == entry.sha256 &&
                data['relativePath'] == entry.relativePath,
          );
    } on FormatException {
      return false;
    }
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
