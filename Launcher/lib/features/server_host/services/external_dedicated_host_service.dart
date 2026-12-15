import 'package:kyber/diagnostics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:kyber_launcher/main.dart' show box;
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_host/services/public_invite_controller.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/features/map_rotation/models/map_rotation_entry.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/features/mods/extensions/frosty_collection_extension.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/server_host/models/host_start_progress_event.dart';
import 'package:kyber_launcher/features/server_host/services/dedicated_host_user_config_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:path/path.dart' as p;

enum ExternalDedicatedHostStatus {
  idle,
  starting,
  running,
  failed,
  stopping
  ;

  bool accepts(ExternalDedicatedHostStatus next) {
    if (next == this) return true;
    return switch (this) {
      idle => next == starting || next == running || next == failed,
      starting => next == running || next == stopping || next == failed,
      running => next == stopping || next == failed,
      stopping => next == idle || next == failed,
      failed => next == idle || next == starting || next == stopping,
    };
  }
}

class ExternalDedicatedHostState {
  const ExternalDedicatedHostState({
    required this.status,
    this.pid,
    this.serverName,
    this.port,
    this.interfacePort,
    this.discoveryPort = LanServerProtocol.discoveryPort,
    this.modSyncPort = LanServerProtocol.defaultModSyncPort,
    this.stdoutPath,
    this.stderrPath,
    this.error,
    this.startedAt,
    this.hostCollection,
    this.modSyncEnabled = false,
    this.logs = const [],
  });

  const ExternalDedicatedHostState.idle()
    : this(status: ExternalDedicatedHostStatus.idle);

  final ExternalDedicatedHostStatus status;
  final int? pid;
  final String? serverName;
  final int? port;
  final int? interfacePort;
  final int discoveryPort;
  final int modSyncPort;
  final String? stdoutPath;
  final String? stderrPath;
  final String? error;
  final DateTime? startedAt;
  final ModCollectionMetaData? hostCollection;
  final bool modSyncEnabled;
  final List<String> logs;

  bool get isRunning => status == ExternalDedicatedHostStatus.running;

  ExternalDedicatedHostState copyWith({
    ExternalDedicatedHostStatus? status,
    int? pid,
    String? serverName,
    int? port,
    int? interfacePort,
    int? discoveryPort,
    int? modSyncPort,
    String? stdoutPath,
    String? stderrPath,
    String? error,
    DateTime? startedAt,
    bool? modSyncEnabled,
    List<String>? logs,
  }) {
    return ExternalDedicatedHostState(
      status: status ?? this.status,
      pid: pid ?? this.pid,
      serverName: serverName ?? this.serverName,
      port: port ?? this.port,
      interfacePort: interfacePort ?? this.interfacePort,
      discoveryPort: discoveryPort ?? this.discoveryPort,
      modSyncPort: modSyncPort ?? this.modSyncPort,
      stdoutPath: stdoutPath ?? this.stdoutPath,
      stderrPath: stderrPath ?? this.stderrPath,
      error: error ?? this.error,
      startedAt: startedAt ?? this.startedAt,
      hostCollection: hostCollection,
      modSyncEnabled: modSyncEnabled ?? this.modSyncEnabled,
      logs: logs ?? this.logs,
    );
  }
}

class ExternalDedicatedHostException implements Exception {
  const ExternalDedicatedHostException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ExternalDedicatedHostCancelledException
    extends ExternalDedicatedHostException {
  const ExternalDedicatedHostCancelledException()
    : super('Dedicated server startup was cancelled.');
}

class DedicatedHostReport {
  DedicatedHostReport(this.lines);

  final List<String> lines;

  String? _session(String prefix) {
    final pattern = RegExp('^$prefix: ([0-9]+-[0-9]+)\$');
    return lines.map(pattern.firstMatch).nonNulls.firstOrNull?.group(1);
  }

  int? _port(String key) {
    final prefix = '$key: ';
    final line = lines.where((value) => value.startsWith(prefix)).firstOrNull;
    return line == null ? null : int.parse(line.substring(prefix.length));
  }

