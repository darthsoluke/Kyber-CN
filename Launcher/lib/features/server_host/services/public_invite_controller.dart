import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

enum InvitePhase { idle, preparing, connecting, online, failed }

class PublicInviteController extends ChangeNotifier {
  PublicInviteController({this.startClient = _startClient});
  final Future<Process> Function(String, List<int>) startClient;
  InvitePhase _phase = InvitePhase.idle;
  InvitePhase get phase => _phase;
  SakuraFrpEndpoint? endpoint;
  Uri? verifiedMirror;
  String? errorKey;
  Process? _client;
  Timer? _poll;
  List<int> _lastIds = const [];
  Future<void> _settled = Future<void>.value();
  Future<void> get settled => _settled;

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
      unawaited(
        process.exitCode.then((_) {
          if (generation != _generation) return;
          _client = null;
          _fail('invite.client');
        }),
      );
      area = FailureArea.sakuraNode;
      for (var i = 0; i < 15; i++) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (generation != _generation) return;
        final result = plan.onlineEndpoint(await api.listTunnels(), ids);
        if (generation != _generation) return;
        if (result != null) {
          _online(result, plan, api, generation);
          return;
        }
      }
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

  void _release() {
    verifiedMirror = null;
    _generation++;
    _poll?.cancel();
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
    final process = await Process.start(
      exe.path,
      ['-n'],
      workingDirectory: exe.parent.path,
      environment: {'NATFRP_TOKEN': token, 'NATFRP_TARGET': ids.join(',')},
    );
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    return process;
  }
}
