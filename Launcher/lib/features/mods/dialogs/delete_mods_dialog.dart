import 'package:kyber_launcher/core/services/user_failure.dart';
import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/material.dart' as mt;
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/core/utils/transparent_image.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/features/mods/extensions/frosty_collection_extension.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/main.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:path/path.dart';

class DeleteModsDialog extends StatefulWidget {
  const DeleteModsDialog({
    required this.mods,
    required this.onDeleted,
    super.key,
  });

  final List<FrostyMod> mods;
  final void Function(FrostyMod, List<FrostyMod>) onDeleted;

  @override
  State<DeleteModsDialog> createState() => _DeleteModsDialogState();
}

class _DeleteModsDialogState extends State<DeleteModsDialog> {
  bool deleting = false;
  late final List<FrostyMod> available;
  Map<String, List<ModCollectionMetaData>> affectedCollections = {};
  List<String> undeletableMods = [];

  @override
  void initState() {
    final collections = collectionBox.values;
    final service = sl.get<ModService>();
    available = [...service.mods, ...service.hiddenMods];
    final frostyCollections = available.where((e) => e.isCollection);
    for (final mod in widget.mods) {
      final key = modPathKey(mod.filename);
      if (frostyCollections.any(
        (e) => e.getMods()?.any((path) => modPathKey(path) == key) == true,
      )) {
        undeletableMods.add(mod.filename);
        continue;
      }

      for (final collection in collections) {
        if (collection.mods.any(
          (element) => element.references(mod, available),
        )) {
          if (affectedCollections.containsKey(mod.filename)) {
            affectedCollections[mod.filename]!.add(collection);
          } else {
            affectedCollections[mod.filename] = [collection];
          }
        }
      }
    }
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return KyberContentDialog(
      title: Text(context.l10n.text('common.warning')),
      constraints: const BoxConstraints(maxWidth: 700, maxHeight: 500),
      actions: [
        KyberButton(
          text: context.l10n.text('common.delete'),
          icon: const Icon(mt.Icons.delete_outline),
          onPressed: deleting
              ? null
              : () async {
                  final l10n = context.l10n;
                  setState(() => deleting = true);
                  final base = await Directory(
                    ModService.getBasePath(),
                  ).resolveSymbolicLinks();
                  var removed = 0;
                  for (final mod in widget.mods) {
                    try {
                      if (undeletableMods.contains(mod.filename)) {
                        NotificationService.error(
                          message: l10n.text('mods.inUse'),
                        );
                        continue;
                      }
                      // A collection is a manifest, not ownership of the files it references.
                      final file = File(join(base, mod.filename));
                      if (!isWithin(base, await file.resolveSymbolicLinks())) {
                        throw FileSystemException('Outside mod library');
                      }
                      await file.delete();
                      removed++;
                      widget.onDeleted(mod, available);
                      for (final collection
                          in affectedCollections[mod.filename] ??
                              <ModCollectionMetaData>[]) {
                        collection.mods.removeWhere(
                          (item) => item.references(mod, available),
                        );
                        await collectionBox.put(collection.localId, collection);
                      }
                    } on Object catch (error) {
                      NotificationService.error(
                        message:
                            '${mod.filename}: ${FailureArea.uninstall.describe(error)}',
                      );
                    }
                  }
                  if (removed > 0) {
                    NotificationService.success(
                      message: "${l10n.text('mods.removed')}: $removed",
                    );
                  }
                  await sl.get<ModService>().refresh();
                  if (context.mounted) Navigator.of(context).pop(removed > 0);
                },
        ),
        KyberButton(
          text: context.l10n.text('common.cancel'),
          onPressed: deleting ? null : () => Navigator.of(context).pop(),
        ),
      ],
      content: Column(
        children: [
          Text(
            context.l10n.text('mods.deleteDialog.description'),
            style: const TextStyle(
              fontFamily: FontFamily.battlefrontUI,
              fontSize: 16,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 10),
          Builder(
            builder: (context) {
              const itemHeight = 50;
              final containerHeight =
                  (widget.mods.length > 3 ? 3 : widget.mods.length) *
                  itemHeight;

              return SizedBox(
                height: containerHeight.toDouble() + 70,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: CustomPaint(
                        painter: _CustomPainter(),
                      ),
                    ),
                    Positioned.fill(
                      child: Container(
                        color: Colors.black.withOpacity(.5),
                        margin: const EdgeInsets.symmetric(
                          vertical: 20,
                          horizontal: 13,
                        ),
                        alignment: Alignment.center,
                        child: ListView.builder(
                          padding: const EdgeInsets.all(
                            12,
                          ).copyWith(top: 0, bottom: 0),
                          shrinkWrap: true,
                          itemBuilder: (context, index) {
                            final mod = widget.mods[index];
                            final isUndeletable = undeletableMods.contains(
                              mod.filename,
                            );
                            final isAffected = affectedCollections.containsKey(
                              mod.filename,
                            );
                            final collections =
                                affectedCollections[mod.filename] ?? [];
                            return Container(
                              height: 50,
                              margin: const EdgeInsets.symmetric(vertical: 5),
                              child: Row(
                                children: [
                                  Image.memory(
                                    mod.icon ?? kTransparentImage,
                                    width: 42,
                                    height: 42,
                                  ),
                                  const SizedBox(width: 10),
                                  DefaultTextStyle.merge(
                                    style: const TextStyle(
                                      fontSize: 14,
                                      color: kButtonBorder,
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          mod.details.name,
                                          style: const TextStyle(
                                            fontSize: 20,
                                            color: Colors.white,
                                          ),
                                        ),
                                        if (isUndeletable) ...[
                                          const Text(
                                            'This mod is part of a Frosty Collection and cannot be deleted',
                                          ),
                                        ] else if (isAffected) ...[
                                          Text(
                                            collections
                                                .map((e) => e.title)
                                                .join(', '),
                                          ),
                                        ] else ...[
                                          const Text(
                                            'This mod is not part of any collection',
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                          itemCount: widget.mods.length,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

class _CustomPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final path_0 = Path();
    path_0.moveTo(0, 18);
    path_0.lineTo(size.width, 18);

    path_0.moveTo(0, size.height - 18);
    path_0.lineTo(size.width, size.height - 18);
    // dash border on the left side. 10 pixels long, 4 pixels apart
    for (var i = 0; i < size.height; i += 20) {
      path_0.moveTo(12, i.toDouble());
      path_0.lineTo(12, i.toDouble() + 10);
    }

    for (var i = 0; i < size.height; i += 20) {
      path_0.moveTo(size.width - 12, i.toDouble());
      path_0.lineTo(size.width - 12, i.toDouble() + 10);
    }

    final paint_0 = Paint()
      ..color = kGrayColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    canvas.drawPath(path_0, paint_0);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