  int get gamePort => _port('Server UDP port')!;
  int get interfacePort => _port('Interface port') ?? 19103;
  int get discoveryPort =>
      _port('Discovery UDP port') ?? LanServerProtocol.discoveryPort;
  int get modSyncPort =>
      _port('Mod sync TCP port') ?? LanServerProtocol.defaultModSyncPort;
  bool get modSyncEnabled => lines.contains('Mod sync: enabled');

  String? get created => _session('Dedicated session created');
  String? get session => created ?? _session('Dedicated session');
  bool get running => lines.any(
    (line) => line.startsWith('Dedicated host process: running (PID: '),
  );
  bool get partial => lines.any(
    (line) => line.startsWith('Dedicated host process: partial (PID: '),
  );
  bool confirmsStopped(int exitCode) =>
      exitCode == 0 &&
      !running &&
      !partial &&
      lines.contains('Dedicated host process: not running');
}

class ExternalDedicatedHostService extends ChangeNotifier {
  String? _session;
  String? _roomPassword;
  String? get roomPassword => _state.isRunning ? _roomPassword : null;
  final sharing = PublicInviteController();
  ExternalDedicatedHostState _state = const ExternalDedicatedHostState.idle();
  Future<void>? _startInFlight;
  Future<void>? _stopInFlight;
  File? _cancelSignal;
  bool _startCancellationRequested = false;
  Timer? _healthTimer;
  bool _healthCheckRunning = false;
  bool _recovering = false;
  int _healthFailureCount = 0;

  ExternalDedicatedHostState get state => _state;
  bool get hasActiveSession => switch (_state.status) {
    ExternalDedicatedHostStatus.idle => false,
    ExternalDedicatedHostStatus.failed => needsCleanup,
    _ => true,
  };
  bool get lanRuleUnconfirmed =>
      _state.logs.any((line) => line.startsWith('LAN_RULE_UNCONFIRMED:'));
  bool get needsCleanup =>
      _state.status == ExternalDedicatedHostStatus.failed && _session != null;

  Future<void> start({
    required String serverName,
    required int port,
    required int maxPlayers,
    required String? password,
    required bool passwordPresent,
    required bool modSyncEnabled,
    required ModCollectionMetaData collection,
    required List<MapRotationEntry> mapEntries,
    required List<String> startupCommands,
    HostStartProgressSink? onProgress,
  }) async {
    if (_recovering ||
        _stopInFlight != null ||
        _startInFlight != null ||
        _state.status == ExternalDedicatedHostStatus.stopping ||
        _state.status == ExternalDedicatedHostStatus.starting) {
      throw const ExternalDedicatedHostException(
        'A BFII host server is already starting.',
      );
    }

    if (needsCleanup) {
      throw const ExternalDedicatedHostException('Dedicated cleanup required');
    }
    if (_state.status == ExternalDedicatedHostStatus.running ||
        _session != null) {
      throw const ExternalDedicatedHostException(
        'A BFII host server is already running.',
      );
    }

    _startCancellationRequested = false;
    _setState(
      ExternalDedicatedHostState(
        status: ExternalDedicatedHostStatus.starting,
        serverName: serverName,
        port: port,
        interfacePort: 19103,
        logs: const ['Preparing dedicated server startup...'],
      ),
    );

    final operation = _startInternal(
      serverName: serverName,
      port: port,
      maxPlayers: maxPlayers,
      password: password,
      passwordPresent: passwordPresent,
      modSyncEnabled: modSyncEnabled,
      collection: collection.copyWith(
        mods: List.unmodifiable(collection.mods.map((m) => m.copyWith())),
      ),
      mapEntries: mapEntries,
      startupCommands: startupCommands,
      onProgress: onProgress,
    );
    _startInFlight = operation;
    try {
      await operation;
    } on Object catch (error) {
      if (_state.status == ExternalDedicatedHostStatus.starting ||
          (_state.status == ExternalDedicatedHostStatus.stopping &&
              _session != null)) {
        final message = error is ExternalDedicatedHostException
            ? error.message
            : 'Dedicated server startup failed: $error';
        _setState(
          _state.copyWith(
            status: ExternalDedicatedHostStatus.failed,
            error: message,
            logs: [..._state.logs, message],
          ),
        );
      }
      rethrow;
    } finally {
      if (identical(_startInFlight, operation)) {
        _startInFlight = null;
      }
    }
  }

