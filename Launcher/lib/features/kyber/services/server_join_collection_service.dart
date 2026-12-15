import 'dart:io';

import 'package:collection/collection.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/features/mods/constants/categories.dart';
import 'package:kyber_launcher/features/mods/extensions/frosty_collection_extension.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:path/path.dart' as p;

typedef ManifestModReader = FrostyMod Function(DirectModSyncEntry entry);

class ServerJoinBundle {
  const ServerJoinBundle({
    required this.collection,
    required this.launchMods,
    required this.modData,
  });

  final ModCollectionMetaData collection;
  final List<FrostyMod> launchMods;
  final ModData modData;
}

class ServerJoinCollectionService {
  ServerJoinCollectionService({
    ModService? mods,
    ManifestModReader? manifestModReader,
  }) : _mods = mods ?? sl.get<ModService>(),
       _manifestModReader = manifestModReader ?? _readManifestMod;

  final ModService _mods;
  final ManifestModReader _manifestModReader;

  ModCollectionMetaData build({
    required Server server,
    ModCollectionMetaData? selectedCollection,
    DirectModSyncManifest? modSyncManifest,
  }) => _buildCollection(
    server: server,
    selectedCollection: selectedCollection,
    modSyncManifest: modSyncManifest,
  );

  ModCollectionMetaData ownLoadout({
    required Server server,
    required ModCollectionMetaData? host,
    required ModCollectionMetaData personal,
  }) {
    final roots = host == null
        ? server.mods.map(_findRequiredRoot).toList()
        : _resolveCollectionLocalMods(
            host,
            expandCollections: false,
          ).where(_isGameplayMod).toList();
    if (roots.length != server.mods.length ||
        !Iterable<int>.generate(
          roots.length,
        ).every((i) => _sameIdentity(roots[i], server.mods[i]))) {
      throw StateError('Room mod loadout changed');
    }
    final cosmetics = _resolveCollectionLocalMods(
      personal,
      expandCollections: true,
    ).where((mod) => !_isGameplayMod(mod));
    return ModCollectionMetaData(
      localId: server.id,
      title: server.name,
      mods: [
        for (final mod in _deduplicateMods([...roots, ...cosmetics]))
          mod.toCollectionMod(),
      ],
    );
  }

  ServerJoinBundle buildBundle({
    required Server server,
    ModCollectionMetaData? selectedCollection,
    DirectModSyncManifest? modSyncManifest,
  }) {
    if (modSyncManifest == null) {
      final collection = _buildCollection(
        server: server,
        selectedCollection: selectedCollection,
        modSyncManifest: null,
      );
      final rootMods = _resolveCollectionLocalMods(
        collection,
        expandCollections: false,
      );
      final launchMods = _resolveCollectionLocalMods(
        collection,
        expandCollections: true,
      );
      return ServerJoinBundle(
        collection: collection,
        launchMods: launchMods,
        modData: ModData(
          basePath: ModService.getBasePath(),
          modPaths: launchMods.map((mod) => mod.filename),
          mods: rootMods.where(_isGameplayMod).map(_toServerMod),
          explodedMods: launchMods
              .where((mod) => !mod.isCollection && _isGameplayMod(mod))
              .map(_toServerMod),
        ),
      );
    }

    final exactMods = <FrostyMod>[
      for (final serverMod in server.mods)
        ..._resolveManifestRequiredFrostyMods(serverMod, modSyncManifest),
      if (selectedCollection != null)
        ..._resolveCosmeticLocalMods(selectedCollection),
    ];
    final launchMods = _deduplicateMods(exactMods);
    final collection = ModCollectionMetaData(
      localId: server.id,
      title: server.name,
      mods: launchMods.map((m) => m.toCollectionMod()).toList(),
    );
    final explodedMods = launchMods
        .where((mod) {
          final category = mod.details.category.trim().toLowerCase();
          return !mod.isCollection && kRequiredCategories.contains(category);
        })
        .map(_toServerMod)
        .toList(growable: false);

    return ServerJoinBundle(
      collection: collection,
      launchMods: launchMods,
      modData: ModData(
        basePath: ModService.getBasePath(),
        modPaths: launchMods.map((mod) => mod.filename),
        mods: server.mods,
        explodedMods: explodedMods,
      ),
    );
  }

