import 'dart:io';

import 'package:kyber/kyber.dart' show Server;
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';
import 'package:kyber_launcher/features/server_browser/services/mod_package_service.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';

enum ModSource { folder, mirror, original }

class ModSourceDialog extends StatelessWidget {
  const ModSourceDialog({
    required this.mirror,
    required this.allowDownload,
    super.key,
  });
  final Uri? mirror;
  final bool allowDownload;

  @override
  Widget build(BuildContext context) {
    final t = context.l10n.text;
    final remote = mirror;
    return KyberContentDialog(
      decorativeTitle: false,
      title: Text(t('pack.title')),
      constraints: const BoxConstraints(maxWidth: 610, maxHeight: 360),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(t(remote == null ? 'pack.chooseHint' : 'pack.mirrorConfirm')),
          if (remote != null) ...[
            const SizedBox(height: 8),
            SelectableText(remote.origin),
          ],
          const SizedBox(height: 18),
          KyberButton(
            text: t('pack.import'),
            onPressed: () => Navigator.pop(context, ModSource.folder),
          ),
          if (allowDownload) ...[
            const SizedBox(height: 8),
            KyberButton(
              text: t(remote == null ? 'pack.original' : 'pack.mirrorDownload'),
              onPressed: () => Navigator.pop(
                context,
                remote == null ? ModSource.original : ModSource.mirror,
              ),
            ),
          ],
        ],
      ),
      actions: [
        KyberButton(
          text: t('common.cancel'),
          onPressed: () => Navigator.pop(context),
        ),
      ],
    );
  }
}

class ModImportDialog extends StatefulWidget {
  const ModImportDialog({
    required this.packages,
    required this.server,
    required this.folder,
    required this.active,
    super.key,
  });
  final ModPackageService packages;
  final Server server;
  final Directory folder;
  final bool Function() active;

  @override
  State<ModImportDialog> createState() => _ModImportDialogState();
}

class _ModImportDialogState extends State<ModImportDialog> {
  int done = 0, total = 0;
  String? error;
  bool cancelled = false;

  @override
  void initState() {
    super.initState();
    _import();
  }

  Future<void> _import() async {
    DirectModSyncManifest? result;
    try {
      result = await widget.packages.importFolder(
        widget.server,
        widget.folder,
        active: () => mounted && !cancelled && widget.active(),
        progress: (count, length) {
          if (mounted)
            setState(() {
              done = count;
              total = length;
            });
        },
      );
    } on Object catch (e) {
      if (mounted && !cancelled && widget.active()) {
        setState(() => error = FailureArea.modSync.describe(e));
        return;
      }
    }
    if (mounted) Navigator.pop(context, cancelled ? null : result);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.l10n.text;
    return KyberContentDialog(
      decorativeTitle: false,
      title: Text(t('pack.title')),
      constraints: const BoxConstraints(maxWidth: 520, maxHeight: 325),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (error != null)
            Text(error!)
          else ...[
            Text(
              t(
                cancelled ? 'pack.stopping' : 'pack.importing',
                params: {'done': done, 'total': total},
              ),
            ),
            const SizedBox(height: 15),
            ProgressBar(value: total == 0 ? null : done * 100 / total),
          ],
        ],
      ),
      actions: [
        KyberButton(
          text: t(error == null ? 'common.cancel' : 'common.close'),
          onPressed: cancelled
              ? null
              : () {
                  if (error != null) {
                    Navigator.pop(context);
                    return;
                  }
                  setState(() => cancelled = true);
                },
        ),
      ],
    );
  }
}
