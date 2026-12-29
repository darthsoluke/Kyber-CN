import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/kyber/services/server_join_collection_service.dart';
import 'package:kyber_launcher/features/mods/helper/preloaded_mods_helper.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/features/mods/providers/collection_editor_cubit.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';
import 'package:path/path.dart' as p;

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

  test('preload cleanup only removes unchanged owned cache files', () async {
    final root = await hiveDirectory.createTemp('mods_');
    final cache = PreloadCache(root.path);
    await cache.prepare();
    final owned = File(p.join(cache.directory.path, 'owned.fbmod'));
    await owned.writeAsString('download');
    await cache.record(owned);
    for (final folder in ['my-preloadedMods', 'preloadedMods']) {
      final path = p.join(folder, 'owned.fbmod');
      final file = File(p.join(root.path, path));
      await file.create(recursive: true);
      await cache.removeStale(path);
      expect(await file.exists(), isTrue);
    }
    final other = File(p.join(cache.directory.path, 'other.fbmod'));
    await other.writeAsString('user');
    await cache.removeStale(p.relative(other.path, from: root.path));
    expect(await other.exists(), isTrue);
    final path = p.relative(owned.path, from: root.path);
    await cache.removeStale(path);
    expect(await owned.exists(), isFalse);
    await owned.writeAsString('download');
    await cache.record(owned);
    await owned.writeAsString('replacement');
    await cache.removeStale(path);
    expect(await owned.readAsString(), 'replacement');
  });

  test(
    'bulk editor import publishes one ordered list without duplicate paths',
    () async {
      final editor = CollectionEditorCubit();
      addTearDown(editor.close);
      final a = _mod('pack/a.fbmod', name: 'A', version: '1');
      final b = _mod('pack/b.fbmod', name: 'B', version: '1');
      final updates = <CollectionEditorState>[];
      final sub = editor.stream.listen(updates.add);
      addTearDown(sub.cancel);
      editor.createCollection(initialMods: [a, b, a]);
      editor.moveMod(2, 0);
      await editor.removeMod(-1);
      await Future<void>.delayed(Duration.zero);
      expect(updates.single.selectedCollection!.mods.map((m) => m.name), [
        'A',
        'B',
      ]);
    },
  );

  test('indexed lookup requires unambiguous paths or identities', () {
    final a = _mod('pack/a.fbmod', name: 'A', version: '1');
    final b = _mod('pack/b.fbmod', name: 'A', version: '1');
    final ref = a.toCollectionMod()..filename = r'PACK\A.fbmod';
    final index = LocalModIndex([a, b]);
    expect(index.resolve(ref), same(a));
    expect(index.resolve(ref..filename = null), isNull);
    expect(LocalModIndex([a, a]).atPath(a.filename), isNull);
  });

  test('host selects cosmetics without replacing the active gameplay root', () {
    final a = _mod('old.fbmod', name: requiredName, version: requiredVersion);
    final b = _mod(
      'active.fbmod',
      name: requiredName,
      version: requiredVersion,
    );
    final skin = _mod(
      'skin.fbmod',
      name: 'skin',
      version: '1',
      category: 'Cosmetic',
    );
    final service = ServerJoinCollectionService(
      mods: ModService(mods: [a, b, skin]),
    );
    ModCollectionMetaData pack(List<FrostyMod> mods) => ModCollectionMetaData(
      localId: 't',
      title: 'test',
      mods: mods.map((m) => m.toCollectionMod()).toList(),
    );
    final personal = pack([a, skin]);
    final selected = service.ownLoadout(
      server: server,
      host: pack([b]),
      personal: personal,
    );
    expect(
      service
          .buildBundle(server: server, selectedCollection: selected)
          .modData
          .modPaths,
      [b.filename, skin.filename],
    );
    expect(
      () => service.ownLoadout(server: server, host: null, personal: personal),
      throwsStateError,
    );
    expect(
      () => service.ownLoadout(
        server: server,
        host: pack([]),
        personal: personal,
      ),
      throwsStateError,
    );
  });

  test('self join resolves the selected path and rejects ambiguous roots', () {
    final a = _mod('a.fbmod', name: requiredName, version: requiredVersion);
    final b = _mod(
      'pack/b.fbmod',
      name: requiredName,
      version: requiredVersion,
    );
    final service = ServerJoinCollectionService(
      mods: ModService(mods: [a, b]),
    );
    final selected = ModCollectionMetaData(
      localId: 'local',
      title: 'Local',
      mods: [b.toCollectionMod()..filename = r'PACK\B.fbmod'],
    );
    ServerJoinBundle join() =>
        service.buildBundle(server: server, selectedCollection: selected);
    expect(join().modData.modPaths, [b.filename]);
    expect(() => service.buildBundle(server: server), throwsStateError);
    selected.mods.single.filename = null;
    expect(join, throwsStateError);
    selected.mods.single.filename = 'gone.fbmod';
    expect(join, throwsStateError);
  });

  test(
    'deleting during edits preserves unsaved edits and the other copy',
    () async {
      final a = _mod('a.fbmod', name: 'Pack', version: '1');
      final b = _mod('b.fbmod', name: 'Pack', version: '1');
      final editor = CollectionEditorCubit();
      addTearDown(editor.close);
      editor.createCollection(initialMods: [a]);
      await editor.saveCollection();
      editor.editCollection();
      editor.changeTitle('Edited');
      await editor.addMod(b);
      editor.removeDeletedMod(a, [a, b]);
      expect(editor.state.editing, isTrue);
      await editor.saveCollection();
      editor.cancelEdit();
      expect(editor.state.selectedCollection!.title, 'Edited');
      expect(editor.state.selectedCollection!.mods.single.filename, b.filename);
    },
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
  String category = 'Gameplay',
}) {
  return FrostyMod(
    version: 1,
    gameVersion: 0,
    filename: filename,
    details: FrostyModDetails(
      name,
      'Kyber',
      category,
      version,
      'Test Mod',
    ),
  );
}
