import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/features/mods/extensions/frosty_collection_extension.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:kyber_launcher/gen/rust/api/archive.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:path/path.dart' as p;

class CollectionExportDialog extends StatefulWidget {
  const CollectionExportDialog({
    required this.collection,
    super.key,
  });

  final ModCollectionMetaData collection;

  @override
  State<CollectionExportDialog> createState() => _CollectionExportDialogState();
}

class _CollectionExportDialogState extends State<CollectionExportDialog> {
  bool exporting = false;
  int current = 0;
  int total = 0;

  Future<void> _export() async {
    if (exporting) return;
    final l10n = context.l10n;
    setState(() {
      exporting = true;
      current = total = 0;
    });
    Directory? stage;
    try {
      final target = await FilePicker.platform.saveFile(
        allowedExtensions: ['tar'],
        dialogTitle: l10n.text('motion.exportPack'),
        type: FileType.custom,
      );
      if (target == null || !mounted) return;
      final base = await ModService.getBasePathAsDir().resolveSymbolicLinks();
      final files = <String, String>{};
      Future<void> include(String path) async {
        final file = File(p.join(base, path));
        final resolved = await file.resolveSymbolicLinks();
        if (!p.isWithin(base, resolved)) throw const FormatException();
        final key = p.basename(resolved).toLowerCase();
        // The tar writer stores basenames. Never silently overwrite a sibling.
        if (files.putIfAbsent(key, () => resolved) != resolved) {
          throw const FormatException('Duplicate archive filename');
        }
      }

      for (final mod in widget.collection.getLocalMods()) {
        if (mod == null) throw const FormatException('Missing mod');
        await include(mod.filename);
        if (mod.isCollection) {
          for (final path in mod.getMods()!) {
            await include(path);
          }
        }
      }
      if (!mounted) return;
      final destination = File(target);
      if (files.values.any(
        (path) => p.equals(path, destination.absolute.path),
      )) {
        throw const FormatException('Cannot overwrite a source mod');
      }
      stage = await destination.parent.createTemp('.kyber-export-');
      final metadata = File(p.join(stage.path, 'collection.kbcollection'));
      await ModCollection.writeCollection(
        metadata,
        metaData: widget.collection,
      );
      final archive = File(p.join(stage.path, 'collection.tar'));
      final paths = [...files.values, metadata.path];
      await for (final progress in compressTar(
        filePaths: paths,
        targetFile: archive.path,
      )) {
        if (!mounted) continue;
        setState(() {
          current = progress.$1;
          total = progress.$2;
        });
      }
      await archive.rename(target);
      if (mounted) {
        Navigator.of(context).pop();
        NotificationService.success(
          message: l10n.text('pack.exported', params: {'path': target}),
        );
      }
    } on Object {
      if (mounted)
        NotificationService.error(message: l10n.text('pack.archiveFailed'));
    } finally {
      if (mounted) setState(() => exporting = false);
      if (stage != null) await stage.delete(recursive: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return KyberContentDialog(
      title: Text(context.l10n.text('motion.exportPack')),
      constraints: const BoxConstraints(maxWidth: 600, maxHeight: 400),
      content: Builder(
        builder: (context) {
          if (!exporting) return Text(widget.collection.title);

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.collection.title,
                style: FluentTheme.of(context).typography.subtitle?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 10),
              ProgressBar(
                value: total == 0 ? null : (current / total) * 100,
              ),
              const SizedBox(height: 5),
              Text(
                context.l10n.text(
                  'pack.exporting',
                  params: {'done': current, 'total': total},
                ),
                style: const TextStyle(
                  fontSize: 12,
                  fontFamily: FontFamily.battlefrontUI,
                  color: kWhiteColor,
                ),
              ),
            ],
          );
        },
      ),
      actions: [
        if (!exporting) ...[
          KyberButton(
            text: context.l10n.text('common.close'),
            onPressed: () => Navigator.of(context).pop(),
          ),
          KyberButton(
            text: context.l10n.text('motion.exportPack'),
            onPressed: _export,
          ),
        ],
      ],
    );
  }
}