  Future<void> cancelStart() async {
    if (_state.status == ExternalDedicatedHostStatus.starting) {
      _startCancellationRequested = true;
      _setState(_state.copyWith(status: ExternalDedicatedHostStatus.stopping));
      _appendLog('Dedicated server startup cancellation requested.');
      try {
        _cancelSignal?.createSync();
      } on FileSystemException catch (error) {
        _appendLog(error.message);
      }
    } else if (!_startCancellationRequested ||
        _state.status != ExternalDedicatedHostStatus.stopping) {
      return;
    }

    final inFlight = _startInFlight;
    if (inFlight != null) {
      try {
        await inFlight;
      } on ExternalDedicatedHostCancelledException {
        // Cancellation is the expected terminal state for this operation.
      } on Object {
        if (_session != null) rethrow;
      }
    }

    if (_state.status == ExternalDedicatedHostStatus.stopping) {
      _setState(const ExternalDedicatedHostState.idle());
    }
  }

  Future<void> _startInternal({
    required String serverName,
    required int port,
    required int maxPlayers,
    required String? password,
    required bool passwordPresent,
    required bool modSyncEnabled,
    required ModCollectionMetaData collection,
    required List<MapRotationEntry> mapEntries,
    required List<String> startupCommands,
    HostStartProgressSink? onProgress,
  }) async {
    final launchConfig = await sl
        .get<DedicatedHostUserConfigService>()
        .resolveLaunchConfig();
    _throwIfStartCancelled();
    final runtime = launchConfig.runtime;
    final modSyncRequested = modSyncEnabled;
    final serverHostedModSync =
        modSyncRequested && collection.containsGameplayMods();

    _throwIfStartCancelled();
    final tempDir = await Directory.systemTemp.createTemp('kyber_host_');
    try {
      final rawMods = await _writeRawModsIfNeeded(tempDir, collection);
      final startupFile = await _writeStartupCommandsIfNeeded(
        tempDir,
        startupCommands,
      );
      _throwIfStartCancelled();
      final firstMap = mapEntries.first;
      const serverInterfacePort = 19103;

      final args = [
        '-Action',
        'Host',
        '-CliExe',
        runtime.cliExePath,
        '-GamePath',
        launchConfig.gamePath,
        '-ModulePath',
        runtime.modulePath,
        '-ServerName',
        serverName,
        '-ServerPort',
        port.toString(),
        '-ServerInterfacePort',
        serverInterfacePort.toString(),
        '-MaxPlayers',
        maxPlayers.toString(),
        '-Map',
        firstMap.map,
        '-Mode',
        firstMap.mode,
        '-LicenseMode',
        launchConfig.licenseMode.value,
        '-CredentiallessHost',
        '-ReadyTimeoutSeconds',
        '480',
        '-LogStallTimeoutSeconds',
        '240',
        if (rawMods != null) ...[
          '-RawMods',
          rawMods.path,
        ],
        if (startupFile != null) ...[
          '-StartupCommands',
          startupFile.path,
        ],
      ];

      _cancelSignal = File(p.join(tempDir.path, 'cancel'));
      final environment = Map<String, String>.from(Platform.environment)
        ..['KYBER_CANCEL_FILE'] = _cancelSignal!.path
        ..['KYBER_DEDICATED_LICENSE_MODE'] = launchConfig.licenseMode.value
        ..['KYBER_CREDENTIALLESS_HOST'] = '1'
        ..['KYBER_MAP_ROTATION'] = _encodeMapRotation(mapEntries)
        ..['KYBER_ONLINE_MODE'] = '0'
        ..['KYBER_SERVER_MOD_SYNC_ENABLED'] = serverHostedModSync ? '1' : '0'
        ..remove('KYBER_DEDICATED_CREDENTIALS')
        ..remove('KYBER_BFII_HOST_CREDENTIALS')
        ..remove('KYBER_SERVER_PASSWORD')
        ..remove('KYBER_MOD_SYNC_PUBLIC_BASE_URL')
        ..remove('KYBER_LICENSE_ENDPOINT')
        ..remove('KYBER_LICENSE_AUTH_TOKEN')
        ..remove('MAXIMA_CREDENTIALS');
      if (passwordPresent) {
        environment['KYBER_SERVER_PASSWORD'] = password!;
      }
      if (launchConfig.denuvoToken?.isNotEmpty == true) {
        environment['KYBER_DEDICATED_DENUVO_TOKEN'] = launchConfig.denuvoToken!;
      }

      _setState(
        ExternalDedicatedHostState(
          status: ExternalDedicatedHostStatus.starting,
          serverName: serverName,
          port: port,
          interfacePort: serverInterfacePort,
          modSyncEnabled: serverHostedModSync,
          hostCollection: collection,
          logs: [
            'Checking that no BFII process conflicts with startup...',
            'Using passwordless direct host mode; EA passwords are not passed.',
            'BFII license mode: ${launchConfig.licenseMode.value}.',
            if (serverHostedModSync) 'Server-hosted mod downloads requested.',
            if (!modSyncRequested) 'Server-hosted mod downloads disabled.',
            if (modSyncRequested && !serverHostedModSync)
              'Server-hosted mod downloads skipped: no Mods are selected.',
            'Requesting a local control port.',
            'Starting external BFII host helper...',
          ],
        ),
      );
      _emitProgressLine(
        onProgress,
        'Checking that no BFII process conflicts with startup...',
      );
      _emitProgressLine(
        onProgress,
        'Using passwordless direct host mode; EA passwords are not passed.',
      );
      _emitProgressLine(
        onProgress,
        'BFII license mode: ${launchConfig.licenseMode.value}.',
      );
      _emitProgressLine(
        onProgress,
        serverHostedModSync
            ? 'Server-hosted mod downloads requested.'
            : modSyncRequested
            ? 'Server-hosted mod downloads skipped: no Mods are selected.'
            : 'Server-hosted mod downloads disabled.',
      );
      _emitProgressLine(
        onProgress,
        'Requesting a local control port.',
      );
      _emitProgressLine(onProgress, 'Starting external BFII host helper...');

      late final Process process;
      _throwIfStartCancelled();
      try {
        process = await Process.start(
          'powershell.exe',
          _powerShellArgs(runtime.scriptPath, args),
          environment: environment,
          includeParentEnvironment: false,
          workingDirectory: runtime.workingDirectory,
        );
      } on Object catch (e) {
        _throwIfStartCancelled();
        final message = 'Failed to start external BFII host helper: $e';
        _setState(
          _state.copyWith(
            status: ExternalDedicatedHostStatus.failed,
            error: message,
          ),
        );
        _emitProgressLine(
          onProgress,
          message,
          status: HostStartProgressStatus.error,
        );
        throw ExternalDedicatedHostException(message);
      }

      final stdoutLines = <String>[];
      final stderrLines = <String>[];
      final stdoutDone = Completer<void>();
      final stderrDone = Completer<void>();
      // ignore: cancel_subscriptions
      final stdoutSub = process.stdout
          .transform(systemEncoding.decoder)
          .transform(const LineSplitter())
          .map(safeDiagnostic)
          .listen((line) {
            stdoutLines.add(line);
            _appendLog(line);
            _emitProgressLine(onProgress, line);
          }, onDone: stdoutDone.complete);
      // ignore: cancel_subscriptions
      final stderrSub = process.stderr
          .transform(systemEncoding.decoder)
          .transform(const LineSplitter())
          .map(safeDiagnostic)
          .listen((line) {
            stderrLines.add(line);
            if (line.startsWith('HOST_ERROR: ')) return;
            final logLine = 'ERR: $line';
            _appendLog(logLine);
            _emitProgressLine(onProgress, logLine);
          }, onDone: stderrDone.complete);

      final exitCode = await process.exitCode;
      await _cleanupHelperStreams(
        stdoutDone: stdoutDone.future,
        stderrDone: stderrDone.future,
        stdoutSub: stdoutSub,
        stderrSub: stderrSub,
      );

      final report = DedicatedHostReport(stdoutLines);
      if (!_startCancellationRequested &&
          exitCode == 0 &&
          report.session != null &&
          _hasReadyOutput(stdoutLines)) {
        _session = report.session;
        _roomPassword = passwordPresent ? password : null;
        _setRunning(report);
        // Keep the exact root paths, not an editable collection ID.
        try {
          await box.put('dedicatedLoadout', {
            'session': report.session,
            'mods': collection.mods.toList(),
          });
        } on Object catch (error) {
          _appendLog('Could not save room loadout: $error');
        }
        _emitProgressLine(
          onProgress,
          'External BFII host helper completed; server process is running.',
          status: HostStartProgressStatus.success,
        );
        return;
      }

      _session = report.created;
      if (_session != null) {
        _setState(_state.copyWith(port: report.gamePort));
        await _stopOwned(report.gamePort, onProgress: onProgress);
      }
      _throwIfStartCancelled();
      final reason = stderrLines
          .where((line) => line.startsWith('HOST_ERROR: '))
          .lastOrNull;
      throw ExternalDedicatedHostException(
        reason?.substring('HOST_ERROR: '.length) ??
            _tail(
              stderrLines.isEmpty ? stdoutLines : stderrLines,
              8,
            ).join('\n'),
      );
    } finally {
      _cancelSignal = null;
      if (tempDir.existsSync()) {
        try {
          await tempDir.delete(recursive: true);
        } on FileSystemException catch (error) {
          _appendLog(
            'Temporary startup directory cleanup was deferred: '
            '${error.message}',
          );
        }
      }
    }
  }

