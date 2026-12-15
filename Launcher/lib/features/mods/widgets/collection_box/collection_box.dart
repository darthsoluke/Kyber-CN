import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/material.dart' as mt;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/maxima/helper/maxima_helper.dart';
import 'package:kyber_launcher/features/mod_browser/dialogs/export_collection_dialog.dart';
import 'package:kyber_launcher/features/mod_collections/dialogs/delete_collection_dialog.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/features/mods/dialogs/collection_export_dialog.dart';
import 'package:kyber_launcher/features/mods/dialogs/image_crop_dialog.dart';
import 'package:kyber_launcher/features/mods/providers/collection_editor_cubit.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/mods/widgets/collection_list/collection_icon.dart';
import 'package:kyber_launcher/features/plugin_manager/services/plugin_manager.dart';
import 'package:kyber_launcher/gen/assets.gen.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:kyber_launcher/shared/ui/buttons/custom_icon_button.dart';
import 'package:kyber_launcher/shared/ui/cards/kyber_container.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:kyber_launcher/shared/ui/elements/dropdown/kyber_dropdown_button.dart';
import 'package:kyber_launcher/shared/ui/elements/kyber_input.dart';
import 'package:kyber_launcher/shared/ui/elements/kyber_tooltip.dart';
import 'package:kyber_launcher/shared/ui/utils/background_blur.dart';
import 'package:kyber_launcher/shared/ui/utils/button_builder.dart';
import 'package:path/path.dart' hide Context, context;
import 'package:uuid/uuid.dart';

class CollectionBox extends StatefulWidget {
  const CollectionBox({super.key});

  @override
  State<CollectionBox> createState() => _CollectionBoxState();
}

class _CollectionBoxState extends State<CollectionBox> {
  int? dragIndex;
  int pageIndex = 0;

  @override
  void initState() {
    super.initState();
  }

  void pickIcon() async {
    final currentCollection = context
        .read<CollectionEditorCubit>()
        .state
        .selectedCollection!;
    if (currentCollection.icon != null) {
      context.read<CollectionEditorCubit>().changeIcon(null);
      return;
    }

    final result = await FilePicker.platform.pickFiles(
      allowedExtensions: ['png', 'jpg', 'jpeg', 'webp', 'gif'],
      dialogTitle: 'Select Collection Icon',
      type: FileType.custom,
    );

    if (result == null || result.files.isEmpty) {
      return;
    }

    final file = File(result.files.first.path!);
    final bytes = await file.readAsBytes();
    final imageCropResult = switch (extension(file.path)) {
      '.gif' => bytes,
      _ => await showKyberDialog<Uint8List?>(
        context: context,
        builder: (context) => ImageCropDialog(
          imageData: bytes,
        ),
      ),
    };

    if (imageCropResult == null) {
      return;
    }

    context.read<CollectionEditorCubit>().changeIcon(imageCropResult);
  }

