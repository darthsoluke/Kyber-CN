import 'package:kyber_launcher/core/services/user_failure.dart';
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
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
  String? errorKey;
  Process? _client;
  Timer? _poll;
  bool _checking = false;

  void _online(
    SakuraFrpEndpoint address,
    SakuraHostPlan plan,
    SakuraHostService service,
    int generation,
  ) {
    var missedChecks = 0;
    _poll = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (_checking) return;
      _checking = true;
      try {
        final current = await service.provision(plan, create: false);
        if (generation != _generation) return;
        missedChecks = 0;
        if (current == null) {
          _fail('invite.timeout');
        } else if (endpoint?.toEndpointLine() != current.toEndpointLine()) {
          _transition(InvitePhase.online, address: current);
        }
      } on Object catch (error) {
        if (generation != _generation) return;
        final key = FailureArea.sakuraNode.key(error);
        if (key != 'failure.sakuraNetwork' || ++missedChecks >= 3) _fail(key);
      } finally {
        _checking = false;
      }
    });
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
  ) async {
    if (active) return;
    final generation = ++_generation;
    _transition(InvitePhase.preparing);
    var area = FailureArea.sakuraTunnel;
    try {
      final service = SakuraHostService(api);
      final ready = await service.provision(
        plan,
        create: true,
        cancelled: () => generation != _generation,
      );
      if (generation != _generation) return;
      if (ready != null) {
        _online(ready, plan, service, generation);
        return;
      }
      final rows = await api.listTunnels();
      if (generation != _generation) return;
      final ids = <int>[];
      for (final spec in plan.tunnels) {
        final tunnel = plan.match(spec, rows);
        if (tunnel == null || tunnel.id <= 0 || tunnel.status != 0) {
          throw StateError('Tunnel is unavailable');
        }
        if (!tunnel.online) ids.add(tunnel.id);
      }
      area = FailureArea.sakuraClient;
      _transition(InvitePhase.connecting);
      if (ids.isNotEmpty) {
        final process = await startClient(token, ids);
        if (generation != _generation) {
          process.kill();
          return;
        }
        _client = process;
        unawaited(
          process.exitCode.then((_) {
            if (generation == _generation) _fail('invite.client');
          }),
        );
      }
      for (var i = 0; i < 15; i++) {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (generation != _generation) return;
        final result = await service.provision(plan, create: false);
        if (generation != _generation) return;
        if (result != null) {
          _online(result, plan, service, generation);
          return;
        }
      }
      _fail('invite.timeout');
    } on Object catch (error) {
      if (generation == _generation) _fail(area.key(error));
    }
  }

  void _release() {
    _generation++;
    _poll?.cancel();
    _client?.kill();
    _client = null;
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