  ModCollectionMetaData _buildCollection({
    required Server server,
    required ModCollectionMetaData? selectedCollection,
    required DirectModSyncManifest? modSyncManifest,
  }) {
    final requiredMods = _resolveRequiredMods(
      server,
      modSyncManifest: modSyncManifest,
    );

    return ModCollectionMetaData(
      title: server.name,
      mods: [
        if (modSyncManifest != null ||
            selectedCollection == null ||
            !_resolveCollectionLocalMods(
              selectedCollection,
              expandCollections: false,
            ).any(_isGameplayMod))
          ...requiredMods,
        if (selectedCollection != null)
          if (modSyncManifest == null)
            ...selectedCollection.mods
          else
            ..._resolveCosmeticMods(selectedCollection),
      ],
      localId: server.id,
    );
  }

  Iterable<CollectionMod> _resolveRequiredMods(
    Server server, {
    required DirectModSyncManifest? modSyncManifest,
  }) sync* {
    for (final serverMod in server.mods) {
      if (modSyncManifest != null) {
        yield* _resolveManifestRequiredMod(serverMod, modSyncManifest);
        continue;
      }

      final localMod = _findRequiredRoot(serverMod);

      if (!localMod.isCollection) {
        yield localMod.toCollectionMod();
        continue;
      }

      final dependencies = [..._mods.mods, ..._mods.hiddenMods];
      final collectionMods = localMod.getMods()!.map((filename) {
        final normalizedPath = _normalizeRelativePath(filename);
        return dependencies
            .firstWhereOrNull(
              (mod) => _normalizedModPath(mod) == normalizedPath,
            )
            ?.toCollectionMod();
      });
      if (collectionMods.contains(null)) {
        throw Exception(
          '"${localMod.details.name}" is corrupted. Please reinstall it',
        );
      }

      yield* collectionMods.whereType<CollectionMod>();
    }
  }

  Iterable<CollectionMod> _resolveManifestRequiredMod(
    ServerMod serverMod,
    DirectModSyncManifest manifest,
  ) => _resolveManifestRequiredFrostyMods(
    serverMod,
    manifest,
  ).map((mod) => mod.toCollectionMod());

  Iterable<FrostyMod> _resolveManifestRequiredFrostyMods(
    ServerMod serverMod,
    DirectModSyncManifest manifest,
  ) sync* {
    final entries = manifest.entriesFor(serverMod);
    if (entries.isEmpty) {
      throw StateError(
        'The verified Mod manifest does not contain the required Mod: '
        '${serverMod.name} ${serverMod.version}',
      );
    }

    final rootEntry = manifest.rootEntryFor(serverMod);
    final rootMod = _manifestModReader(rootEntry);
    if (!_sameIdentity(rootMod, serverMod)) {
      throw StateError(
        'The verified Mod file identity does not match the server request: '
        '${serverMod.name} ${serverMod.version}',
      );
    }

    final dependencyEntries = entries
        .where((entry) => entry.fileRole == DirectModSyncFileRole.dependency)
        .toList(growable: false);
    if (!rootMod.isCollection) {
      if (dependencyEntries.isNotEmpty) {
        throw StateError(
          'A non-collection Mod cannot declare dependency files: '
          '${serverMod.name} ${serverMod.version}',
        );
      }
      yield rootMod;
      return;
    }

    final dependencyByPath = {
      for (final entry in dependencyEntries)
        _normalizeRelativePath(entry.relativePath): entry,
    };
    final declaredPaths = rootMod
        .getMods()!
        .map(_normalizeRelativePath)
        .toList(growable: false);
    if (declaredPaths.length != dependencyByPath.length ||
        declaredPaths.toSet().length != declaredPaths.length ||
        !const SetEquality<String>().equals(
          declaredPaths.toSet(),
          dependencyByPath.keys.toSet(),
        )) {
      throw StateError(
        'The Frosty collection dependency list does not match the verified '
        'manifest: ${serverMod.name} ${serverMod.version}',
      );
    }

    for (final path in declaredPaths) {
      final dependency = _manifestModReader(dependencyByPath[path]!);
      if (dependency.isCollection) {
        throw StateError(
          'Nested Frosty collections are not supported: '
          '${dependency.details.name}',
        );
      }
      yield dependency;
    }
  }

  FrostyMod _findRequiredRoot(ServerMod serverMod) {
    final localMod = _mods.mods
        .where((mod) => _sameIdentity(mod, serverMod))
        .singleOrNull;
    if (localMod == null) {
      throw StateError(
        'Required Mod is missing or ambiguous: '
        '${serverMod.name} ${serverMod.version}',
      );
    }
    return localMod;
  }

