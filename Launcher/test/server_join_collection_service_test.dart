import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/kyber/services/server_join_collection_service.dart';
import 'package:kyber_launcher/features/mods/providers/collection_editor_cubit.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';

void main() {
  late Directory hiveDirectory;

  setUpAll(() async {
    hiveDirectory = Directory.systemTemp.createTempSync(
      'kyber_join_collection_test_',
    );
    Hive.init(hiveDirectory.path);
    await Hive.openBox<dynamic>('data');
    Hive.registerAdapter(ModCollectionMetaDataAdapter());
    Hive.registerAdapter(CollectionModAdapter());
    await Hive.openBox<ModCollectionMetaData>('modCollections');
  });

  tearDownAll(() async {
    await Hive.close();
    hiveDirectory.deleteSync(recursive: true);
  });

  const requiredName = 'Required Gameplay Mod';
  const requiredVersion = '1.0';
  final server = Server(
    id: 'server-id',
    name: 'Test server',
    mods: [ServerMod(name: requiredName, version: requiredVersion)],
  );

  test(
    'adding, sorting and cancelling edits preserves the last save',
    () async {
      final first = _mod('a.fbmod', name: 'A', version: '1');
      final second = _mod('b.fbmod', name: 'B', version: '1');
      final editor = CollectionEditorCubit();
      addTearDown(editor.close);
      editor.createCollection(initialMods: [first, second]);
      await editor.addMod(second);
      editor.moveMod(0, 0);
      editor.moveMod(0, 2);
      await editor.saveCollection();
      editor.editCollection();
      expect(editor.hasUnsavedChanges(), isFalse);
      await editor.removeMod(0);
      expect(editor.hasUnsavedChanges(), isTrue);
      editor.cancelEdit();
      expect(editor.state.selectedCollection!.mods.map((m) => m.name), [
        'B',
        'A',
      ]);
      await editor.addMod(
        _mod('c.fbmod', name: 'C', version: '1'),
        force: true,
        save: true,
      );
      editor.cancelEdit();
      expect(editor.state.selectedCollection!.mods.map((m) => m.name), [
        'B',
        'A',
        'C',
      ]);
    },
  );

  test('adds required gameplay Mods when no collection is selected', () {
    final required = _mod(
      'required.fbmod',
      name: requiredName,
      version: requiredVersion,
    );
    final result = ServerJoinCollectionService(
      mods: ModService(mods: [required], hiddenMods: const []),
    ).build(server: server);

    expect(result.mods, hasLength(1));
    expect(result.mods.single.filename, 'required.fbmod');
  });

  test('uses the manifest path instead of an older same-version cache', () {
    const fileSize = 42;
    final fileHash = 'c' * 64;
    final namespace = _namespaceFor(
      rootName: requiredName,
      rootVersion: requiredVersion,
      fileName: 'required.fbmod',
      fileSize: fileSize,
      sha256: fileHash,
    );
    final exactPath = '.kyber_server_mods/$namespace/required.fbmod';
    final old = _mod(
      '.kyber_server_mods/mod-${'b' * 32}/required.fbmod',
      name: requiredName,
      version: requiredVersion,
    );
    final exact = _mod(
      exactPath,
      name: requiredName,
      version: requiredVersion,
    );
    final manifest = DirectModSyncManifest.fromJson(
      {
        'schema': 'kyber_mod_sync_v2',
        'mods': [
          {
            'id': 0,
            'rootName': requiredName,
            'rootVersion': requiredVersion,
            'fileRole': 'root',
            'fileName': 'required.fbmod',
            'relativePath': exactPath,
            'fileSize': fileSize,
            'sha256': fileHash,
            'publicLink': '',
            'serverHostedPath': '/mods/0/required.fbmod',
          },
        ],
      },
      manifestUri: Uri.parse('http://192.168.5.25:26212/manifest.json'),
    );

    final bundle = ServerJoinCollectionService(
      mods: ModService(mods: [old], hiddenMods: const []),
      manifestModReader: (_) => exact,
    ).buildBundle(server: server, modSyncManifest: manifest);

    expect(bundle.collection.mods, hasLength(1));
    expect(bundle.collection.mods.single.filename, exactPath);
    expect(bundle.launchMods.single.filename, exactPath);
    expect(bundle.modData.modPaths, [exactPath]);
    expect(bundle.modData.modPaths, isNot(contains(old.filename)));
  });
}

String _namespaceFor({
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

FrostyMod _mod(
  String filename, {
  required String name,
  required String version,
}) {
  return FrostyMod(
    version: 1,
    gameVersion: 0,
    filename: filename,
    details: FrostyModDetails(
      name,
      'Kyber',
      'Gameplay',
      version,
      'Test Mod',
    ),
  );
}
