import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';

void main() {
  final manifestUri = Uri.parse(
    'https://mods.example.test:26212/manifest.json',
  );

  test('parses a complete Mod group and resolves same-origin downloads', () {
    final manifest = DirectModSyncManifest.fromJson(
      {
        'schema': 'kyber_mod_sync_v2',
        'mods': _group([
          _file(id: 0, role: 'root', fileName: 'pack.fbcollection'),
          _file(
            id: 1,
            role: 'dependency',
            fileName: 'child.fbmod',
            relativeWithinGroup: 'nested/child.fbmod',
          ),
        ]),
      },
      manifestUri: manifestUri,
    );

    final entries = manifest.entriesFor(
      ServerMod(name: 'Test Mod', version: '1.0'),
    );
    expect(entries, hasLength(2));
    expect(
      entries.first.downloadUrl,
      'https://mods.example.test:26212/mods/0/pack.fbcollection',
    );
    expect(
      entries.first.installNamespace,
      startsWith('.kyber_server_mods/mod-'),
    );
  });

  test('rejects path traversal', () {
    final entries = _group([
      _file(id: 0, role: 'root', fileName: 'evil.fbmod'),
    ]);
    entries.single['relativePath'] = '../evil.fbmod';

    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': entries},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });

  test('rejects cross-origin and non-canonical hosted paths', () {
    final crossOrigin = _group([
      _file(id: 0, role: 'root', fileName: 'root.fbmod'),
    ]);
    crossOrigin.single['serverHostedPath'] = 'https://evil.example/root.fbmod';
    final nonCanonical = _group([
      _file(id: 0, role: 'root', fileName: 'root.fbmod'),
    ]);
    nonCanonical.single['serverHostedPath'] = '/other/root.fbmod';

    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': crossOrigin},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': nonCanonical},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });

  test('requires a valid SHA-256 and exactly one root per group', () {
    final invalidHash = _group([
      _file(id: 0, role: 'root', fileName: 'root.fbmod'),
    ]);
    invalidHash.single['sha256'] = 'not-a-hash';
    final noRoot = _group([
      _file(id: 0, role: 'root', fileName: 'child.fbmod'),
    ]);
    noRoot.single['fileRole'] = 'dependency';

    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': invalidHash},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': noRoot},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });

  test('rejects reordered or non-contiguous entry ids', () {
    final entries = _group([
      _file(id: 0, role: 'root', fileName: 'root.fbmod'),
    ]);
    entries.single['id'] = 7;
    entries.single['serverHostedPath'] = '/mods/7/root.fbmod';

    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': entries},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });

  test('rejects one Mod group spanning multiple install namespaces', () {
    final entries = _group([
      _file(id: 0, role: 'root', fileName: 'root.fbcollection'),
      _file(id: 1, role: 'dependency', fileName: 'child.fbmod'),
    ]);
    entries.last['relativePath'] =
        '.kyber_server_mods/mod-${'f' * 32}/child.fbmod';

    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': entries},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });

  test('rejects install namespaces reused by different Mod groups', () {
    final first = _group([
      _file(id: 0, role: 'root', fileName: 'first.fbmod'),
    ]);
    final second = _group(
      [_file(id: 1, role: 'root', fileName: 'second.fbmod')],
      rootName: 'Second Mod',
    );
    final firstNamespace = (first.single['relativePath']! as String).split(
      '/',
    )[1];
    second.single['relativePath'] =
        '.kyber_server_mods/$firstNamespace/second.fbmod';

    expect(
      () => DirectModSyncManifest.fromJson(
        {
          'schema': 'kyber_mod_sync_v2',
          'mods': [...first, ...second],
        },
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });

  test('rejects a namespace that does not match the group content', () {
    final entries = _group([
      _file(id: 0, role: 'root', fileName: 'root.fbmod'),
    ]);
    entries.single['relativePath'] =
        '.kyber_server_mods/mod-${'0' * 32}/root.fbmod';

    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': entries},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });

  test('rejects nested Frosty collection dependencies', () {
    final entries = _group([
      _file(id: 0, role: 'root', fileName: 'root.fbcollection'),
      _file(
        id: 1,
        role: 'dependency',
        fileName: 'nested.fbcollection',
      ),
    ]);

    expect(
      () => DirectModSyncManifest.fromJson(
        {'schema': 'kyber_mod_sync_v2', 'mods': entries},
        manifestUri: manifestUri,
      ),
      throwsFormatException,
    );
  });
}

typedef _FileSpec = ({
  int id,
  String role,
  String fileName,
  String relativeWithinGroup,
  int fileSize,
  String sha256,
});

_FileSpec _file({
  required int id,
  required String role,
  required String fileName,
  String? relativeWithinGroup,
  int fileSize = 42,
  String? sha256,
}) {
  return (
    id: id,
    role: role,
    fileName: fileName,
    relativeWithinGroup: relativeWithinGroup ?? fileName,
    fileSize: fileSize,
    sha256: sha256 ?? 'a' * 64,
  );
}

List<Map<String, Object>> _group(
  List<_FileSpec> files, {
  String rootName = 'Test Mod',
  String rootVersion = '1.0',
}) {
  final canonicalGroup = {
    'rootName': rootName.toLowerCase(),
    'rootVersion': rootVersion.toLowerCase(),
    'files': [
      for (final file in files)
        {
          'fileRole': file.role,
          'relativePath': file.relativeWithinGroup.toLowerCase(),
          'fileSize': file.fileSize,
          'sha256': file.sha256,
        },
    ],
  };
  final digest = crypto.sha256
      .convert(utf8.encode(jsonEncode(canonicalGroup)))
      .toString();
  final namespace = 'mod-${digest.substring(0, 32)}';

  return [
    for (final file in files)
      <String, Object>{
        'id': file.id,
        'rootName': rootName,
        'rootVersion': rootVersion,
        'fileRole': file.role,
        'fileName': file.fileName,
        'relativePath':
            '.kyber_server_mods/$namespace/${file.relativeWithinGroup}',
        'fileSize': file.fileSize,
        'sha256': file.sha256,
        'publicLink': '',
        'serverHostedPath': '/mods/${file.id}/${file.fileName}',
      },
  ];
}