  Iterable<CollectionMod> _resolveCosmeticMods(
    ModCollectionMetaData selectedCollection,
  ) => _resolveCosmeticLocalMods(
    selectedCollection,
  ).map((mod) => mod.toCollectionMod());

  Iterable<FrostyMod> _resolveCosmeticLocalMods(
    ModCollectionMetaData selectedCollection,
  ) sync* {
    final seenPaths = <String>{};
    for (final mod
        in selectedCollection
            .getLocalMods(expandCollections: true)
            .whereType<FrostyMod>()) {
      final category = mod.details.category.trim().toLowerCase();
      if (mod.isCollection || kRequiredCategories.contains(category)) {
        continue;
      }
      if (seenPaths.add(_normalizedModPath(mod))) {
        yield mod;
      }
    }
  }

  List<FrostyMod> _deduplicateMods(Iterable<FrostyMod> mods) {
    final seenPaths = <String>{};
    return [
      for (final mod in mods)
        if (seenPaths.add(_normalizedModPath(mod))) mod,
    ];
  }

  List<FrostyMod> _resolveCollectionLocalMods(
    ModCollectionMetaData collection, {
    required bool expandCollections,
  }) {
    final index = LocalModIndex([..._mods.mods, ..._mods.hiddenMods]);
    final resolved = <FrostyMod>[];
    for (final collectionMod in collection.mods) {
      final localMod = index.resolve(collectionMod);
      if (localMod == null) {
        throw StateError(
          'Required Mod is missing or ambiguous: '
          '${collectionMod.name} ${collectionMod.version}',
        );
      }

      if (!expandCollections || !localMod.isCollection) {
        resolved.add(localMod);
        continue;
      }

      for (final dependencyPath in localMod.getMods() ?? const <String>[]) {
        final dependency = index.atPath(dependencyPath);
        if (dependency == null) {
          throw StateError(
            'Frosty collection dependency is missing: $dependencyPath',
          );
        }
        if (dependency.isCollection) {
          throw StateError(
            'Nested Frosty collections are not supported: '
            '${dependency.details.name}',
          );
        }
        resolved.add(dependency);
      }
    }
    return _deduplicateMods(resolved);
  }

  bool _isGameplayMod(FrostyMod mod) {
    return kRequiredCategories.contains(
      mod.details.category.trim().toLowerCase(),
    );
  }

  ServerMod _toServerMod(FrostyMod mod) {
    return ServerMod(
      name: mod.details.name,
      version: mod.details.version,
      link: mod.details.link ?? '',
    );
  }

  String _normalizedModPath(FrostyMod mod) => modPathKey(mod.filename);

  String _normalizeRelativePath(String path) {
    return p.posix.normalize(path.replaceAll(r'\', '/')).toLowerCase();
  }

  static bool _sameIdentity(FrostyMod mod, ServerMod expected) {
    return mod.details.name.trim().toLowerCase() ==
            expected.name.trim().toLowerCase() &&
        mod.details.version.trim().toLowerCase() ==
            expected.version.trim().toLowerCase();
  }

  static FrostyMod _readManifestMod(DirectModSyncEntry entry) {
    final baseDirectory = Directory(ModService.getBasePath());
    if (!baseDirectory.existsSync()) {
      throw StateError('The configured Mod directory does not exist.');
    }

    final canonicalBase = baseDirectory.resolveSymbolicLinksSync();
    final candidate = p.normalize(
      p.joinAll([canonicalBase, ...p.posix.split(entry.loadPath)]),
    );
    final file = File(candidate);
    if (!file.existsSync()) {
      throw StateError(
        'The verified server-hosted Mod file is missing: '
        '${entry.relativePath}',
      );
    }

    final canonicalFile = file.resolveSymbolicLinksSync();
    if (!p.isWithin(canonicalBase, canonicalFile)) {
      throw StateError(
        'The server-hosted Mod path escapes the configured Mod directory: '
        '${entry.relativePath}',
      );
    }

    final handle = File(canonicalFile).openSync();
    try {
      final mod = switch (p.extension(canonicalFile).toLowerCase()) {
        '.fbmod' => ModReader(handle, entry.loadPath).readMod(),
        '.fbcollection' => FrostyCollectionReader(
          handle,
          entry.relativePath,
        ).readMod(),
        _ => null,
      };
      if (mod == null) {
        throw StateError(
          'The verified server-hosted Mod file cannot be parsed: '
          '${entry.relativePath}',
        );
      }
      return mod;
    } finally {
      try {
        handle.closeSync();
      } on FileSystemException {
        // Some Frosty readers may close the handle after parsing.
      }
    }
  }
}
