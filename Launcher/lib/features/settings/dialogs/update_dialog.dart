import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/module_version_service.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:url_launcher/url_launcher_string.dart';

class UpdateDialog extends StatelessWidget {
  const UpdateDialog({super.key});

  Future<void> _openReleases(BuildContext context) async {
    try {
      if (!await launchUrlString(
        kyberCnReleases,
        mode: LaunchMode.externalApplication,
      )) {
        throw StateError(kyberCnReleases);
      }
      if (context.mounted) Navigator.pop(context);
    } catch (error) {
      NotificationService.error(message: FailureArea.update.describe(error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final standalone = ModuleVersionService().isStandalone();
    return KyberContentDialog(
      title: Text('KyberCN: ${l10n.text('settings.updates.header')}'),
      constraints: const BoxConstraints(maxWidth: 600, maxHeight: 400),
      actions: [
        KyberButton(
          onPressed: () => Navigator.pop(context),
          text: l10n.text('common.cancel'),
        ),
        KyberButton(
          onPressed: () => _openReleases(context),
          text: l10n.text('settings.openReleases'),
        ),
      ],
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.text(
              standalone
                  ? 'settings.kyberCnPortableUpdate'
                  : 'settings.kyberCnInstallerUpdate',
            ),
          ),
          const SizedBox(height: 12),
          const SelectableText(kyberCnReleases),
        ],
      ),
    );
  }
}