  void _throwIfStartCancelled() {
    if (_startCancellationRequested) {
      throw const ExternalDedicatedHostCancelledException();
    }
  }

  Future<void> _stopOwned(
    int port, {
    HostStartProgressSink? onProgress,
  }) async {
    for (final action in ['Stop', 'Status']) {
      final result = await _runRuntimeAction(action, port: port);
      final stdout = result.stdout as String;
      _appendProcessRunOutput(
        stdout: stdout,
        stderr: result.stderr as String,
        onProgress: onProgress,
      );
      final report = DedicatedHostReport(const LineSplitter().convert(stdout));
      if (action == 'Status'
          ? !report.confirmsStopped(result.exitCode)
          : result.exitCode != 0) {
        throw ExternalDedicatedHostException(
          'Failed to stop the external BFII host on port $port: '
          '$action exited with code ${result.exitCode}. '
          'The server may still be running.',
        );
      }
    }
    _session = null;
    _roomPassword = null;
  }

  Future<void> recover() async {
    if (_recovering ||
        _startInFlight != null ||
        _state.status != ExternalDedicatedHostStatus.idle) {
      return;
    }

    _recovering = true;
    try {
      final port = Preferences.hostServer.port;
      final result = await _runRuntimeAction(
        'Status',
        port: port,
        discover: true,
      );
      final stdout = result.stdout as String;
      final lines = const LineSplitter().convert(stdout.trim());
      final report = DedicatedHostReport(lines);
      if (_state.status != ExternalDedicatedHostStatus.idle ||
          result.exitCode != 0 ||
          report.session == null ||
          (!report.running && !report.partial)) {
        return;
      }

      final actualPort = report.gamePort;
      final serverName = Preferences.hostServer.name;
      _session = report.session;
      _roomPassword = Preferences.hostServer.password;
      final snapshot = box.get('dedicatedLoadout') as Map?;
      final loadout = snapshot?['session'] == report.session
          ? ModCollectionMetaData(
              localId: report.session!,
              title: serverName,
              mods: List<CollectionMod>.from(snapshot!['mods'] as List),
            )
          : null;
      _setState(
        ExternalDedicatedHostState(
          status: report.partial
              ? ExternalDedicatedHostStatus.failed
              : ExternalDedicatedHostStatus.running,
          error: report.partial ? 'Dedicated server startup failed.' : null,
          hostCollection: loadout,
          pid: _parseStatusPid(stdout),
          serverName: serverName,
          modSyncEnabled: report.modSyncEnabled,
          port: actualPort,
          interfacePort: report.interfacePort,
          discoveryPort: report.discoveryPort,
          modSyncPort: report.modSyncPort,
          stdoutPath: _parseStatusPath(lines, 'stdout:'),
          stderrPath: _parseStatusPath(lines, 'stderr:'),
          startedAt: DateTime.now(),
          logs: [
            'Recovered an existing dedicated server process.',
            ...lines.where((line) => line.trim().isNotEmpty),
          ],
        ),
      );
      if (report.running) _startHealthMonitor();
    } on Object {
      // Recovery is best effort. A missing or unconfigured runtime should not
      // turn normal Launcher startup into a visible host failure.
    } finally {
      _recovering = false;
    }
  }

