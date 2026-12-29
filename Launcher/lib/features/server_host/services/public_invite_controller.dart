import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

enum InvitePhase { idle, preparing, connecting, online, failed }

class PublicInviteController extends ChangeNotifier {
  PublicInviteController({
    this.startClient = _startClient,
    Future<bool> Function(SakuraFrpEndpoint endpoint) verifyEndpoint =
        _defaultVerifyEndpoint,
  }) : _verifyEndpoint = verifyEndpoint;

  static final _logger = Logger('public_invite');
  static const _proxyEnvKeys = {
    'http_proxy',
    'https_proxy',
    'all_proxy',
    'no_proxy',
  };

  final Future<Process> Function(String, List<int>) startClient;
  final Future<bool> Function(SakuraFrpEndpoint endpoint) _verifyEndpoint;
  InvitePhase _phase = InvitePhase.idle;
  InvitePhase get phase => _phase;
  SakuraFrpEndpoint? endpoint;
  Uri? verifiedMirror;
  String? errorKey;
  Process? _client;
  Timer? _poll;
  Completer<void>? _waitCancel;
  final List<StreamSubscription<String>> _clientLogSubs = [];
  final Set<int> _startedTunnelIds = {};
  List<int> _lastIds = const [];
  Future<void> _settled = Future<void>.value();
  Future<void> get settled => _settled;

  static List<String> clientArguments({required int watchPid}) => [
    '-n',
    '--disable_log_color',
    '--proxy',
    'none',
    '--watch',
    '$watchPid',
  ];

  static Map<String, String> buildClientEnvironment(
    Map<String, String> base, {
    required String token,
    required List<int> ids,
  }) {
    final env = <String, String>{};
    for (final entry in base.entries) {
      final key = entry.key.toLowerCase();
      if (_proxyEnvKeys.contains(key) ||
          key.startsWith('natfrp_') ||
          key.startsWith('kyber_') ||
          key.startsWith('maxima_'))
        continue;
      env[entry.key] = entry.value;
    }
    env['NATFRP_TOKEN'] = token;
    env['NATFRP_TARGET'] = ids.join(',');
    return env;
  }

  static String sanitizeClientLog(String line, String token) {
    final trimmed = line.trim();
    if (token.isEmpty) return trimmed;
    return trimmed.replaceAll(token, '<redacted>');
  }

  static Future<bool> _defaultVerifyEndpoint(SakuraFrpEndpoint endpoint) async {
    try {
      await LanServerDiscoveryService().discoverSakuraEndpoint(endpoint);
      return true;
    } on Object catch (error) {
      _logger.fine(
        'SAKURA_STAGE[invite.verify.pending] '
        'endpoint=${endpoint.toEndpointLine()} error=$error',
      );
      return false;
    }
  }

