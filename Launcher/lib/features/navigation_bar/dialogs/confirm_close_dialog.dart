import 'dart:io';
import 'package:flutter/services.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:window_manager/window_manager.dart';

class ConfirmCloseDialog extends StatefulWidget {
  const ConfirmCloseDialog({super.key});

  @override
  State<ConfirmCloseDialog> createState() => _ConfirmCloseDialogState();
}

class _ConfirmCloseDialogState extends State<ConfirmCloseDialog> {
  bool _stopping = false;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final dedicatedState = sl.get<ExternalDedicatedHostService>().state;
    final dedicatedActive = sl
        .get<ExternalDedicatedHostService>()
        .hasActiveSession;
    final canLeaveRunning =
        dedicatedState.status == ExternalDedicatedHostStatus.running;

    return KyberContentDialog(
      title: Text(l10n.text('close.title')),
      content: Text(
        l10n.text(
          sl.get<ExternalDedicatedHostService>().sharing.active
              ? 'invite.closing'
              : dedicatedActive
              ? 'close.dedicatedDescription'
              : 'close.gameDescription',
        ),
      ),
      constraints: const BoxConstraints(maxWidth: 650, maxHeight: 350),
      actions: [
        KyberButton(
          text: l10n.text('common.cancel'),
          onPressed: _stopping ? null : Navigator.of(context).pop,
        ),
        if (Platform.isWindows && canLeaveRunning)
          KyberButton.highlight(
            text: l10n.text('motion.minimize'),
            onPressed: _stopping
                ? null
                : () async {
                    try {
                      await const MethodChannel(
                        'kybercn/tray',
                      ).invokeMethod<void>('minimize');
                      if (context.mounted) Navigator.pop(context);
                    } on PlatformException {
                      if (context.mounted)
                        NotificationService.error(
                          message: l10n.text('motion.trayError'),
                        );
                    }
                  },
          ),
        if (canLeaveRunning)
          KyberButton(
            text: l10n.text('close.keepServerRunning'),
            onPressed: _stopping
                ? null
                : () {
                    sl.get<ExternalDedicatedHostService>().sharing.disconnect();
                    windowManager.destroy();
                  },
          ),
        KyberButton(
          tone: KyberButtonTone.danger,
          text: dedicatedActive
              ? l10n.text('close.stopServerAndExit')
              : l10n.text('close.exit'),
          onPressed: _stopping
              ? null
              : dedicatedActive
              ? _stopServerAndExit
              : windowManager.destroy,
        ),
      ],
    );
  }

  Future<void> _stopServerAndExit() async {
    setState(() => _stopping = true);
    try {
      await sl.get<ExternalDedicatedHostService>().stop();
      await windowManager.destroy();
    } on Object catch (error) {
      if (!mounted) {
        return;
      }
      setState(() => _stopping = false);
      NotificationService.error(
        title: context.l10n.text('close.stopFailed'),
        message: FailureArea.stop.describe(error),
      );
    }
  }
}
