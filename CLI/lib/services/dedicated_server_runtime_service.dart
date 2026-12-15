import 'package:kyber/diagnostics.dart';
import 'dart:async';
import 'dart:io';

import 'package:grpc/grpc.dart';
import 'package:kyber/gen/Proto/kyber_common.pb.dart' as common;
import 'package:kyber/gen/Proto/kyber_interface.pbgrpc.dart' as iface;
import 'package:kyber_cli/command_runner.dart';
import 'package:kyber_cli/gen/api/maxima.dart';
import 'package:kyber_cli/models/maxima_instance.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart';

final class DedicatedServerRuntimeException implements Exception {
  const DedicatedServerRuntimeException(this.message);

  final String message;

  @override
  String toString() => message;
}

final class DedicatedServerRuntimeService {
  const DedicatedServerRuntimeService({required Logger logger})
    : _logger = logger;

  final Logger _logger;

  Future<int> start({
    required String gamePath,
    required String modulePath,
    required int interfacePort,
    required int serverPort,
    required List<FrostyMod> gameplayMods,
    required List<String> gameArgs,
    required String? credentials,
    Future<void> Function()? onStarted,
  }) async {
    _validateGameExecutable(gamePath);
    final runtimeFiles = _resolveRuntimeFiles(modulePath);
    _installRuntimeFiles(gamePath: gamePath, runtimeFiles: runtimeFiles);

    int? pid;
    late final int hostPid;

    try {
      try {
        hostPid = await _startDedicatedHostProcess(
          gamePath: gamePath,
          gameArgs: gameArgs,
          credentials: credentials,
        );
        pid = hostPid;
        await onStarted?.call();
      } catch (e) {
        throw DedicatedServerRuntimeException(
          'Failed to start BFII host-server process: ${_formatStartError(e)}',
        );
      }

      _logger
        ..info('BFII host-server process started with PID: $hostPid')
        ..info('Injecting Kyber from ${runtimeFiles.kyberModule}');

      try {
        await injectKyber(pid: hostPid, path: runtimeFiles.kyberModule);
      } catch (e) {
        throw DedicatedServerRuntimeException(
          'Failed to inject Kyber into BFII host-server process $hostPid: $e',
        );
      }

      sl.registerSingleton<MaximaGameInstance>(
        MaximaGameInstance(
          pid: hostPid,
          isDedicated: true,
          clientService: .new('', 0),
          mods: gameplayMods,
        ),
      );

      await _waitForDedicatedServerReady(
        interfacePort: interfacePort,
        expectedServerPort: serverPort,
      );
    } catch (error) {
      // Never terminate an unrelated game, activation UI or shared EA service.
      if (pid != null && Platform.isWindows) {
        Process.killPid(pid);
      }
      if (error is DedicatedServerRuntimeException) rethrow;
      throw DedicatedServerRuntimeException(
        'Dedicated server readiness check failed: $error',
      );
    }
    return hostPid;
  }

  Future<int> _startDedicatedHostProcess({
    required String gamePath,
    required List<String> gameArgs,
    required String? credentials,
  }) {
    final parsedCredentials = _parseCredentials(credentials);
    return startGame(
      gameSlug: 'star-wars-battlefront-2',
      gamePathOverride: gamePath,
      gameArgs: gameArgs,
      user: parsedCredentials?.user,
      pass: parsedCredentials?.pass,
    );
  }

  _DedicatedServerCredentials? _parseCredentials(String? credentials) {
    if (credentials == null || credentials.trim().isEmpty) {
      return null;
    }

    final split = credentials.split(':');
    if (split.length != 2 || split.first.isEmpty || split.last.isEmpty) {
      throw const DedicatedServerRuntimeException(
        'Invalid credentials format. Use persona:password',
      );
    }

    return _DedicatedServerCredentials(user: split.first, pass: split.last);
  }

  String _formatStartError(Object error) {
    final message = safeDiagnostic(error);
    const credentiallessLicenseMarker =
        'credentialless launch requires a valid local license for content';
    if (message.contains(credentiallessLicenseMarker)) {
      return 'Passwordless direct host mode could not find a valid local BFII '
          'license on this Windows machine. Sign in through the normal '
          'EA/Maxima OAuth flow and retry with BFII license mode set to '
          'refresh.';
    }

    const credentiallessMachineMarker =
        'credentialless launch local license for content';
    if (message.contains(credentiallessMachineMarker)) {
      return 'Passwordless direct host mode found a BFII license, but it was '
          'generated for a different machine or stale EA runtime state. Retry '
          'with BFII license mode set to refresh so Maxima can regenerate '
          r'C:\ProgramData\Electronic Arts\EA Services\License\1035052.dlf '
          'through the normal EA OAuth session.';
    }

    if (message.contains('INVALID_PASSWORD')) {
      return 'EA/Maxima credentials were rejected (INVALID_PASSWORD). '
          'Open BFII Dedicated Host settings, re-enter the account password, '
          'then retry.';
    }

    if (message.contains('Invalid Cipher') ||
        message.contains('Invalid license')) {
      return 'BFII rejected the local EA license (Invalid Cipher). '
          'Stop all BFII host processes, sign in through the normal '
          'EA/Maxima OAuth flow, and retry with BFII license mode set to '
          'refresh.';
    }

    return message.split('Stack backtrace:').first.trim();
  }

  void _validateGameExecutable(String gamePath) {
    if (!File(gamePath).existsSync()) {
      throw DedicatedServerRuntimeException(
        'game-path points to a missing file: $gamePath',
      );
    }
  }

