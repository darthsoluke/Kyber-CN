import 'dart:io';

import 'package:kyber_collection/kyber_collection.dart';
import 'package:path/path.dart';

final class ModReadException implements Exception {
  const ModReadException(this.message);

  final String message;

  @override
  String toString() => message;
}

class ModHelper {
  ModHelper._();

  static List<FrostyMod> filterGameplayMods(List<FrostyMod> mods) {
    return mods
        .where(
          (mod) => [
            'gameplay',
            'maps',
            'map',
          ].contains(mod.details.category.toLowerCase()),
        )
        .toList();
  }

  static List<FrostyMod> expandMods(List<FrostyMod> mods) {
    final expandedMods = <FrostyMod>[];
    for (final mod in mods) {
      if (!mod.isCollection) {
        expandedMods.add(mod);
        continue;
      }

      for (final modPath in getCollectionMods(mod)) {
        if (extension(modPath).toLowerCase() == '.fbcollection') {
          throw ModReadException(
            'Nested Frosty collections are not supported: $modPath',
          );
        }

        final expandedMod = _readFrostyMod(modPath);
        if (expandedMod.isCollection) {
          throw ModReadException(
            'Nested Frosty collections are not supported: $modPath',
          );
        }

        expandedMods.add(expandedMod);
      }
    }

    return expandedMods;
  }

  static List<String> getCollectionMods(FrostyMod mod) {
    final collectionDirName = dirname(mod.filename);
    if (collectionDirName == '.') {
      return mod.mods ?? [];
    }

    return mod.mods
            ?.map(
              (path) => isAbsolute(path)
                  ? normalize(path)
                  : join(collectionDirName, path),
            )
            .toList() ??
        [];
  }

  static List<FrostyMod> readFrostyMods(List<String> modPaths) {
    return modPaths.map(_readFrostyMod).toList(growable: false);
  }

  static FrostyMod _readFrostyMod(String modPath) {
    final modFile = File(modPath);
    if (!modFile.existsSync()) {
      throw ModReadException('Frosty Mod file does not exist: $modPath');
    }

    final modExtension = extension(modPath).toLowerCase();
    if (modExtension != '.fbmod' && modExtension != '.fbcollection') {
      throw ModReadException('Unsupported Frosty Mod file: $modPath');
    }

    try {
      final frostyMod = switch (modExtension) {
        '.fbmod' => ModReader(modFile.openSync(), modPath).readMod(),
        '.fbcollection' => FrostyCollectionReader(
          modFile.openSync(),
          modPath,
        ).readMod(),
        _ => null,
      };
      if (frostyMod == null) {
        throw ModReadException('Failed to parse Frosty Mod file: $modPath');
      }

      return frostyMod;
    } on ModReadException {
      rethrow;
    } on Object catch (error) {
      throw ModReadException(
        'Failed to parse Frosty Mod file $modPath: $error',
      );
    }
  }
}
