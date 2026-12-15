import 'package:fixnum/fixnum.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/mods/constants/categories.dart';
import 'package:kyber_launcher/features/mods/extensions/frosty_collection_extension.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/main.dart';
import 'package:path/path.dart' as p;

String modPathKey(String path) {
  if (p.isAbsolute(path)) {
    path = p.relative(path, from: ModService.getBasePath());
  }
  return p.posix.normalize(path.replaceAll(r'\', '/')).toLowerCase();
}

class LocalModIndex {
  LocalModIndex(Iterable<FrostyMod> mods) {
    for (final mod in mods) {
      _paths.update(modPathKey(mod.filename), (_) => null, ifAbsent: () => mod);
      _names.update(
        (mod.details.name, mod.details.version),
        (_) => null,
        ifAbsent: () => mod,
      );
    }
  }

  // Duplicate identities stay ambiguous until a collection specifies an exact path.
  final _paths = <String, FrostyMod?>{};
  final _names = <(String, String), FrostyMod?>{};
  FrostyMod? atPath(String path) => _paths[modPathKey(path)];
  FrostyMod? resolve(CollectionMod mod) {
    final path = mod.filename;
    return path == null || path.isEmpty
        ? _names[(mod.name, mod.version)]
        : atPath(path);
  }
}

extension LocalModReference on CollectionMod {
  bool references(FrostyMod mod, Iterable<FrostyMod> available) {
    final path = filename;
    if (path == null || path.isEmpty) return resolveLocal(available) == mod;
    return modPathKey(path) == modPathKey(mod.filename);
  }

  FrostyMod? resolveLocal(Iterable<FrostyMod> available) {
    final path = filename;
    if (path != null && path.isNotEmpty) {
      final key = modPathKey(path);
      return available.where((m) => modPathKey(m.filename) == key).singleOrNull;
    }
    return available
        .where((m) => m.details.name == name && m.details.version == version)
        .singleOrNull;
  }
}

extension LocalMods on ModCollectionMetaData {
  List<String> getModPaths({bool excludeCollectionMods = false}) {
    if (localId == 'no-mods') {
      return [];
    }

    final paths = <String>[];
    for (final mod in getLocalMods().whereType<FrostyMod>()) {
      if (!mod.isCollection || excludeCollectionMods) {
        paths.add(mod.filename);
      } else {
        paths.addAll(mod.getMods()!);
      }
    }

    return paths;
  }

  bool containsMod(FrostyMod mod) {
    if (localId == 'no-mods') {
      return true;
    }

    final key = modPathKey(mod.filename);
    return getModPaths().any((path) => modPathKey(path) == key);
  }

  ModData getInterfaceData() {
    final basePath = ModService.getBasePath();
    final mods = getModPaths();
    final frostyMods = getLocalMods(onlyGameplay: true)
        .whereType<FrostyMod>()
        .map((e) {
          return ServerMod(
            name: e.details.name,
            version: e.details.version,
            link: e.details.link,
            fileSize: Int64(e.size),
          );
        });

    return ModData(
      basePath: basePath,
      modPaths: mods,
      mods: frostyMods,
    );
  }

  bool containsGameplayMods() {
    return getLocalMods(onlyGameplay: true).isNotEmpty;
  }

  List<FrostyMod?> getLocalMods({
    bool onlyGameplay = false,
    bool expandCollections = false,
    bool expandGameplayCollections = true,
    LocalModIndex? index,
  }) {
    final library =
        index ??
        LocalModIndex([
          ...sl.get<ModService>().mods,
          ...sl.get<ModService>().hiddenMods,
        ]);
    final mods = [for (final mod in this.mods) library.resolve(mod)];

    if (expandCollections) {
      for (final collection in List<FrostyMod?>.from(
        mods.where(
          (e) =>
              (e?.isCollection ?? false) &&
              (expandGameplayCollections ||
                  !kRequiredCategories.contains(
                    e?.details.category.toLowerCase(),
                  )),
        ),
      )) {
        final modPaths = collection?.getMods();
        final collectionMods = modPaths?.map(library.atPath).toList();
        if (collectionMods != null) {
          final collectionIndex = mods.indexOf(collection);
          mods.insertAll(collectionIndex, collectionMods);
        }
      }
    }

    if (onlyGameplay) {
      return mods
          .where(
            (e) =>
                kRequiredCategories.contains(e?.details.category.toLowerCase()),
          )
          .toList();
    }

    return mods;
  }
}

class ModCollectionCubit extends Cubit<ModCollectionState> {
  ModCollectionCubit()
    : super(
        ModCollectionState(
          selectedIndex: collectionBox.isEmpty ? null : 0,
        ),
      );

  void setSelectedIndex(int? index, [ModCollectionPageState? state]) =>
      emit(ModCollectionState(selectedIndex: index, pageState: state));

  void edit() => emit(
    ModCollectionState(
      selectedIndex: state.selectedIndex,
      pageState: ModCollectionPageState.edit,
    ),
  );

  void create() =>
      emit(ModCollectionState(pageState: ModCollectionPageState.create));

  void clearPageState([bool delete = false]) {
    emit(
      ModCollectionState(
        selectedIndex: collectionBox.isEmpty
            ? null
            : delete
            ? 0
            : state.selectedIndex,
      ),
    );
  }

  void clearSelectedIndex() => emit(ModCollectionState());

  ModCollectionMetaData? getCollection() => state.selectedIndex != null
      ? collectionBox.getAt(state.selectedIndex!)
      : null;
}

class ModCollectionState {
  ModCollectionState({this.selectedIndex, this.pageState});

  ModCollectionPageState? pageState;
  int? selectedIndex;
}

enum ModCollectionPageState {
  edit,
  create,
}
