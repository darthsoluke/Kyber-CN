import 'dart:io';

import 'package:kyber_collection/kyber_collection.dart';
import 'package:mason_logger/mason_logger.dart';

class CollectionHelper {
  final _logger = Logger();

  Future<List<String>> getCollectionList() async {
    final collectionDir = FileHelper.getCollectionDirectory();
    if (!collectionDir.existsSync()) {
      return [];
    }

    return collectionDir.listSync().map((e) => e.path).toList();
  }

  List<String> getModsList(
    ModCollectionMetaData metaData, {
    bool listFrostyCollectionMods = true,
    String? modDirectory,
  }) {
    final paths = List<String>.empty(growable: true);
    for (final mod in metaData.mods) {
      if (!mod.isCollection) {
        paths.add(mod.filename!);
      } else {
        if (listFrostyCollectionMods) {
          for (final collectionMod in mod.mods!) {
            paths.add(collectionMod);
          }
        } else {
          paths.add(mod.filename!);
        }
      }
    }

    return paths;
  }

  String getModsDirectory() {
    return FileHelper.getCollectionDirectory().path;
  }

  Future<void> useCollection(File collectionFile) async {
    if (!collectionFile.existsSync()) {
      throw Exception('Collection file not found');
    }

    final metaData = await ModCollection.readCollection(collectionFile);
    _logger.info(
      'Loading Mod Collection "${metaData.title}" with ${metaData.mods.length} mods',
    );

    final hasModData = await ModCollection.hasFileData(collectionFile);
    if (!hasModData) {
      throw StateError(
        'Collection "${metaData.title}" does not contain Mod files. '
        'Download the required Mods before using this collection.',
      );
    }

    final started = DateTime.now();
    _logger.info('Extracting Collection');
    await ModCollection.extractCollection(collectionFile);
    _logger.info(
      'Extracting done. '
      '(Took ${DateTime.now().difference(started).inMilliseconds}ms)',
    );
  }
}
