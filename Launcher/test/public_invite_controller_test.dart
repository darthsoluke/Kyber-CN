import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/public_invite_controller.dart';

class _Api extends SakuraFrpApiService {
  final rows = Completer<List<SakuraFrpTunnel>>();
  int writes = 0;

  @override
  Future<SakuraAccount> account() async => const SakuraAccount('test', 2, 0);

  @override
  Future<List<SakuraFrpTunnel>> listTunnels() => rows.future;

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
    expect(ctl.phase, InvitePhase.preparing);
    ctl.disconnect();
    api.rows.complete([]);
    await work;
    expect(api.writes, 0);
    expect(ctl.phase, InvitePhase.idle);
    ctl.dispose();
  });

  test('failed invitation can retry without changing room status', () async {
    final host = ExternalDedicatedHostService();
    final ctl = host.sharing;
    final api = _Api()..rows.complete([]);
    await ctl.connect(plan, 'test', api);
    expect(ctl.phase, InvitePhase.failed);
    expect(ctl.endpoint, isNull);
    final next = _Api()
      ..rows.complete([
        for (final spec in plan.tunnels)
          SakuraFrpTunnel(
            id: spec.port,
            name: plan.name(spec),
            type: spec.type,
            node: 3,
            online: true,
            status: 0,
            remote: spec.port + 5,
            localPort: spec.port,
            localIp: '127.0.0.1',
          ),
      ]);
    await ctl.connect(plan, 'test', next);
    expect(ctl.phase, InvitePhase.online);
    expect(ctl.endpoint!.gamePort, 26105);
    expect(host.state.status, ExternalDedicatedHostStatus.idle);
    ctl.disconnect();
    expect(ctl.endpoint, isNull);
    host.dispose();
  });
}
