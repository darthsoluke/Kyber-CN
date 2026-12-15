import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/main.dart';
import 'package:uuid/uuid.dart';

class CollectionEditorCubit extends Cubit<CollectionEditorState> {
  CollectionEditorCubit({
    ModCollectionMetaData? initialCollection,
    bool editing = false,
  }) : super(
         CollectionEditorState(
           selectedCollection: initialCollection?.copyWith(
             mods: List<CollectionMod>.from(initialCollection.mods),
           ),
           editing: editing,
         ),
       );

  void selectCollection(ModCollectionMetaData? collection) {
    emit(
      CollectionEditorState(
        selectedCollection: collection?.copyWith(
          mods: List<CollectionMod>.from(collection.mods),
        ),
      ),
    );
  }

  void createCollection({List<FrostyMod>? initialMods}) {
    emit(
      CollectionEditorState(
        editing: true,
        selectedCollection: ModCollectionMetaData(
          localId: const Uuid().v4(),
          title: 'New Collection',
          mods: [],
        ),
      ),
    );

    if (initialMods != null) {
      initialMods.forEach(addMod);
    }
  }

  bool containsMod(FrostyMod mod) {
    final collection = state.selectedCollection;
    if (collection == null) {
      return false;
    }

    return collection.mods.any(
      (c) => c.filename?.isNotEmpty == true
          ? modPathKey(c.filename!) == modPathKey(mod.filename)
          : c.name == mod.details.name && c.version == mod.details.version,
    );
  }

  void removeDeletedMod(FrostyMod mod, List<FrostyMod> available) {
    final collection = state.selectedCollection;
    if (isClosed || collection == null) return;
    final count = collection.mods.length;
    collection.mods.removeWhere((item) => item.references(mod, available));
    if (collection.mods.length == count) return;
    emit(
      CollectionEditorState(
        selectedCollection: collection,
        editing: state.editing,
      ),
    );
  }

  void changeCosmeticOnly({required bool enabled}) {
    final collection = state.selectedCollection;
    if (collection == null) {
      return;
    }

    collection.isCosmetic = enabled;
    emit(
      CollectionEditorState(
        selectedCollection: collection,
        editing: state.editing,
      ),
    );
  }

  void changeTitle(String title) {
    final collection = state.selectedCollection;
    if (collection == null || !state.editing) {
      return;
    }

    collection.title = title;
    emit(CollectionEditorState(selectedCollection: collection, editing: true));
  }

  void changeIcon(Uint8List? icon) {
    final collection = state.selectedCollection;
    if (collection == null || !state.editing) {
      return;
    }

    collection.icon = icon;
    emit(CollectionEditorState(selectedCollection: collection, editing: true));
  }

  Future<void> addMod(
    FrostyMod mod, {
    bool force = false,
    bool save = false,
  }) async {
    final collection = state.selectedCollection;
    if (collection == null || (!state.editing && !force)) return;
    if (containsMod(mod)) return;
    collection.mods.add(mod.toCollectionMod());
    if (save) {
      await saveCollection();
    } else {
      emit(
        CollectionEditorState(
          selectedCollection: collection,
          editing: state.editing,
        ),
      );
    }
  }

  void moveMod(int oldIndex, int newIndex) {
    final collection = state.selectedCollection;
    if (collection == null || !state.editing) {
      return;
    }

    if (newIndex == oldIndex) return;
    if (newIndex > oldIndex) {
      newIndex -= 1;
    }

    final mod = collection.mods.removeAt(oldIndex);
    collection.mods.insert(newIndex, mod);
    emit(CollectionEditorState(selectedCollection: collection, editing: true));
  }

  Future<void> removeMod(int index) async {
    final collection = state.selectedCollection;
    if (collection == null || !state.editing) {
      return;
    }

    collection.mods.removeAt(index);
    emit(CollectionEditorState(selectedCollection: collection, editing: true));
  }

  void clearCollection() {
    emit(CollectionEditorState());
  }

  void editCollection() {
    emit(
      CollectionEditorState(
        selectedCollection: state.selectedCollection,
        editing: true,
      ),
    );
  }

  void cancelEdit() {
    final id = state.selectedCollection?.localId;
    selectCollection(id == null ? null : collectionBox.get(id));
  }

  bool hasUnsavedChanges() {
    if (!state.editing) {
      return false;
    }

    final collection = state.selectedCollection;
    if (collection == null) return false;
    final savedCollection = collectionBox.get(collection.localId);
    return collection.title != savedCollection?.title ||
        collection.description != savedCollection?.description ||
        collection.isCosmetic != savedCollection?.isCosmetic ||
        !const ListEquality<int>().equals(
          collection.icon,
          savedCollection?.icon,
        ) ||
        !const ListEquality<CollectionMod>().equals(
          collection.mods,
          savedCollection?.mods,
        );
  }

  Future<void> saveCollection() async {
    final collection = state.selectedCollection;
    if (collection == null) {
      return;
    }

    await collectionBox.put(
      collection.localId,
      collection.copyWith(mods: List.of(collection.mods)),
    );
    if (!isClosed) emit(CollectionEditorState(selectedCollection: collection));
  }
}

class CollectionEditorState {
  CollectionEditorState({this.selectedCollection, this.editing = false});

  final ModCollectionMetaData? selectedCollection;
  final bool editing;
}
