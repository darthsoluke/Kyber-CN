import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/public_invite_controller.dart';

class _Client extends Fake implements Process {
  final exit = Completer<int>();
  bool killed = false;

  @override
  Future<int> get exitCode => exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => killed = true;
}

class _Api extends SakuraFrpApiService {
  final rows = Completer<List<SakuraFrpTunnel>>();
  List<SakuraFrpTunnel>? current;
  int? status;
  int writes = 0;

  @override
  Future<SakuraAccount> account() async => const SakuraAccount('test', 2, 0);

  @override
  Future<List<SakuraFrpTunnel>> listTunnels() async {
    if (status != null) {
      final request = RequestOptions(path: '/tunnels');
      throw DioException.badResponse(
        statusCode: status!,
        requestOptions: request,
        response: Response<void>(requestOptions: request, statusCode: status),
      );
    }
    return current ?? await rows.future;
  }

  @override
  Future<int> createTunnel({
    required String name,
    required int node,
    required String type,
    required int port,
  }) async {
    writes++;
    throw StateError('Quota');
  }
}

void main() {
  const node = SakuraFrpNode(
    id: 3,
    name: 'Local',
    host: 'node.example',
    flags: 36,
  );
  final plan = SakuraHostPlan(node: node, gamePort: 26100, mods: false);

  List<SakuraFrpTunnel> tunnels(int online, {int offset = 0}) => [
    for (final (i, spec) in plan.tunnels.indexed)
      SakuraFrpTunnel(
        id: spec.port + offset,
        name: plan.name(spec),
        type: spec.type,
        node: node.id,
        online: i < online,
        status: 0,
        remote: spec.port + 5,
        localPort: spec.port,
        localIp: '127.0.0.1',
      ),
  ];

  test('stopping cannot transition back to running or start again', () {
    const ending = ExternalDedicatedHostStatus.stopping;
    expect(ending.accepts(ExternalDedicatedHostStatus.running), isFalse);
    expect(ending.accepts(ExternalDedicatedHostStatus.starting), isFalse);
    expect(ending.accepts(ExternalDedicatedHostStatus.idle), isTrue);
    expect(
      ExternalDedicatedHostStatus.failed.accepts(
        ExternalDedicatedHostStatus.starting,
      ),
      isTrue,
    );
  });

  test('cancelling an account lookup prevents tunnel creation', () async {
    final api = _Api();
    final ctl = PublicInviteController();
    final work = ctl.connect(plan, 'test', api);
    await Future<void>.delayed(Duration.zero);
    expect(ctl.phase, InvitePhase.preparing);
    ctl.disconnect();
    api.rows.complete([]);
    await work;
    expect(api.writes, 0);
    expect(ctl.phase, InvitePhase.idle);
    ctl.dispose();
  });

  test('never adopts or mixes tunnels from another client', () async {
    final ctl = PublicInviteController(startClient: (_, _) => fail('started'));
    addTearDown(ctl.dispose);
    for (final count in [1, 2]) {
      final api = _Api()..current = tunnels(count);
      await ctl.connect(plan, 'test', api);
      expect(ctl.errorKey, 'invite.tunnelInUse');
      expect(ctl.endpoint, isNull);
      expect(api.writes, 0);
    }
  });

  test('two slots allow reuse but not a node or protocol change', () {
    final used = tunnels(0);
    final mods = SakuraHostPlan(node: node, gamePort: 26100, mods: true);
    final other = SakuraHostPlan(
      node: const SakuraFrpNode(
        id: 4,
        name: 'Other',
        host: 'other.example',
        flags: 36,
      ),
      gamePort: 26100,
      mods: false,
    );
    expect(plan.fits(2, used), isTrue);
    expect(mods.requiredSlots(used), 1);
    expect(mods.fits(2, used), isFalse);
    expect(other.requiredSlots(used), 2);
    expect(other.fits(2, used), isFalse);
  });

  testWidgets('online survives 429 then expires on 401', (tester) async {
    final api = _Api()..current = [];
    final client = _Client();
    List<int>? startedIds;
    final ctl = PublicInviteController(
      startClient: (_, ids) async {
        startedIds = ids;
        api.current = tunnels(2);
        return client;
      },
    );
    addTearDown(ctl.dispose);
    await ctl.connect(plan, 'test', api);
    expect(ctl.phase, InvitePhase.failed);
    expect(ctl.endpoint, isNull);
    api.current = tunnels(0);
    final work = ctl.connect(plan, 'test', api);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await work;
    expect(startedIds, plan.tunnels.map((s) => s.port).toList());
    expect(ctl.phase, InvitePhase.online, reason: ctl.errorKey);
    expect(ctl.endpoint!.gamePort, 26105);
    api.status = 429;
    await tester.pump(const Duration(seconds: 30));
    expect(ctl.phase, InvitePhase.online);
    expect(ctl.errorKey, 'failure.rateLimit');
    expect(client.killed, isFalse);
    api.status = null;
    await tester.pump(const Duration(seconds: 30));
    expect(ctl.errorKey, isNull);
    expect(ctl.endpoint!.gamePort, 26105);
    api.status = 401;
    await tester.pump(const Duration(seconds: 30));
    expect(ctl.errorKey, 'invite.loginFailed');
    expect(ctl.endpoint, isNull);
    expect(client.killed, isTrue);
    client.exit.complete(0);
    await tester.pump();
  });

  testWidgets('reconnect waits for exit and stale online flags', (
    tester,
  ) async {
    final api = _Api()..current = tunnels(0);
    final clients = <_Client>[];
    final ctl = PublicInviteController(
      startClient: (_, ids) async {
        api.current = tunnels(2);
        clients.add(_Client());
        return clients.last;
      },
    );
    addTearDown(ctl.dispose);
    unawaited(ctl.connect(plan, 'test', api));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    ctl.disconnect();
    unawaited(ctl.connect(plan, 'test', api));
    await tester.pump();
    expect(clients.single.killed, isTrue);
    clients.single.exit.complete(0);
    await tester.pump();
    expect(ctl.phase, InvitePhase.preparing);
    api.current = tunnels(0);
    await tester.pump(const Duration(seconds: 2));
    expect(clients, hasLength(2));
    await tester.pump(const Duration(seconds: 2));
    expect(ctl.phase, InvitePhase.online);
    api.current = tunnels(2, offset: 10);
    await tester.pump(const Duration(seconds: 30));
    expect(ctl.endpoint, isNull);
    expect(clients.last.killed, isTrue);
    clients.last.exit.complete(0);
    await tester.pump();
  });
}