  Future<ProcessResult> _runRuntimeAction(
    String action, {
    required int port,
    bool discover = false,
  }) async {
    final runtime = sl
        .get<DedicatedHostUserConfigService>()
        .resolveRuntimeLayout();
    return Process.run(
      'powershell.exe',
      _powerShellArgs(runtime.scriptPath, [
        '-Action',
        action,
        '-ServerPort',
        port.toString(),
        if (discover) '-Discover',
        if (action == 'Stop') ...['-ExpectedSession', _session!],
      ]),
      workingDirectory: runtime.workingDirectory,
    );
  }

  int? _parseStatusPid(String stdout) {
    final match = RegExp(
      r'Dedicated host process: (?:running|partial) \(PID: (\d+),',
    ).firstMatch(stdout);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  String? _parseStatusPath(List<String> lines, String prefix) {
    for (final line in lines) {
      if (line.startsWith(prefix)) {
        final value = line.substring(prefix.length).trim();
        return value.isEmpty ? null : value;
      }
    }
    return null;
  }

  void _startHealthMonitor() {
    _healthTimer?.cancel();
    _healthFailureCount = 0;
    _healthTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => unawaited(_checkHealth()),
    );
  }

  Future<void> _checkHealth() async {
    if (_healthCheckRunning ||
        _state.status != ExternalDedicatedHostStatus.running) {
      return;
    }

    final session = _state.startedAt;
    _healthCheckRunning = true;
    try {
      final port = _state.port ?? Preferences.hostServer.port;
      final result = await _runRuntimeAction('Status', port: port);
      final stdout = result.stdout as String;
      if (_state.status != ExternalDedicatedHostStatus.running ||
          session != _state.startedAt)
        return;
      final report = DedicatedHostReport(const LineSplitter().convert(stdout));
      if (result.exitCode == 0 &&
          report.running &&
          report.session == _session) {
        _healthFailureCount = 0;
        final pid = _parseStatusPid(stdout);
        if (pid != null && pid != _state.pid) {
          _setState(_state.copyWith(pid: pid));
        }
        return;
      }
      _healthFailureCount++;
    } on Object {
      if (session == _state.startedAt) _healthFailureCount++;
    } finally {
      _healthCheckRunning = false;
    }

    if (session != _state.startedAt ||
        _healthFailureCount < 2 ||
        _state.status != ExternalDedicatedHostStatus.running) {
      return;
    }

    const message =
        'Dedicated server process is no longer running. Review the server '
        'logs, then restart it.';
    _setState(
      _state.copyWith(
        status: ExternalDedicatedHostStatus.failed,
        error: message,
        logs: [..._state.logs, message],
      ),
    );
  }