  _DedicatedServerRuntimeFiles _resolveRuntimeFiles(String modulePath) {
    if (!Directory(modulePath).existsSync()) {
      throw DedicatedServerRuntimeException(
        'module-path points to a missing directory: $modulePath',
      );
    }

    final missing = <String>[];
    final kyberModule = join(modulePath, 'Kyber.dll');
    final vivoxSdk = join(modulePath, 'vivoxsdk.dll');
    for (final path in [kyberModule, vivoxSdk]) {
      if (!File(path).existsSync()) {
        missing.add(basename(path));
      }
    }

    if (missing.isNotEmpty) {
      throw DedicatedServerRuntimeException(
        'module-path is missing required runtime file(s): '
        '${missing.join(', ')}',
      );
    }

    return _DedicatedServerRuntimeFiles(
      kyberModule: kyberModule,
      vivoxSdk: vivoxSdk,
    );
  }

  void _installRuntimeFiles({
    required String gamePath,
    required _DedicatedServerRuntimeFiles runtimeFiles,
  }) {
    final gameDirectory = File(gamePath).parent;
    if (!gameDirectory.existsSync()) {
      throw DedicatedServerRuntimeException(
        'game-path parent directory does not exist: ${gameDirectory.path}',
      );
    }

    final targetVivox = File(join(gameDirectory.path, 'vivoxsdk.dll'));
    if (targetVivox.existsSync()) {
      _logger.info('vivoxsdk.dll already present at ${targetVivox.path}');
      return;
    }

    try {
      File(runtimeFiles.vivoxSdk).copySync(targetVivox.path);
    } on FileSystemException catch (e) {
      final osErrorCode = e.osError?.errorCode;
      final osErrorMessage = e.osError?.message ?? e.message;
      if (osErrorCode == 5) {
        throw DedicatedServerRuntimeException(
          'Cannot install BFII runtime dependency vivoxsdk.dll to '
          '${targetVivox.path}: access denied. BFII is installed in a '
          'protected directory. Run Kyber Launcher as Administrator once, '
          'approve the dedicated host runtime install prompt, or move BFII '
          'to a writable game library, then retry.',
        );
      }

      throw DedicatedServerRuntimeException(
        'Cannot install BFII runtime dependency vivoxsdk.dll to '
        '${targetVivox.path}: $osErrorMessage',
      );
    }
    _logger.info('Installed vivoxsdk.dll to ${targetVivox.path}');
  }

  Future<void> _waitForDedicatedServerReady({
    required int interfacePort,
    required int expectedServerPort,
  }) async {
    final timeout = _resolveReadyTimeout();
    final deadline = DateTime.now().add(timeout);
    Object? lastError;

    while (DateTime.now().isBefore(deadline)) {
      final channel = ClientChannel(
        '127.0.0.1',
        port: interfacePort,
        options: const ChannelOptions(
          credentials: ChannelCredentials.insecure(),
        ),
      );
      final client = iface.CommonClient(channel);

      try {
        final state = await client.getInfo(
          common.Empty(),
          options: CallOptions(timeout: const Duration(seconds: 2)),
        );
        if (state.hasServer() &&
            state.server.hasLevelSetup() &&
            state.server.levelSetup.map.isNotEmpty &&
            state.server.hasPort()) {
          if (expectedServerPort > 0 &&
              state.server.hasPort() &&
              state.server.port != expectedServerPort) {
            throw DedicatedServerRuntimeException(
              'Dedicated server reported unexpected port '
              '${state.server.port}; expected $expectedServerPort.',
            );
          }

          _logger.success(
            'Dedicated server ready: '
            '${state.server.levelSetup.map} '
            '${state.server.levelSetup.mode} '
            'port=${state.server.port}',
          );
          return;
        }
      } on GrpcError catch (e) {
        if (e.code == StatusCode.failedPrecondition) {
          throw DedicatedServerRuntimeException(
            'Kyber module initialization failed: ${e.message}',
          );
        }
        if (e.code != StatusCode.unavailable &&
            e.code != StatusCode.deadlineExceeded) {
          throw DedicatedServerRuntimeException(
            'Kyber module readiness check failed: '
            '${e.message ?? 'gRPC status ${e.code}'}',
          );
        }
        lastError = e;
      } on TimeoutException catch (e) {
        lastError = e;
      } on DedicatedServerRuntimeException {
        rethrow;
      } catch (e) {
        lastError = e;
      } finally {
        await channel.shutdown();
      }

      await Future<void>.delayed(const Duration(seconds: 2));
    }

    throw DedicatedServerRuntimeException(
      'Dedicated server did not become ready on interface port '
      '$interfacePort within ${timeout.inSeconds} seconds. '
      'Last error: $lastError',
    );
  }

  Duration _resolveReadyTimeout() {
    final raw = Platform.environment['KYBER_DEDICATED_READY_TIMEOUT_SECONDS'];
    if (raw == null || raw.trim().isEmpty) {
      return const Duration(minutes: 4);
    }

    final seconds = int.tryParse(raw.trim());
    if (seconds == null || seconds <= 0) {
      throw DedicatedServerRuntimeException(
        'KYBER_DEDICATED_READY_TIMEOUT_SECONDS must be a positive integer, '
        'got "$raw".',
      );
    }

    return Duration(seconds: seconds);
  }
}

final class _DedicatedServerRuntimeFiles {
  const _DedicatedServerRuntimeFiles({
    required this.kyberModule,
    required this.vivoxSdk,
  });

  final String kyberModule;
  final String vivoxSdk;
}

final class _DedicatedServerCredentials {
  const _DedicatedServerCredentials({required this.user, required this.pass});

  final String user;
  final String pass;
}
