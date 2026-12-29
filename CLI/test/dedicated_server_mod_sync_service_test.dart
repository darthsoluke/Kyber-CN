import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:kyber_cli/services/dedicated_server_mod_sync_service.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('DedicatedServerModSyncManifest', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kyber_mod_sync_test_');
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test('publishes a strict SHA-256 entry for a gameplay Mod', () async {
      final file = File(p.join(tempDir.path, 'root.fbmod'))
        ..writeAsBytesSync([1, 2, 3, 4, 5, 6]);
      final manifest = await DedicatedServerModSyncManifest.build(
        gameplayMods: [_mod(file.path)],
        port: 26212,
      );

      expect(manifest.toJson()['schema'], 'kyber_mod_sync_v2');
      expect(manifest.mods, hasLength(1));
      expect(manifest.mods.single.rootName, 'Test Mod');
      expect(manifest.mods.single.fileRole, 'root');
      expect(manifest.mods.single.sha256, hasLength(64));
      final moved = await DedicatedServerModSyncManifest.build(
        gameplayMods: [_mod(file.path)],
        port: 26213,
      );
      expect(moved.sha256, manifest.sha256);
      expect(
        manifest.mods.single.relativePath,
        matches(RegExp(r'^\.kyber_server_mods/mod-[0-9a-f]{32}/root\.fbmod$')),
      );
    });

    test(
      'preserves collection dependency paths as one logical group',
      () async {
        final root = File(p.join(tempDir.path, 'pack.fbcollection'))
          ..writeAsBytesSync([10, 20, 30]);
        final dependency = File(p.join(tempDir.path, 'nested', 'child.fbmod'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([40, 50, 60]);

        final manifest = await DedicatedServerModSyncManifest.build(
          gameplayMods: [
            _mod(
              root.path,
              isCollection: true,
              dependencies: [p.join('nested', p.basename(dependency.path))],
            ),
          ],
          port: 26212,
        );

        expect(manifest.mods, hasLength(2));
        expect(manifest.mods.map((entry) => entry.rootName).toSet(), {
          'Test Mod',
        });
        final namespace = p.posix.split(manifest.mods.first.relativePath)[1];
        expect(
          manifest.mods.last.relativePath,
          '.kyber_server_mods/$namespace/nested/child.fbmod',
        );
        expect(manifest.mods.last.fileRole, 'dependency');
      },
    );

    test('changes the install namespace when Mod content changes', () async {
      final file = File(p.join(tempDir.path, 'root.fbmod'))
        ..writeAsBytesSync([1, 2, 3]);
      final first = await DedicatedServerModSyncManifest.build(
        gameplayMods: [_mod(file.path)],
        port: 26212,
      );

      file.writeAsBytesSync([1, 2, 4]);
      final second = await DedicatedServerModSyncManifest.build(
        gameplayMods: [_mod(file.path)],
        port: 26212,
      );

      expect(
        p.posix.dirname(first.mods.single.relativePath),
        isNot(p.posix.dirname(second.mods.single.relativePath)),
      );
    });

    test('rejects collection dependencies outside their directory', () async {
      final collectionDir = Directory(p.join(tempDir.path, 'collection'))
        ..createSync();
      final root = File(p.join(collectionDir.path, 'pack.fbcollection'))
        ..writeAsBytesSync([1]);
      File(p.join(tempDir.path, 'outside.fbmod')).writeAsBytesSync([2]);

      expect(
        () => DedicatedServerModSyncManifest.build(
          gameplayMods: [
            _mod(
              root.path,
              isCollection: true,
              dependencies: [p.join('..', 'outside.fbmod')],
            ),
          ],
          port: 26212,
        ),
        throwsA(isA<DedicatedServerModSyncException>()),
      );
    });

    test('rejects normalized duplicate collection dependencies', () async {
      final root = File(p.join(tempDir.path, 'pack.fbcollection'))
        ..writeAsBytesSync([1]);
      File(p.join(tempDir.path, 'child.fbmod')).writeAsBytesSync([2]);

      await expectLater(
        DedicatedServerModSyncManifest.build(
          gameplayMods: [
            _mod(
              root.path,
              isCollection: true,
              dependencies: ['child.fbmod', r'nested\..\CHILD.fbmod'],
            ),
          ],
          port: 26212,
        ),
        throwsA(
          isA<DedicatedServerModSyncException>().having(
            (error) => error.message,
            'message',
            contains('duplicate dependency'),
          ),
        ),
      );
    });

    test('rejects nested Frosty collection dependencies', () async {
      final root = File(p.join(tempDir.path, 'pack.fbcollection'))
        ..writeAsBytesSync([1]);
      File(p.join(tempDir.path, 'nested.fbcollection')).writeAsBytesSync([2]);

      expect(
        () => DedicatedServerModSyncManifest.build(
          gameplayMods: [
            _mod(
              root.path,
              isCollection: true,
              dependencies: ['nested.fbcollection'],
            ),
          ],
          port: 26212,
        ),
        throwsA(
          isA<DedicatedServerModSyncException>().having(
            (error) => error.message,
            'message',
            contains('Nested Frosty collections are not supported'),
          ),
        ),
      );
    });

    test('rejects duplicate gameplay Mod identities', () async {
      final first = File(p.join(tempDir.path, 'first.fbmod'))
        ..writeAsBytesSync([1]);
      final second = File(p.join(tempDir.path, 'second.fbmod'))
        ..writeAsBytesSync([2]);

      expect(
        () => DedicatedServerModSyncManifest.build(
          gameplayMods: [_mod(first.path), _mod(second.path)],
          port: 26212,
        ),
        throwsA(isA<DedicatedServerModSyncException>()),
      );
    });

    test('rejects empty files before publishing', () async {
      final empty = File(p.join(tempDir.path, 'empty.fbmod'))..createSync();

      expect(
        () => DedicatedServerModSyncManifest.build(
          gameplayMods: [_mod(empty.path)],
          port: 26212,
        ),
        throwsA(isA<DedicatedServerModSyncException>()),
      );
    });
  });

  test(
    'HTTP endpoint supports manifest verification and byte ranges',
    () async {
      final tempDir = Directory.systemTemp.createTempSync(
        'kyber_mod_http_test_',
      );
      const filename = "星战 O'Brien (1).fbmod";
      final file = File(p.join(tempDir.path, filename))
        ..writeAsBytesSync(List<int>.generate(16, (index) => index));
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();

      final service = DedicatedServerModSyncService(logger: Logger());
      final client = HttpClient();
      try {
        final manifest = await service.prepare(
          gameplayMods: [_mod(file.path)],
          port: port,
        );
        expect(manifest, isNotNull);
        final temporaryOwner = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
        );
        await temporaryOwner.close();
        await service.listen(manifest!);

        final manifestResponse = await (await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/manifest.json'),
        )).close();
        final manifestBody = await utf8.decoder.bind(manifestResponse).join();
        expect(manifestResponse.statusCode, HttpStatus.ok);
        expect(
          sha256.convert(utf8.encode(manifestBody)).toString(),
          manifest.sha256,
        );

        final uri = Uri.parse(
          'http://127.0.0.1:$port/mods/0/${Uri.encodeComponent(filename)}',
        );
        final rangeRequest = await client.getUrl(uri);
        rangeRequest.headers.set(HttpHeaders.rangeHeader, 'bytes=2-5');
        final rangeResponse = await rangeRequest.close();
        final bytes = await rangeResponse.fold<List<int>>(
          <int>[],
          (result, chunk) => result..addAll(chunk),
        );
        expect(rangeResponse.statusCode, HttpStatus.partialContent);
        final disposition = rangeResponse.headers.value('content-disposition')!;
        expect(disposition, startsWith("attachment; filename*=UTF-8''"));
        expect(disposition, contains('%27'));
        expect(Uri.decodeComponent(disposition.split("''").last), filename);
        expect(
          rangeResponse.headers.value(HttpHeaders.acceptRangesHeader),
          'bytes',
        );
        expect(bytes, [2, 3, 4, 5]);

        final postResponse = await (await client.postUrl(
          Uri.parse('http://127.0.0.1:$port/manifest.json'),
        )).close();
        expect(postResponse.statusCode, HttpStatus.methodNotAllowed);

        final wrongNameResponse = await (await client.getUrl(
          Uri.parse('http://127.0.0.1:$port/mods/0/not-the-mod.fbmod'),
        )).close();
        expect(wrongNameResponse.statusCode, HttpStatus.notFound);

        file.writeAsBytesSync(List<int>.generate(32, (index) => index));
        final changedResponse = await (await client.getUrl(uri)).close();
        expect(changedResponse.statusCode, HttpStatus.conflict);
        expect(
          await utf8.decoder.bind(changedResponse).join(),
          contains('changed after server startup'),
        );
      } finally {
        client.close(force: true);
        await service.stop();
        tempDir.deleteSync(recursive: true);
      }
    },
  );
}

FrostyMod _mod(
  String path, {
  bool isCollection = false,
  List<String>? dependencies,
}) {
  return FrostyMod(
    version: 1,
    gameVersion: 0,
    filename: path,
    details: FrostyModDetails(
      'Test Mod',
      'Kyber',
      'Gameplay',
      '1.0',
      'Test Mod',
    ),
    isCollection: isCollection,
    mods: dependencies,
  );
}