  void _attachClientOutput(
    Process process,
    String token,
    List<String> expectedNames,
    int generation,
  ) {
    _clearClientOutputState();
    final identities = <int, RegExp>{
      for (final (index, name) in expectedNames.indexed)
        _lastIds[index]: RegExp(
          '\\b${RegExp.escape(name.toLowerCase())}\\b|\\[${_lastIds[index]}(?:\\]|[.:])',
        ),
    };

    void handleLine(String raw) {
      if (generation != _generation) return;
      final clean = sanitizeClientLog(raw, token);
      if (clean.isEmpty) return;
      final lower = clean.toLowerCase();
      if (lower.contains('proxy conflict') ||
          lower.contains('port already used') ||
          lower.contains('multi-instance racing') ||
          clean.contains('隧道已在线') ||
          clean.contains('隧道启动冲突')) {
        _fail('invite.tunnelInUse');
        return;
      }
      if (lower.contains('[401]') ||
          lower.contains('invalid sakurafrp token') ||
          clean.contains('访问密钥无效')) {
        _fail('invite.loginFailed');
        return;
      }
      if (lower.contains('start proxy success') ||
          lower.contains('proxy is available now') ||
          clean.contains('隧道启动成功')) {
        for (final entry in identities.entries) {
          if (entry.value.hasMatch(lower)) _startedTunnelIds.add(entry.key);
        }
      }
    }

    for (final stream in [process.stdout, process.stderr]) {
      _clientLogSubs.add(
        stream
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())
            .listen(
              handleLine,
              onError: (Object error) {
                if (generation == _generation) _fail('invite.client');
              },
            ),
      );
    }
  }

  bool _clientConfirmedTunnels(int expectedCount) {
    return _startedTunnelIds.length == expectedCount;
  }

  void _clearClientOutputState() {
    for (final sub in _clientLogSubs) {
      unawaited(sub.cancel());
    }
    _clientLogSubs.clear();
    _startedTunnelIds.clear();
  }

  void _online(
    SakuraFrpEndpoint address,
    SakuraHostPlan plan,
    SakuraFrpApiService api,
    int generation,
  ) {
    const interval = Duration(seconds: 30);
    Future<void> check() async {
      var delay = interval;
      try {
        final rows = await api.listTunnels();
        if (generation != _generation) return;
        final current = plan.onlineEndpoint(rows, _lastIds);
        if (current == null) {
          _fail('invite.timeout');
        } else if (errorKey != null ||
            endpoint?.toEndpointLine() != current.toEndpointLine()) {
          _transition(InvitePhase.online, address: current);
        }
      } on Object catch (error) {
        if (generation != _generation) return;
        final key = FailureArea.sakuraNode.key(error);
        final retry = SakuraFrpApiService.retryAfter(error);
        if (retry == null && key != 'failure.sakuraNetwork') {
          _fail(key);
          return;
        }
        if (retry != null && retry > delay) delay = retry;
        _transition(InvitePhase.online, address: endpoint, error: key);
      }
      if (generation == _generation) _poll = Timer(delay, check);
    }

    _poll = Timer(interval, check);
    _transition(InvitePhase.online, address: address);
  }

  int _generation = 0;
  bool get busy =>
      phase == InvitePhase.preparing || phase == InvitePhase.connecting;
  bool get active => busy || phase == InvitePhase.online;

  void _transition(
    InvitePhase next, {
    SakuraFrpEndpoint? address,
    String? error,
  }) {
    _phase = next;
    endpoint = address;
    errorKey = error;
    notifyListeners();
  }

  Future<void> connect(
    SakuraHostPlan plan,
    String token,
    SakuraFrpApiService api,
  ) {
    if (active) return _settled;
    final generation = ++_generation;
    // Serialize creation and process startup with the preceding cancellation.
    _settled = _settled.then((_) => _connect(plan, token, api, generation));
    _transition(InvitePhase.preparing);
    return _settled;
  }

  Future<void> _connect(
    SakuraHostPlan plan,
    String token,
    SakuraFrpApiService api,
    int generation,
  ) async {
    if (generation != _generation) return;
    var area = FailureArea.sakuraTunnel;
    try {
      final ids = await SakuraHostService(api).prepare(
        plan,
        stopping: _lastIds,
        cancelled: () => generation != _generation,
      );
      if (generation != _generation || ids == null) return;
      area = FailureArea.sakuraClient;
      _transition(InvitePhase.connecting);
      if (generation != _generation) return;
      final process = await startClient(token, ids);
      _lastIds = ids;
      if (generation != _generation) {
        process.kill();
        await process.exitCode;
        return;
      }
      _client = process;
      final expectedNames = plan.tunnels.map(plan.name).toList(growable: false);
      _attachClientOutput(process, token, expectedNames, generation);
      unawaited(
        process.exitCode.then((code) {
          if (generation != _generation) return;
          _logger.warning('SAKURA_FRPC exited unexpectedly with code $code');
          _client = null;
          _fail('invite.client');
        }),
      );
      area = FailureArea.sakuraNode;
      for (var i = 0; i < 15; i++) {
        await _waitStep(const Duration(seconds: 2), generation);
        if (generation != _generation) return;
        if (!_clientConfirmedTunnels(ids.length)) {
          continue;
        }
        SakuraFrpEndpoint? result;
        try {
          result = plan.onlineEndpoint(await api.listTunnels(), ids);
        } on DioException catch (error) {
          if (generation != _generation) return;
          final delay = SakuraFrpApiService.retryAfter(error);
          if (delay != null && delay <= const Duration(seconds: 30)) {
            await _waitStep(delay, generation);
            continue;
          }
          if (FailureArea.sakuraNode.key(error) == 'failure.sakuraNetwork')
            continue;
          rethrow;
        }
        if (generation != _generation) return;
        if (result != null) {
          final reachable = await _verifyEndpoint(result);
          if (generation != _generation) return;
          if (!reachable) continue;
          _online(result, plan, api, generation);
          return;
        }
      }
      _logger.warning(
        'SAKURA_STAGE[invite.timeout] '
        'confirmed=${_startedTunnelIds.length}/${ids.length}',
      );
      _fail('invite.timeout');
    } on SakuraTunnelInUse {
      if (generation == _generation) _fail('invite.tunnelInUse');
    } on Object catch (error) {
      if (generation != _generation) return;
      _fail(
        SakuraFrpApiService.sessionExpired(error)
            ? 'invite.loginFailed'
            : area.key(error),
      );
    }
  }

  Future<void> _waitStep(Duration duration, int generation) async {
    if (generation != _generation) return;
    final cancel = Completer<void>();
    _waitCancel = cancel;
    final timer = Timer(duration, () {
      if (!cancel.isCompleted) cancel.complete();
    });
    try {
      await cancel.future;
    } finally {
      timer.cancel();
      if (identical(_waitCancel, cancel)) {
        _waitCancel = null;
      }
    }
  }

  void _release() {
    verifiedMirror = null;
    _generation++;
    _poll?.cancel();
    final waitCancel = _waitCancel;
    _waitCancel = null;
    if (waitCancel != null && !waitCancel.isCompleted) {
      waitCancel.complete();
    }
    _clearClientOutputState();
    final process = _client;
    _client = null;
    if (process != null) {
      process.kill();
      _settled = _settled.then((_) async {
        await process.exitCode;
      });
    }
  }

  void _fail(String key) {
    _release();
    _transition(InvitePhase.failed, error: key);
  }

  void disconnect() {
    _release();
    _transition(InvitePhase.idle);
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  static Future<Process> _startClient(String token, List<int> ids) async {
    const digest =
        '64234a5178af28df1a91d416d5cd26012447eb74d0856d06febfb1c8606b0b5f';
    const url =
        'https://nya.globalslb.net/natfrp/client/frpc/0.51.0-sakura-15.1/frpc_windows_amd64.exe';
    final root = await getApplicationSupportDirectory();
    final exe = File(p.join(root.path, 'sakura-15.1', 'frpc.exe'));
    Future<bool> valid(File file) async =>
        (await sha256.bind(file.openRead()).first).toString() == digest;
    if (!await exe.exists()) {
      await exe.parent.create(recursive: true);
      final dir = await exe.parent.createTemp('install-');
      final tmp = File(p.join(dir.path, 'download'));
      try {
        await Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 12),
            receiveTimeout: const Duration(seconds: 40),
          ),
        ).download(url, tmp.path);
        if (!await valid(tmp)) throw StateError('SakuraFRP checksum mismatch');
        await tmp.rename(exe.path);
      } finally {
        if (await tmp.exists()) await tmp.delete();
        await dir.delete();
      }
    }
    if (!await valid(exe)) throw StateError('SakuraFRP checksum mismatch');
    // The token must never be put on the process command line or written to a config file.
    // Bypass system/environment proxies so frpc connects directly to SakuraFRP API and nodes,
    // and bind its lifetime to the launcher PID so orphaned clients never lock tunnels.
    return Process.start(
      exe.path,
      clientArguments(watchPid: pid),
      workingDirectory: exe.parent.path,
      environment: buildClientEnvironment(
        Platform.environment,
        token: token,
        ids: ids,
      ),
      includeParentEnvironment: false,
    );
  }
}