  @override
  Widget build(BuildContext context) {
    final collection = context
        .watch<CollectionEditorCubit>()
        .state
        .selectedCollection!;
    final localMods = collection.getLocalMods();
    const largeFile = 1024 * 1024 * 1024;
    final multipleLargeMods =
        localMods.where((mod) => (mod?.size ?? 0) > largeFile).take(2).length ==
        2;
    return KyberCard(
      padding: EdgeInsets.zero,
      child: Stack(
        children: [
          BlocBuilder<CollectionEditorCubit, CollectionEditorState>(
            builder: (context, state) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: 61,
                    child: Padding(
                      padding: const EdgeInsets.all(13),
                      child: Row(
                        children: [
                          Expanded(
                            child: KyberStatusText(
                              context.l10n.text(
                                state.editing
                                    ? 'motion.edit'
                                    : 'mods.collections.title',
                              ),
                              style: const TextStyle(
                                fontFamily: FontFamily.battlefrontUI,
                                fontSize: 20,
                                color: kWhiteColor,
                              ),
                            ),
                          ),
                          if (!state.editing)
                            KyberIconButton(
                              onPressed: () => context
                                  .read<CollectionEditorCubit>()
                                  .clearCollection(),
                              iconData: mt.Icons.close,
                            ),
                        ],
                      ),
                    ),
                  ),
                  const CardSection(),
                  Padding(
                    padding: const EdgeInsets.all(15),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            SizedBox(
                              height: 45,
                              width: 45,
                              child: ClipRRect(
                                borderRadius: .circular(
                                  kDefaultInnerBorderRadius,
                                ),
                                child: Stack(
                                  children: [
                                    CollectionIcon(
                                      key: ValueKey(
                                        collection.mods.length + pageIndex,
                                      ),
                                      collection: state.selectedCollection!,
                                    ),
                                    if (state.editing)
                                      Positioned.fill(
                                        child: ColoredBox(
                                          color: Colors.black.withOpacity(.5),
                                          child: CustomIconButton(
                                            onPressed: () => pickIcon(),
                                            iconData:
                                                state
                                                        .selectedCollection
                                                        ?.icon !=
                                                    null
                                                ? mt.Icons.delete
                                                : mt.Icons.edit,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (!state.editing) ...[
                                    Text(
                                      collection.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontFamily: FontFamily.battlefrontUI,
                                        fontSize: 19,
                                        height: 1,
                                      ),
                                    ),
                                    Text(
                                      context.l10n.text(
                                        'motion.count',
                                        params: {
                                          'count': collection.mods.length,
                                        },
                                      ),
                                      style: const TextStyle(
                                        fontFamily: FontFamily.battlefrontUI,
                                        fontSize: 15,
                                        color: kWhiteColor,
                                      ),
                                    ),
                                  ],
                                  if (state.editing)
                                    SizedBox(
                                      width: 250,
                                      child: KyberInput(
                                        initialValue: collection.title,
                                        placeholder: context.l10n.text(
                                          'motion.name',
                                        ),
                                        onFieldSubmitted: (_) => context
                                            .read<CollectionEditorCubit>()
                                            .saveCollection(),
                                        onChanged: context
                                            .read<CollectionEditorCubit>()
                                            .changeTitle,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 15),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            if (!state.editing)
                              KyberButton(
                                text: context.l10n.text('common.play'),
                                icon: const Icon(mt.Icons.play_arrow_rounded),
                                onPressed: () => MaximaHelper.requestGameLaunch(
                                  context,
                                  modCollection: collection,
                                ),
                              ),
                            if (state.editing)
                              KyberButton(
                                tone: KyberButtonTone.primary,
                                text: context.l10n.text('common.save'),
                                icon: const Icon(mt.Icons.save),
                                onPressed: () => context
                                    .read<CollectionEditorCubit>()
                                    .saveCollection(),
                              ),
                            KyberButton(
                              text: context.l10n.text(
                                state.editing ? 'common.cancel' : 'motion.edit',
                              ),
                              onPressed: state.editing
                                  ? context
                                        .read<CollectionEditorCubit>()
                                        .cancelEdit
                                  : context
                                        .read<CollectionEditorCubit>()
                                        .editCollection,
                            ),
                            if (!state.editing)
                              SizedBox(
                                width: 156,
                                child: KyberDropdownSelector(
                                  items: [
                                    if (sl.get<PluginManager>().bsmPlugin !=
                                        null)
                                      DropdownOption(
                                        label: 'BETTER SABERS (PLUGIN)',
                                        icon: Assets.icons.laserSword.svg(
                                          width: 15,
                                          height: 15,
                                        ),
                                        onClick: () async {
                                          final result = await sl
                                              .get<PluginManager>()
                                              .bsmPlugin!
                                              .generateFile(
                                                ModService.getBasePath(),
                                                collection.getModPaths(),
                                                collection.title,
                                              );

                                          if (result.isEmpty) {
                                            return;
                                          }

                                          NotificationService.showNotification(
                                            message: 'Reloading mods',
                                            severity: InfoBarSeverity.info,
                                          );

                                          final newPath = join(
                                            ModService.getBasePath(),
                                            basename(result),
                                          );
                                          if (!equals(result, newPath)) {
                                            await File(result).copy(newPath);
                                          }
                                          await sl.get<ModService>().refresh();

                                          final mod = sl
                                              .get<ModService>()
                                              .hiddenMods
                                              .firstWhere(
                                                (e) =>
                                                    e.filename ==
                                                    basename(result),
                                              );
                                          if (!context.mounted) return;
                                          final editor = context
                                              .read<CollectionEditorCubit>();
                                          if (editor.state.selectedCollection !=
                                              collection)
                                            return;
                                          collection.mods.removeWhere(
                                            (e) =>
                                                e.filename?.contains('.bsm.') ==
                                                true,
                                          );
                                          await editor.addMod(
                                            mod,
                                            force: true,
                                            save: true,
                                          );

                                          NotificationService.showNotification(
                                            message: 'Generated BetterSabers',
                                            severity: InfoBarSeverity.success,
                                          );
                                        },
                                      ),
                                    DropdownOption(
                                      label: context.l10n.text(
                                        'motion.exportPack',
                                      ),
                                      icon: const Icon(
                                        mt.Icons.archive_outlined,
                                      ),
                                      onClick: () async {
                                        await showKyberDialog(
                                          context: context,
                                          builder: (context) =>
                                              CollectionExportDialog(
                                                collection: collection,
                                              ),
                                        );
                                      },
                                    ),
                                    DropdownOption(
                                      label: context.l10n.text(
                                        'motion.exportList',
                                      ),
                                      icon: Icon(mt.Icons.upload),
                                      onClick: () async {
                                        await showKyberDialog(
                                          context: context,
                                          builder: (context) =>
                                              ExportCollectionDialog(
                                                collection: collection,
                                              ),
                                        );
                                      },
                                    ),
                                    DropdownOption(
                                      label: context.l10n.text(
                                        'motion.duplicate',
                                      ),
                                      icon: Icon(FluentIcons.copy),
                                      onClick: () {
                                        final currentCollection = context
                                            .read<CollectionEditorCubit>()
                                            .state
                                            .selectedCollection!;
                                        final newCollection = currentCollection
                                            .copyWith(
                                              localId: const Uuid().v4(),
                                              title:
                                                  '${currentCollection.title} (Copy)',
                                            );

                                        context.read<CollectionEditorCubit>()
                                          ..selectCollection(newCollection)
                                          ..editCollection();
                                      },
                                    ),
                                    DropdownOption(
                                      label: context.l10n.text('motion.delete'),
                                      icon: Icon(
                                        FluentIcons.delete,
                                        color: Colors.red,
                                      ),
                                      baseColor: Colors.red,
                                      onClick: () async {
                                        final result = await showKyberDialog(
                                          context: context,
                                          builder: (context) =>
                                              DeleteCollectionDialog(
                                                collection: collection,
                                              ),
                                        );
                                        if (result == true) {
                                          context
                                              .read<CollectionEditorCubit>()
                                              .clearCollection();
                                        }
                                      },
                                    ),
                                  ],
                                  placeholder: context.l10n.text(
                                    'motion.options',
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const CardSection(),
                  Expanded(
                    child: ReorderableListView.builder(
                      buildDefaultDragHandles: state.editing,
                      onReorderStart: (index) {
                        setState(() {
                          dragIndex = index;
                        });
                      },
                      onReorderEnd: (index) {
                        setState(() {
                          dragIndex = null;
                        });
                      },
                      itemExtent: 42,
                      proxyDecorator: (child, index, animation) {
                        return child;
                      },
                      itemBuilder: (context, index) {
                        final collectionMod = collection.mods.elementAt(index);
                        final mod = localMods[index];
                        final isBigMod = (mod?.size ?? 0) > largeFile;
                        return BackgroundBlur(
                          key: ValueKey(index),
                          child: ButtonBuilder(
                            onClick: () {},
                            hoverEffectOnly: true,
                            builder: (context, hovered) {
                              final borderSide = BorderSide(
                                color: hovered ? kActiveColor : decoColor,
                                width: 1.25,
                              );
                              final child = ReorderableDragStartListener(
                                enabled: state.editing,
                                index: index,
                                child: Container(
                                  alignment: Alignment.centerLeft,
                                  decoration: BoxDecoration(
                                    border: Border(
                                      top: borderSide,
                                      bottom: borderSide,
                                    ),
                                  ),
                                  child: Padding(
                                    padding: EdgeInsets.zero.copyWith(
                                      right: 25,
                                    ),
                                    child: Row(
                                      children: [
                                        SizedBox(
                                          height: 42,
                                          width: 42,
                                          child: Stack(
                                            children: [
                                              if (mod?.icon != null)
                                                Image.memory(
                                                  mod!.icon!,
                                                  width: 42,
                                                  height: 42,
                                                ),
                                              if (mod?.icon == null &&
                                                  (!hovered && state.editing ||
                                                      !state.editing))
                                                const SizedBox(
                                                  width: 42,
                                                  height: 42,
                                                  child: Icon(
                                                    mt.Icons.layers_outlined,
                                                    color: kWhiteColor1,
                                                  ),
                                                ),
                                              if ((!state.editing &&
                                                      mod == null) &&
                                                  (!hovered && state.editing ||
                                                      !state.editing))
                                                Positioned.fill(
                                                  child: ColoredBox(
                                                    color: Colors.black
                                                        .withOpacity(.5),
                                                    child: Icon(
                                                      FluentIcons.error_badge,
                                                      color: Colors.red,
                                                    ),
                                                  ),
                                                ),
                                              if ((isBigMod &&
                                                      multipleLargeMods) &&
                                                  (!hovered && state.editing ||
                                                      !state.editing))
                                                Positioned.fill(
                                                  child: ColoredBox(
                                                    color: Colors.black
                                                        .withOpacity(.5),
                                                    child: KyberTooltip(
                                                      message:
                                                          "Using multiple large or complex mods isn't recommended, as they often conflict with each other.",
                                                      child: Icon(
                                                        FluentIcons.warning,
                                                        color: Colors.yellow,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              if (state.editing && hovered)
                                                Positioned.fill(
                                                  child: Container(
                                                    height: 42,
                                                    width: 42,
                                                    color: Colors.black
                                                        .withOpacity(.5),
                                                    padding:
                                                        const EdgeInsets.all(5),
                                                    child: CustomIconButton(
                                                      iconData:
                                                          FluentIcons.delete,
                                                      size: 18,
                                                      onPressed: () {
                                                        context
                                                            .read<
                                                              CollectionEditorCubit
                                                            >()
                                                            .removeMod(index);
                                                      },
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: AnimatedDefaultTextStyle(
                                            duration: const Duration(
                                              milliseconds: 200,
                                            ),
                                            style: TextStyle(
                                              color: hovered
                                                  ? kActiveColor
                                                  : kWhiteColor,
                                            ),
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                Text(
                                                  mod?.details.name ??
                                                      collectionMod.name,
                                                  style: const TextStyle(
                                                    fontFamily: FontFamily
                                                        .battlefrontUI,
                                                    fontSize: 17,
                                                    height: 1,
                                                  ),
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                                Text(
                                                  mod?.details.version ??
                                                      collectionMod.version,
                                                  style: const TextStyle(
                                                    fontFamily: FontFamily
                                                        .battlefrontUI,
                                                    fontSize: 14,
                                                    color: kButtonBorder,
                                                    height: 1,
                                                  ),
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                              return child;
                            },
                          ),
                        );
                      },
                      itemCount: collection.mods.length,
                      onReorder: (oldIndex, newIndex) => context
                          .read<CollectionEditorCubit>()
                          .moveMod(oldIndex, newIndex),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
