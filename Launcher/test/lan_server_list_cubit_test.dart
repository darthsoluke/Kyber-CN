import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/models/server_list_state.dart';
import 'package:kyber_launcher/features/server_browser/providers/lan_server_list_cubit.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';

void main() {
  test(
    'LAN refresh is single-flight and retains the loaded snapshot',
    () async {
      final discovery = _ControlledDiscoveryService();
      final cubit = LanServerListCubit(
        discoveryService: discovery,
        sakuraFrpDiscoveryService: _NoSakuraEndpoints(),
      );
      addTearDown(cubit.close);

      final initialLoad = cubit.loadServers();
      expect(identical(initialLoad, cubit.loadServers()), isTrue);
      expect(discovery.requests, hasLength(1));

      discovery.requests.single.complete([_server('stable', 'Initial')]);
      await initialLoad;

      final initialSnapshot = cubit.state as ServerListLoaded;
      final refresh = cubit.loadServers();

      expect(identical(refresh, cubit.loadServers()), isTrue);
      expect(discovery.requests, hasLength(2));
      expect(identical(cubit.state, initialSnapshot), isTrue);

      discovery.requests.last.complete([_server('stable', 'Refreshed')]);
      await refresh;

      final refreshed = cubit.state as ServerListLoaded;
      expect((refreshed.servers.single as Server).name, 'Refreshed');
    },
  );

  test('failed background refresh keeps the loaded snapshot', () async {
    final discovery = _ControlledDiscoveryService();
    final cubit = LanServerListCubit(
      discoveryService: discovery,
      sakuraFrpDiscoveryService: _NoSakuraEndpoints(),
    );
    addTearDown(cubit.close);

    final initialLoad = cubit.loadServers();
    discovery.requests.single.complete([_server('stable', 'Initial')]);
    await initialLoad;

    final initialSnapshot = cubit.state;
    final refresh = cubit.loadServers();
    discovery.requests.last.completeError(StateError('network unavailable'));
    await refresh;

    expect(identical(cubit.state, initialSnapshot), isTrue);
  });
}

Server _server(String id, String name) => Server(
  id: id,
  name: name,
  creator: 'test',
  ip: '127.0.0.1',
  port: 26211,
);

class _ControlledDiscoveryService extends LanServerDiscoveryService {
  final List<Completer<List<Server>>> requests = [];

  @override
  Future<List<Server>> discover({
    Duration timeout = const Duration(seconds: 2),
  }) {
    final request = Completer<List<Server>>();
    requests.add(request);
    return request.future;
  }
}

class _NoSakuraEndpoints extends SakuraFrpDiscoveryService {
  @override
  Future<List<SakuraFrpEndpoint>> resolveEndpoints() async =>
      const <SakuraFrpEndpoint>[];
}
