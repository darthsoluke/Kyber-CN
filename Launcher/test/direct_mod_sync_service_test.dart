import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/direct_mod_sync_service.dart';

void main() {
  late HttpServer httpServer;
  late List<int> manifestBytes;

  setUp(() async {
    final namespace = _namespaceForRoot(
      rootName: 'Test Mod',
      rootVersion: '1.0',
      fileName: 'root.fbmod',
      fileSize: 42,
      sha256: 'a' * 64,
    );
    manifestBytes = utf8.encode(
      jsonEncode({
        'schema': 'kyber_mod_sync_v2',
        'mods': [
          {
            'id': 0,
            'rootName': 'Test Mod',
            'rootVersion': '1.0',
            'fileRole': 'root',
            'fileName': 'root.fbmod',
            'relativePath': '.kyber_server_mods/$namespace/root.fbmod',
            'fileSize': 42,
            'sha256': 'a' * 64,
            'publicLink': '',
            'serverHostedPath': '/mods/0/root.fbmod',
          },
        ],
      }),
    );
    httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      if (request.uri.path != '/manifest.json') {
        request.response.statusCode = HttpStatus.notFound;
      } else {
        request.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.json
          ..add(manifestBytes);
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await httpServer.close(force: true);
  });

  test('fetches a same-host manifest with the advertised SHA-256', () async {
    final manifest = await DirectModSyncService().fetchManifest(
      _server(
        manifestUrl: 'http://127.0.0.1:${httpServer.port}/manifest.json',
        manifestHash: crypto.sha256.convert(manifestBytes).toString(),
      ),
    );

    expect(manifest, isNotNull);
    expect(manifest!.entries, hasLength(1));
    expect(manifest.entries.single.rootName, 'Test Mod');
  });

  test('rejects a manifest whose bytes do not match metadata', () async {
    expect(
      DirectModSyncService().fetchManifest(
        _server(
          manifestUrl: 'http://127.0.0.1:${httpServer.port}/manifest.json',
          manifestHash: 'f' * 64,
        ),
      ),
      throwsA(
        isA<DirectModSyncException>().having(
          (error) => error.message,
          'message',
          contains('hash mismatch'),
        ),
      ),
    );
  });

  test('rejects a manifest host different from the selected server', () async {
    expect(
      DirectModSyncService().fetchManifest(
        _server(
          ip: '192.0.2.10',
          manifestUrl: 'http://127.0.0.1:${httpServer.port}/manifest.json',
          manifestHash: crypto.sha256.convert(manifestBytes).toString(),
        ),
      ),
      throwsA(
        isA<DirectModSyncException>().having(
          (error) => error.message,
          'message',
          contains('does not match'),
        ),
      ),
    );
  });
}

String _namespaceForRoot({
  required String rootName,
  required String rootVersion,
  required String fileName,
  required int fileSize,
  required String sha256,
}) {
  final canonicalGroup = {
    'rootName': rootName.toLowerCase(),
    'rootVersion': rootVersion.toLowerCase(),
    'files': [
      {
        'fileRole': 'root',
        'relativePath': fileName.toLowerCase(),
        'fileSize': fileSize,
        'sha256': sha256,
      },
    ],
  };
  final digest = crypto.sha256
      .convert(utf8.encode(jsonEncode(canonicalGroup)))
      .toString();
  return 'mod-${digest.substring(0, 32)}';
}

Server _server({
  String ip = '127.0.0.1',
  required String manifestUrl,
  required String manifestHash,
}) {
  return Server(
    id: 'direct:test',
    official: false,
    name: 'Test Server',
    levelSetup: LevelSetup(),
    requiresPassword: false,
    creator: 'Test',
    ip: ip,
    port: 25200,
    mods: [ServerMod(name: 'Test Mod', version: '1.0')],
    meta: [
      const MapEntry(LanServerMetadata.modSyncEnabledKey, '1'),
      MapEntry(LanServerMetadata.modSyncManifestUrlKey, manifestUrl),
      MapEntry(LanServerMetadata.modSyncManifestSha256Key, manifestHash),
    ],
  );
}
