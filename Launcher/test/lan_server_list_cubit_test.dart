import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/helpers/lan_server_helper.dart';
import 'package:kyber_launcher/features/server_browser/models/server_list_state.dart';
import 'package:kyber_launcher/features/server_browser/providers/lan_server_list_cubit.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';

void main() {
  for (final (address, source, baseUrl) in [
    ('node.example:39509->48249', 'invite', null),
    ('node.example:39509->48249->41000', 'invite', 'http://node.example:41000'),
    (
      'kyber://node.example:39509->48249',
      'invite_http',
      'http://node.example:39509',
    ),
  ]) {
    test('scan and direct connect agree on $address', () async {
      final discovery = _ControlledDiscoveryService();
      final sakura = _NoSakuraEndpoints();
      final cubit = LanServerListCubit(
        discoveryService: discovery,
        sakuraFrpDiscoveryService: sakura,
      );
      addTearDown(cubit.close);
      final initial = cubit.loadServers();
      discovery.requests.single.complete([]);
      await initial;

      cubit.setQuery(address);
      final scan = cubit.loadServers();
      expect(cubit.loadServers(), same(scan));
      final room = _server('real-id', 'Different advertised address');
      discovery.probes.single.complete(room);
      await scan;
      expect((cubit.state as ServerListLoaded).servers.single, same(room));

      final direct = LanServerHelper.directConnectWithServices(
        address: address,
        port: null,
        discoveryService: discovery,
        sakuraFrpDiscoveryService: sakura,
      );
      discovery.probes.last.complete(room);
      expect(await direct, same(room));
      final endpoint = ('node.example', 39509, 48249, source, baseUrl);
      expect(discovery.endpoints, [endpoint, endpoint]);
    });
  }

  test('missing invite ports cannot shift subsequent fields', () {
    expect(SakuraFrpDiscoveryService.parseInvite('node:1->->2'), isNull);
    expect(SakuraFrpDiscoveryService.parseInvite('kyber://node:1->2->'), isNull);
  });

  testWidgets('late probes cannot overwrite a new invite', (tester) async {
    final discovery = _ControlledDiscoveryService();
    final cubit = LanServerListCubit(
      discoveryService: discovery,
      sakuraFrpDiscoveryService: _NoSakuraEndpoints(),
    );
    final initial = cubit.loadServers();
    cubit.setQuery('node.example:39509->48249');
    final old = cubit.loadServers();
    cubit.setQuery('kyber://node.example:39509->48249');
    await tester.pump(const Duration(milliseconds: 500));
    expect(discovery.probes, hasLength(2));
    final current = cubit.loadServers();
    final room = _server('shared-id', 'New');
    discovery.probes.last.complete(room);
    await current;

    final lobby = _server('shared-id', 'LAN');
    discovery.requests.single.complete([lobby]);
    await initial;
    discovery.probes.first.complete(_server('shared-id', 'Old'));
    await old;
    expect((cubit.state as ServerListLoaded).servers.single, same(room));
    expect(LanServerHelper.lookup(room.id), same(room));

    cubit.setQuery('');
    expect(cubit.filter.query, isNull);
    expect((cubit.state as ServerListLoaded).servers.single, same(lobby));
    await cubit.close();
  });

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
  final List<Completer<Server>> probes = [];
  final List<(String, int, int, String, String?)> endpoints = [];

  @override
  Future<Server> discoverExternalEndpoint({
    required String host,
    required int metadataPort,
    required int gamePort,
    required String source,
    String? publicModSyncBaseUrl,
    Duration timeout = const Duration(seconds: 2),
  }) {
    endpoints.add((host, metadataPort, gamePort, source, publicModSyncBaseUrl));
    final probe = Completer<Server>();
    probes.add(probe);
    return probe.future;
  }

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
