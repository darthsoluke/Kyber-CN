import 'dart:io';

import 'package:kyber_cli/utils/mod_helper.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/frosty_test_files.dart';

void main() {
  group('ModHelper', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kyber_mod_helper_test_');
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test('reads Frosty Mods in input order', () {
      final second = writeTestFrostyMod(
        tempDir,
        'second.fbmod',
        name: 'Second',
      );
      final first = writeTestFrostyMod(tempDir, 'first.fbmod', name: 'First');

      final mods = ModHelper.readFrostyMods([second.path, first.path]);

      expect(mods.map((mod) => mod.details.name), ['Second', 'First']);
    });

    test('expands each collection by exactly one level', () {
      final child = writeTestFrostyMod(
        tempDir,
        p.join('children', 'child.fbmod'),
        name: 'Child',
      );
      final direct = writeTestFrostyMod(
        tempDir,
        'direct.fbmod',
        name: 'Direct',
      );
      final collection = writeTestFrostyCollection(
        tempDir,
        'pack.fbcollection',
        name: 'Pack',
        mods: [p.relative(child.path, from: tempDir.path)],
      );
      final roots = ModHelper.readFrostyMods([collection.path, direct.path]);

      final expanded = ModHelper.expandMods(roots);

      expect(expanded.map((mod) => mod.details.name), ['Child', 'Direct']);
      expect(expanded, everyElement(isA<FrostyMod>()));
    });

    test('fails for a missing root path', () {
      final missing = p.join(tempDir.path, 'missing.fbmod');

      expect(
        () => ModHelper.readFrostyMods([missing]),
        throwsA(
          isA<ModReadException>().having(
            (error) => error.message,
            'message',
            contains(missing),
          ),
        ),
      );
    });

    test('fails for an unparseable root path', () {
      final corrupt = File(p.join(tempDir.path, 'corrupt.fbmod'))
        ..writeAsBytesSync([1, 2, 3]);

      expect(
        () => ModHelper.readFrostyMods([corrupt.path]),
        throwsA(
          isA<ModReadException>().having(
            (error) => error.message,
            'message',
            contains(corrupt.path),
          ),
        ),
      );
    });

    test('fails for a missing collection dependency', () {
      final collection = writeTestFrostyCollection(
        tempDir,
        'pack.fbcollection',
        name: 'Pack',
        mods: ['missing.fbmod'],
      );
      final roots = ModHelper.readFrostyMods([collection.path]);

      expect(
        () => ModHelper.expandMods(roots),
        throwsA(
          isA<ModReadException>().having(
            (error) => error.message,
            'message',
            contains('missing.fbmod'),
          ),
        ),
      );
    });

    test('rejects nested Frosty collections', () {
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
      final roots = ModHelper.readFrostyMods([outer.path]);

      expect(
        () => ModHelper.expandMods(roots),
        throwsA(
          isA<ModReadException>().having(
            (error) => error.message,
            'message',
            contains('Nested Frosty collections are not supported'),
          ),
        ),
      );
    });
  });
}
