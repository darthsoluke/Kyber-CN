import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dio/dio.dart';
import 'package:hive_ce/hive.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/server_browser/services/mod_package_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/direct_mod_sync_service.dart';

void main() {
  final content = List<int>.generate(42, (i) => i);
  final fileHash = crypto.sha256.convert(content).toString();
  late HttpServer httpServer;
  late List<int> manifestBytes;

  setUp(() async {
    final namespace = _namespaceForRoot(
      rootName: 'Test Mod',
      rootVersion: '1.0',
      fileName: 'root.fbmod',
      fileSize: 42,
      sha256: fileHash,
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
            'sha256': fileHash,
            'publicLink': '',
            'serverHostedPath': '/mods/0/root.fbmod',
          },
        ],
      }),
    );
    httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      if (request.uri.path == '/mods/0/root.fbmod') {
        request.response.add(content);
      } else if (request.uri.path != '/manifest.json') {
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
  Server localRoom() => _server(
    manifestUrl: 'http://127.0.0.1:${httpServer.port}/manifest.json',
    manifestHash: crypto.sha256.convert(manifestBytes).toString(),
  );

  test('cancelled room export leaves no visible or partial package', () async {
    final tmp = await Directory.systemTemp.createTemp('kyber-room-');
    addTearDown(() => tmp.delete(recursive: true));
    final library = await tmp.createTemp('library-');
    final destination = await tmp.createTemp('export-');
    final packs = ModPackageService(DirectModSyncService(), library);
    var active = true;
    await expectLater(
      packs.exportRoom(
        localRoom(),
        destination,
        active: () => active,
        progress: (_, _) => active = false,
      ),
      throwsA(isA<DirectModSyncException>()),
    );
    expect(await destination.list().toList(), isEmpty);
    await expectLater(
      packs.exportRoom(
        localRoom(),
        library,
        active: () => true,
        progress: (_, _) => fail('unexpected download'),
      ),
      throwsA(isA<DirectModSyncException>()),
    );
    expect(await library.list().toList(), isEmpty);
  });

  test(
    'export, import without server, recover cached files and reject corruption',
    () async {
      final tmp = await Directory.systemTemp.createTemp('kyber-modtest-');
      addTearDown(() async {
        await sl.reset();
        await Hive.close();
        await tmp.delete(recursive: true);
      });
      Hive.init(tmp.path);
      final library = await tmp.createTemp('empty-');
      final box = await Hive.openBox<dynamic>('data');
      await box.put('modsPath', library.path);
      sl.registerSingletonAsync<ModService>(() async => ModService());
      await sl.isReady<ModService>();
      final sync = DirectModSyncService();
      final packs = ModPackageService(sync, library);
      final room = localRoom();
      final folder = await packs.exportRoom(
        room,
        tmp,
        active: () => true,
        progress: (i, n) => expect(i, n),
      );
      await httpServer.close(force: true);
      final file = File(p.join(folder.path, 'mods', '0', 'root.fbmod'));
      await file.writeAsBytes(content.reversed.toList());
      await expectLater(
        packs.importFolder(room, folder, active: () => true),
        throwsA(isA<DirectModSyncException>()),
      );
      expect(await packs.cached(room), isNull);
      await file.writeAsBytes(content);
      final manifest = await packs.importFolder(
        room,
        folder,
        active: () => true,
      );
      final entry = manifest.entries.single;
      expect(entry.downloadUrl, isEmpty);
      expect(await sync.isInstalled(room.mods.single, manifest), isTrue);
      final installed = File(
        p.joinAll([library.path, ...p.posix.split(entry.relativePath)]),
      );
      final subfolder = await Directory(p.join(library.path, '本地模组')).create();
      final reused = await installed.rename(
        p.join(subfolder.path, 'renamed.fbmod'),
      );
      final cached = (await packs.cached(room))!;
      await packs.reuseLocal(cached, active: () => true);
      expect(
        await sync.isInstalled(room.mods.single, cached, forceRehash: true),
        isTrue,
      );
      expect(await installed.exists(), isFalse);
      expect(cached.entries.single.loadPath, '本地模组/renamed.fbmod');
      final modified = await reused.lastModified();
      await reused.writeAsBytes(content.reversed.toList());
      await reused.setLastModified(modified);
      expect(
        await DirectModSyncService().isInstalled(
          room.mods.single,
          cached,
          forceRehash: true,
        ),
        isFalse,
      );
      room.meta[LanServerMetadata.modSyncManifestSha256Key] = 'f' * 64;
      expect(await packs.cached(room), isNull);
      await expectLater(
        packs.importFolder(room, folder, active: () => true),
        throwsA(isA<DirectModSyncException>()),
      );
    },
  );

  test(
    'mirror is opt-in and resolves only files under the approved directory',
    () async {
      final mirror = Uri.parse(
        'https://cdn.example.org/rooms/pack/manifest.json',
      );
      final room = localRoom();
      room.meta[LanServerMetadata.modSyncEnabledKey] = '0';
      room.meta[LanServerMetadata.modPackageKey] = '1';
      room.meta[LanServerMetadata.modMirrorKey] = mirror.toString();
      final requests = <Uri>[];
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (options, handler) {
              requests.add(options.uri);
              expect(options.followRedirects, isFalse);
              handler.resolve(
                Response(
                  requestOptions: options,
                  statusCode: 200,
                  data: ResponseBody.fromBytes(manifestBytes, 200),
                ),
              );
            },
          ),
        );
      final sync = DirectModSyncService(dio: dio);
      expect(await sync.fetchManifest(room), isNull);
      await expectLater(
        sync.fetchManifest(
          room,
          approvedMirror: mirror.replace(host: 'other.example.org'),
        ),
        throwsA(isA<DirectModSyncException>()),
      );
      expect(requests, isEmpty);
      final manifest = await sync.fetchManifest(room, approvedMirror: mirror);
      expect(requests, [mirror]);
      expect(
        manifest!.entries.single.downloadUrl,
        'https://cdn.example.org/rooms/pack/mods/0/root.fbmod',
      );
    },
  );

  test(
    'external package invitations require independent HTTPS directories',
    () {
      const base = 'game.example:35000->36000';
      const parse = SakuraFrpDiscoveryService.parseInvite;
      const suffix = '#mods=https://cdn.example/pack';
      expect(
        parse('$base$suffix')!.toEndpointLine(),
        '$base$suffix/manifest.json',
      );
      for (final invalid in [
        'kyber://$base$suffix',
        '$base->40000$suffix',
        '$base$suffix?key=private',
        '$base#mods=https://a:b@cdn.example/',
        '$base#mods=http://cdn.example/',
        '$base#mods=https://game.example/',
        '$base#mods=https://127.0.0.1/',
        '$base#mods=https://cdn.example:70000/',
      ]) {
        expect(parse(invalid), isNull, reason: invalid);
      }
    },
  );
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