  Future<void> cleanupOrphans({HostStartProgressSink? onProgress}) async {
    if (!needsCleanup)
      throw const ExternalDedicatedHostException(
        'No owned session to clean up',
      );
    await stop();
  }

  Future<void> stop() async {
    final existingOperation = _stopInFlight;
    if (existingOperation != null) {
      return existingOperation;
    }

    final operation = _stopInternal();
    _stopInFlight = operation;
    try {
      await operation;
    } finally {
      if (identical(_stopInFlight, operation)) {
        _stopInFlight = null;
      }
    }
  }

  Future<void> _stopInternal() async {
    final port = _state.port ?? Preferences.hostServer.port;
    if (_state.status == ExternalDedicatedHostStatus.starting ||
        (_state.status == ExternalDedicatedHostStatus.stopping &&
            _startCancellationRequested)) {
      return cancelStart();
    }
    if (_state.status == ExternalDedicatedHostStatus.idle) return;

    _setState(_state.copyWith(status: ExternalDedicatedHostStatus.stopping));
    try {
      if (_session != null) await _stopOwned(port);

      _setState(
        ExternalDedicatedHostState(
          status: ExternalDedicatedHostStatus.idle,
          logs: _state.logs,
        ),
      );
    } on Object catch (error) {
      final message = error is ExternalDedicatedHostException
          ? error.message
          : 'Failed to stop the external BFII host on port $port: $error. '
                'The server may still be running; stop BFII/Kyber host '
                'processes manually before retrying.';
      _setState(
        _state.copyWith(
          status: ExternalDedicatedHostStatus.failed,
          error: message,
          logs: [..._state.logs, message],
        ),
      );
      throw ExternalDedicatedHostException(message);
    }
  }

