import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/helpers/lan_server_helper.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';

void main() {
  test('direct connect continues to a later Sakura endpoint', () async {
    final discovery = _RecordingDiscoveryService(
      publicServer: _server('public'),
      successfulSakuraAttempt: 2,
      sakuraServer: _server('sakura'),
    );
    final sakura = _StoredSakuraEndpoints([
      _endpoint('first.example', 30001, 31001),
      _endpoint('second.example', 30002, 31002),
    ]);

    final server = await LanServerHelper.directConnectWithServices(
      address: 'target.example',
      port: 26211,
      discoveryService: discovery,
      sakuraFrpDiscoveryService: sakura,
    );

    expect(server.id, 'sakura');
    expect(discovery.attempts, [
      'sakura:first.example:30001:31001',
      'sakura:second.example:30002:31002',
    ]);
  });

  test(
    'direct connect tries every Sakura endpoint before the public target',
    () async {
      final discovery = _RecordingDiscoveryService(
        publicServer: _server('public'),
      );
      final sakura = _StoredSakuraEndpoints([
        _endpoint('first.example', 30001, 31001),
        _endpoint('second.example', 30002, 31002),
      ]);

      final server = await LanServerHelper.directConnectWithServices(
        address: 'target.example',
        port: 26211,
        discoveryService: discovery,
        sakuraFrpDiscoveryService: sakura,
      );

      expect(server.id, 'public');
      expect(discovery.attempts, [
        'sakura:first.example:30001:31001',
        'sakura:second.example:30002:31002',
        'public:target.example:26211',
      ]);
    },
  );
}

SakuraFrpEndpoint _endpoint(String host, int metadataPort, int gamePort) {
  return SakuraFrpEndpoint(
    host: host,
    metadataPort: metadataPort,
    gamePort: gamePort,
    label: host,
    source: 'test',
  );
}

Server _server(String id) => Server(
  id: id,
  name: id,
  ip: '127.0.0.1',
  port: 26211,
);

class _StoredSakuraEndpoints extends SakuraFrpDiscoveryService {
  _StoredSakuraEndpoints(this.endpoints);

  final List<SakuraFrpEndpoint> endpoints;

  @override
  List<SakuraFrpEndpoint> resolveStoredEndpointsFor({
    required String host,
    int? port,
  }) => endpoints;
}

class _RecordingDiscoveryService extends LanServerDiscoveryService {
  _RecordingDiscoveryService({
    required this.publicServer,
    this.successfulSakuraAttempt,
    this.sakuraServer,
  });

  final Server publicServer;
  final int? successfulSakuraAttempt;
  final Server? sakuraServer;
  final List<String> attempts = [];
  int _sakuraAttempts = 0;

  @override
  Future<Server> discoverExternalEndpoint({
    required String host,
    required int metadataPort,
    required int gamePort,
    required String source,
    String? publicModSyncBaseUrl,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    attempts.add('sakura:$host:$metadataPort:$gamePort');
    _sakuraAttempts++;
    if (_sakuraAttempts == successfulSakuraAttempt) {
      return sakuraServer!;
    }
    throw StateError('unreachable');
  }

  @override
  Future<Server> discoverPublicAddress({
    required String host,
    required int? gamePort,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    attempts.add('public:$host:$gamePort');
    return publicServer;
  }
}
