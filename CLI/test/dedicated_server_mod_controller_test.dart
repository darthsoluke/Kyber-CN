import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:kyber_cli/controllers/dedicated_server_mod_controller.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/frosty_test_files.dart';

void main() {
  group('DedicatedServerModController', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kyber_mod_test_');
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test('resolves empty mod config when no mod input is configured', () async {
      final config = await DedicatedServerModController(
        argResults: _parseModArgs([]),
        environment: const {},
      ).resolve();

      expect(config.modData, isNull);
      expect(config.gameplayMods, isEmpty);
      expect(config.hasGameplayMods, isFalse);
    });

    test('rejects mod-folder conflicts', () {
      final modFolder = Directory('${tempDir.path}/mods')..createSync();
      final rawMods = File('${tempDir.path}/raw.json')..writeAsStringSync('{}');

      expect(
        () => DedicatedServerModController(
          argResults: _parseModArgs([
            '--mod-folder',
            modFolder.path,
            '--raw-mods',
            rawMods.path,
          ]),
          environment: const {},
        ).resolve(),
        throwsA(isA<DedicatedServerModConfigException>()),
      );
    });

    test('requires collection mods directory for collection file', () {
      final collection = File('${tempDir.path}/test.kbcollection')
        ..writeAsStringSync('{}');

      expect(
        () => DedicatedServerModController(
          argResults: _parseModArgs(['--collection-file', collection.path]),
          environment: const {},
        ).resolve(),
        throwsA(isA<DedicatedServerModConfigException>()),
      );
    });

    test('rejects missing raw mod manifest', () {
      expect(
        () => DedicatedServerModController(
          argResults: _parseModArgs([
            '--raw-mods',
            '${tempDir.path}/missing.json',
          ]),
          environment: const {},
        ).resolve(),
        throwsA(isA<DedicatedServerModConfigException>()),
      );
    });

    test('honors KYBER_MOD_FOLDER and rejects missing directory', () {
      expect(
        () => DedicatedServerModController(
          argResults: _parseModArgs([]),
          environment: {'KYBER_MOD_FOLDER': '${tempDir.path}/missing'},
        ).resolve(),
        throwsA(isA<DedicatedServerModConfigException>()),
      );
    });

    test('rejects raw Mod paths outside the configured base directory', () {
      final modsDirectory = Directory('${tempDir.path}/mods')..createSync();
      final outsideMod = File('${tempDir.path}/outside.fbmod')
        ..writeAsBytesSync([1]);
      final rawMods = File('${tempDir.path}/raw.json')
        ..writeAsStringSync(
          jsonEncode({
            'basePath': modsDirectory.path,
            'modPaths': [outsideMod.path],
          }),
        );

      expect(
        () => DedicatedServerModController(
          argResults: _parseModArgs(['--raw-mods', rawMods.path]),
          environment: const {},
        ).resolve(),
        throwsA(
          isA<DedicatedServerModConfigException>().having(
            (error) => error.message,
            'message',
            contains('outside its configured directory'),
          ),
        ),
      );
    });

    test(
      'keeps publication roots separate from ordered Module loads',
      () async {
        final child = writeTestFrostyMod(
          tempDir,
          p.join('children', 'child.fbmod'),
          name: 'Collection Child',
        );
        final direct = writeTestFrostyMod(
          tempDir,
          'direct.fbmod',
          name: 'Direct Root',
        );
        final collection = writeTestFrostyCollection(
          tempDir,
          'pack.fbcollection',
          name: 'Collection Root',
          mods: [p.relative(child.path, from: tempDir.path)],
        );
        final rawMods = _writeRawMods(tempDir, {
          'basePath': tempDir.path,
          'rootPaths': [
            p.relative(collection.path, from: tempDir.path),
            p.relative(direct.path, from: tempDir.path),
          ],
          'loadPaths': [
            p.relative(direct.path, from: tempDir.path),
            p.relative(child.path, from: tempDir.path),
          ],
        });

        final config = await DedicatedServerModController(
          argResults: _parseModArgs(['--raw-mods', rawMods.path]),
          environment: const {},
        ).resolve();

        expect(config.gameplayMods.map((mod) => mod.details.name), [
          'Collection Root',
          'Direct Root',
        ]);
        final modData = config.modData!;
        expect(modData.modPaths, [
          p.relative(direct.path, from: tempDir.path),
          p.relative(child.path, from: tempDir.path),
        ]);
        expect(modData.mods.map((mod) => mod.name), [
          'Collection Root',
          'Direct Root',
        ]);
        expect(modData.explodedMods.map((mod) => mod.name), [
          'Collection Child',
          'Direct Root',
        ]);
      },
    );

    test('accepts legacy modPaths without changing order', () async {
      final second = writeTestFrostyMod(
        tempDir,
        'second.fbmod',
        name: 'Second',
      );
      final first = writeTestFrostyMod(tempDir, 'first.fbmod', name: 'First');
      final orderedPaths = [
        p.relative(second.path, from: tempDir.path),
        p.relative(first.path, from: tempDir.path),
      ];
      final rawMods = _writeRawMods(tempDir, {
        'basePath': tempDir.path,
        'modPaths': orderedPaths,
      });

      final config = await DedicatedServerModController(
        argResults: _parseModArgs(['--raw-mods', rawMods.path]),
        environment: const {},
      ).resolve();

      expect(config.gameplayMods.map((mod) => mod.details.name), [
        'Second',
        'First',
      ]);
      expect(config.modData!.modPaths, orderedPaths);
    });

    test('rejects an unparseable loadPath', () {
      final root = writeTestFrostyMod(tempDir, 'root.fbmod', name: 'Root');
      final corrupt = File(p.join(tempDir.path, 'corrupt.fbmod'))
        ..writeAsBytesSync([1, 2, 3]);
      final rawMods = _writeRawMods(tempDir, {
        'basePath': tempDir.path,
        'rootPaths': [p.relative(root.path, from: tempDir.path)],
        'loadPaths': [p.relative(corrupt.path, from: tempDir.path)],
      });

      expect(
        () => DedicatedServerModController(
          argResults: _parseModArgs(['--raw-mods', rawMods.path]),
          environment: const {},
        ).resolve(),
        throwsA(
          isA<DedicatedServerModConfigException>().having(
            (error) => error.message,
            'message',
            allOf(contains('loadPaths'), contains(corrupt.path)),
          ),
        ),
      );
    });

    test('rejects nested collections in rootPaths', () {
      final nested = writeTestFrostyCollection(
        tempDir,
        'nested.fbcollection',
        name: 'Nested',
        mods: const [],
      );
      final outer = writeTestFrostyCollection(
        tempDir,
        'outer.fbcollection',
        name: 'Outer',
        mods: [p.basename(nested.path)],
      );
      final rawMods = _writeRawMods(tempDir, {
        'basePath': tempDir.path,
        'rootPaths': [p.relative(outer.path, from: tempDir.path)],
        'loadPaths': const <String>[],
      });

      expect(
        () => DedicatedServerModController(
          argResults: _parseModArgs(['--raw-mods', rawMods.path]),
          environment: const {},
        ).resolve(),
        throwsA(
          isA<DedicatedServerModConfigException>().having(
            (error) => error.message,
            'message',
            contains('Nested Frosty collections are not supported'),
          ),
        ),
      );
    });
  });
}

File _writeRawMods(Directory directory, Map<String, Object?> json) {
  return File(p.join(directory.path, 'raw.json'))
    ..writeAsStringSync(jsonEncode(json));
}

ArgResults _parseModArgs(List<String> args) {
  return (ArgParser()
        ..addOption('mod-folder')
        ..addOption('collection-file')
        ..addOption('collection-mods-directory')
        ..addOption('raw-mods'))
      .parse(args);
}