  void _appendProcessRunOutput({
    required String stdout,
    required String stderr,
    HostStartProgressSink? onProgress,
  }) {
    final cleanStdout = stdout.trim();
    final cleanStderr = stderr.trim();
    if (cleanStdout.isNotEmpty) {
      for (final line in const LineSplitter().convert(cleanStdout)) {
        _appendLog(line);
        _emitProgressLine(onProgress, line);
      }
    }
    if (cleanStderr.isNotEmpty) {
      for (final line in const LineSplitter().convert(cleanStderr)) {
        final logLine = 'ERR: $line';
        _appendLog(logLine);
        _emitProgressLine(onProgress, logLine);
      }
    }
  }

  String _encodeMapRotation(List<MapRotationEntry> mapEntries) {
    final lines = mapEntries
        .map((entry) => '${entry.mode};${entry.map}')
        .join('\n');
    return base64.encode(utf8.encode(lines));
  }

  Future<File?> _writeRawModsIfNeeded(
    Directory tempDir,
    ModCollectionMetaData collection,
  ) async {
    final resolvedMods = collection.getLocalMods();
    if (resolvedMods.contains(null)) {
      throw const ExternalDedicatedHostException(
        'The selected Mod collection contains missing files. Repair the '
        'collection before starting the dedicated server.',
      );
    }

    final rootPaths = <String>[];
    final loadPaths = <String>[];
    for (final mod in resolvedMods.whereType<FrostyMod>()) {
      rootPaths.add(mod.filename);
      if (!mod.isCollection) {
        loadPaths.add(mod.filename);
        continue;
      }

      final dependencies = mod.getMods();
      if (dependencies == null || dependencies.isEmpty) {
        throw ExternalDedicatedHostException(
          'Frosty collection "${mod.details.name}" has no loadable Mod files.',
        );
      }
      if (dependencies.any(
        (path) => p.extension(path).toLowerCase() == '.fbcollection',
      )) {
        throw ExternalDedicatedHostException(
          'Nested Frosty collections are not supported: '
          '${mod.details.name}',
        );
      }
      loadPaths.addAll(dependencies);
    }

    if (loadPaths.isEmpty) {
      return null;
    }

    final file = File(p.join(tempDir.path, 'raw_mods.json'));
    await file.writeAsString(
      jsonEncode({
        'basePath': ModService.getBasePath(),
        'rootPaths': rootPaths,
        'loadPaths': loadPaths,
      }),
    );
    return file;
  }

