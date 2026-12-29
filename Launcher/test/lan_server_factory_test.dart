import 'dart:convert';
import 'dart:io';

import 'package:kyber_launcher/features/kyber/models/mode.dart';
import 'package:kyber_launcher/features/kyber/services/map_helper.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/helpers/lan_server_helper.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_factory.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'a delayed response for another game port cannot win self join',
    () async {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(socket.close);
      var probes = 0;
      final sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final packet = socket.receive();
        if (packet == null) return;
        final probe = utf8.decode(packet.data);
        if (!probe.startsWith('${LanServerProtocol.discoveryProbe}:')) return;
        probes++;
        final data = {
          ..._metadata(),
          'protocol': LanServerProtocol.discoveryProtocol,
          'port': probes == 1 ? 26101 : 26100,
          'probeNonce': probe.split(':').last,
        };
        socket.send(utf8.encode(jsonEncode(data)), packet.address, packet.port);
      });
      addTearDown(sub.cancel);
      final room = await LanServerDiscoveryService().discoverEndpoint(
        host: '127.0.0.1',
        metadataPort: socket.port,
        expectedGamePort: 26100,
      );
      expect(probes, greaterThan(1));
      expect(room.port, 26100);
    },
  );

  test('unknown custom maps can still be shown in the lobby', () {
    const path = 'UserMaps/Training';
    expect(MapHelper.getMapName(Mode.customMode(), path), path);
  });

  group('LanServerFactory', () {
    test('unknown authentication modes are not joinable', () {
      final server = LanServerFactory().fromDirectMetadata(
        _metadata(authMode: 'future-mode'),
        '192.168.5.25',
      );

      expect(LanServerHelper.isJoinable(server), isFalse);
      expect(
        LanServerMetadata.fromServer(server).authMode,
        LanServerAuthMode.unavailable,
      );
    });

    test('derives fixed Mod endpoint from the response source', () {
      final server = LanServerFactory().fromDirectMetadata(
        _metadata(
          modSync: {
            'enabled': true,
            'port': '26212',
            'baseUrl': '',
            'manifestUrl': '',
            'manifestSha256': List.filled(64, 'a').join(),
          },
        ),
        '192.168.5.25',
      );

      expect(
        server.meta[LanServerMetadata.modSyncBaseUrlKey],
        'http://192.168.5.25:26212',
      );
      expect(
        server.meta[LanServerMetadata.modSyncManifestUrlKey],
        'http://192.168.5.25:26212/manifest.json',
      );
    });

    test('ignores spoofed advertised addresses in discovery responses', () {
      final server = LanServerFactory().fromDiscovery(
        {
          ..._metadata(
            modSync: {
              'enabled': true,
              'port': 26212,
              'baseUrl': 'http://10.0.0.9:26212',
              'manifestUrl': 'http://10.0.0.9:26212/manifest.json',
              'manifestSha256': List.filled(64, 'a').join(),
            },
          ),
          'address': '10.0.0.9',
        },
        '192.168.5.25',
      );

      expect(server.ip, '192.168.5.25');
      expect(
        server.meta[LanServerMetadata.modSyncBaseUrlKey],
        'http://192.168.5.25:26212',
      );
      expect(
        server.meta[LanServerMetadata.modSyncManifestUrlKey],
        'http://192.168.5.25:26212/manifest.json',
      );
    });
  });
}

Map<String, dynamic> _metadata({
  String authMode = 'offline',
  Map<String, dynamic>? modSync,
}) {
  return {
    'name': 'Test server',
    'authMode': authMode,
    'joinable': true,
    'port': 26211,
    'mods': <Map<String, dynamic>>[],
    if (modSync != null) 'modSync': modSync,
  };
}
