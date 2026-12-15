import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_node_latency.dart';

void main() {
  test('stale node measurements cannot update a closed list', () async {
    var cancelled = false;
    await SakuraNodeLatency.scan(
      [const SakuraFrpNode(id: 1, host: 'test.invalid', name: 'test')],
      cancelled: () => cancelled,
      report: (_, _) => fail('received a stale result'),
      probe: (_) async {
        cancelled = true;
        return 25;
      },
    );
  });
  const node = SakuraFrpNode(
    id: 4,
    name: 'test',
    host: 'game.example',
    flags: 36,
  );
  test('reserves the discovery port and excludes offline nodes', () {
    expect(
      () => SakuraHostPlan(node: node, gamePort: 25249, mods: false),
      throwsArgumentError,
    );
    expect(
      const SakuraFrpNode(
        id: 9,
        name: '',
        host: '',
        flags: 548,
      ).supportsHosting,
      isFalse,
    );
    expect(
      SakuraHostPlan(node: node, gamePort: 26000, mods: false).tunnels.length,
      2,
    );
  });
  test(
    'API creates only missing local tunnels; invite preserves nonadjacent ports',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final rows = <Map<String, dynamic>>[];
      final posts = <int>[];
      server.listen((req) async {
        if (req.uri.path == '/v4/user/info') {
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'id': 7,
              'name': 'test',
              'tunnels': 2,
              'group': {'level': 0},
            }),
          );
          await req.response.close();
          return;
        }
        expect(req.uri.path, '/v4/tunnels');
        req.response.headers.contentType = ContentType.json;
        if (req.method == 'POST') {
          final body =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          expect(body['local_ip'], '127.0.0.1');
          expect(body.containsKey('remote'), false);
          posts.add(body['local_port'] as int);
          rows.add({
            ...body,
            'id': rows.length + 1,
            'remote': [30123, 35999, 42006][rows.length].toString(),
            'online': false,
            'status': 0,
          });
          req.response.statusCode = 201;
          req.response.write(jsonEncode(rows.last));
        } else {
          req.response.write(jsonEncode(rows));
        }
        await req.response.close();
      });
      final api = SakuraFrpApiService(
        dio: Dio(BaseOptions(baseUrl: 'http://127.0.0.1:${server.port}/v4')),
      );
      final service = SakuraHostService(api);
      final plan = SakuraHostPlan(node: node, gamePort: 26789, mods: true);
      rows.add({'id': 9, 'name': 'occupied', 'node': 3, 'type': 'udp'});
      await expectLater(
        service.provision(plan, create: true),
        throwsA(isA<SakuraFrpApiException>()),
      );
      expect(posts, isEmpty);
      rows.clear();
      expect(await service.provision(plan, create: true), isNull);
      expect(await service.provision(plan, create: true), isNull);
      expect(posts, [26789, 26212]);
      rows.removeLast();
      expect(await service.provision(plan, create: true), isNull);
      for (final row in rows) {
        row['online'] = true;
      }
      final result = await service.provision(plan, create: false);
      expect(posts, [26789, 26212, 26212]);
      expect(result!.toEndpointLine(), 'kyber://game.example:35999->30123');
      final parsed = SakuraFrpDiscoveryService.parseInvite(
        result.toEndpointLine(),
      )!;
      expect(parsed.gamePort, 30123);
      expect(parsed.metadataPort, 35999);
      expect(parsed.modSyncBaseUrl, 'http://game.example:35999');
    },
  );
}
