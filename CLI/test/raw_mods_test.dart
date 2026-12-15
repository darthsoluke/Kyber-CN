import 'package:kyber_cli/utils/types/raw_mods.dart';
import 'package:test/test.dart';

void main() {
  group('RawMods', () {
    test('preserves ordered root and load paths', () {
      final rawMods = RawMods.fromJson({
        'basePath': r'C:\mods',
        'rootPaths': ['root-b.fbmod', 'root-a.fbcollection'],
        'loadPaths': ['load-c.fbmod', 'load-a.fbmod', 'load-b.fbmod'],
      });

      expect(rawMods.rootPaths, ['root-b.fbmod', 'root-a.fbcollection']);
      expect(rawMods.loadPaths, [
        'load-c.fbmod',
        'load-a.fbmod',
        'load-b.fbmod',
      ]);
    });

    test('maps legacy modPaths to roots and loads', () {
      final rawMods = RawMods.fromJson({
        'basePath': r'C:\mods',
        'modPaths': ['second.fbmod', 'first.fbmod'],
      });

      expect(rawMods.rootPaths, ['second.fbmod', 'first.fbmod']);
      expect(rawMods.loadPaths, ['second.fbmod', 'first.fbmod']);
    });

    test('emits only the new schema', () {
      const rawMods = RawMods(
        basePath: r'C:\mods',
        rootPaths: ['pack.fbcollection'],
        loadPaths: ['one.fbmod', 'two.fbmod'],
      );

      expect(rawMods.toJson(), {
        'basePath': r'C:\mods',
        'rootPaths': ['pack.fbcollection'],
        'loadPaths': ['one.fbmod', 'two.fbmod'],
      });
      expect(rawMods.toJson(), isNot(contains('modPaths')));
    });

    test('does not disguise a partial new manifest as legacy', () {
      expect(
        () => RawMods.fromJson({
          'basePath': r'C:\mods',
          'rootPaths': ['root.fbmod'],
          'modPaths': ['legacy.fbmod'],
        }),
        throwsA(anything),
      );
    });
  });
}