  Future<File?> _writeStartupCommandsIfNeeded(
    Directory tempDir,
    List<String> startupCommands,
  ) async {
    if (startupCommands.isEmpty) {
      return null;
    }

    final file = File(p.join(tempDir.path, 'startup_commands.txt'));
    await file.writeAsString(startupCommands.join('\n'));
    return file;
  }

  int? _parseHostPid(List<String> lines) {
    final patterns = [
      RegExp(r'Dedicated server ready\. PID: (\d+)'),
      RegExp(r'Dedicated server already running\. PID: (\d+)'),
    ];
    for (final line in lines) {
      for (final pattern in patterns) {
        final match = pattern.firstMatch(line);
        if (match != null) {
          return int.tryParse(match.group(1)!);
        }
      }
    }

    return null;
  }

  bool _hasReadyOutput(List<String> lines) {
    return lines.any(_lineMarksReadyToReturn);
  }

  bool _lineMarksReadyToReturn(String line) {
    return line.startsWith('Dedicated server ready.') ||
        line.startsWith('Dedicated server already running.');
  }

  List<String> _tail(List<String> lines, int maxLines) {
    if (lines.length <= maxLines) {
      return lines;
    }

    return lines.sublist(lines.length - maxLines);
  }

  String? _parsePath(List<String> lines, String prefix) {
    for (final line in lines) {
      if (line.startsWith(prefix)) {
        return line.substring(prefix.length).trim();
      }
    }

    return null;
  }

  void _appendLog(String line) {
    _setState(_state.copyWith(logs: _tail([..._state.logs, line], 180)));
  }

  void _setRunning(DedicatedHostReport report) {
    final stdoutLines = report.lines;
    _setState(
      _state.copyWith(
        status: ExternalDedicatedHostStatus.running,
        pid: _parseHostPid(stdoutLines),
        port: report.gamePort,
        interfacePort: report.interfacePort,
        discoveryPort: report.discoveryPort,
        modSyncPort: report.modSyncPort,
        modSyncEnabled: report.modSyncEnabled,
        stdoutPath: _parsePath(stdoutLines, 'Server log:'),
        startedAt: DateTime.now(),
      ),
    );
    _startHealthMonitor();
  }

  Future<void> _cleanupHelperStreams({
    required Future<void> stdoutDone,
    required Future<void> stderrDone,
    required StreamSubscription<String> stdoutSub,
    required StreamSubscription<String> stderrSub,
  }) async {
    try {
      await Future.wait([stdoutDone, stderrDone]).timeout(
        const Duration(seconds: 2),
      );
    } on Object {
      // The host process is already ready; stream cleanup must not keep the UI
      // dialog open if the helper keeps a pipe alive longer than expected.
    }

    await stdoutSub.cancel();
    await stderrSub.cancel();
  }

  void _emitProgressLine(
    HostStartProgressSink? onProgress,
    String message, {
    HostStartProgressStatus status = HostStartProgressStatus.running,
  }) {
    onProgress?.call(
      HostStartProgressEvent(
        message: message,
        status: status,
      ),
    );
  }

  void _setState(ExternalDedicatedHostState state) {
    if (!_state.status.accepts(state.status)) {
      throw StateError(
        'Invalid host transition: ${_state.status} -> ${state.status}',
      );
    }
    if (_state.status == ExternalDedicatedHostStatus.running &&
        state.status != ExternalDedicatedHostStatus.running) {
      sharing.disconnect();
    }
    if (state.status != ExternalDedicatedHostStatus.running) {
      _healthTimer?.cancel();
      _healthTimer = null;
      _healthFailureCount = 0;
    }
    _state = state;
    notifyListeners();
  }

  @override
  void dispose() {
    _healthTimer?.cancel();
    _healthTimer = null;
    sharing.dispose();
    super.dispose();
  }

  List<String> _powerShellArgs(String scriptPath, List<String> args) {
    return [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      scriptPath,
      ...args,
    ];
  }
}
