import 'dart:io';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/core.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';

class MaximaExpiredSessionDialog extends StatefulWidget {
  const MaximaExpiredSessionDialog({super.key});

  @override
  State<MaximaExpiredSessionDialog> createState() =>
      _MaximaExpiredSessionDialogState();
}

class _MaximaExpiredSessionDialogState
    extends State<MaximaExpiredSessionDialog> {
  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return KyberContentDialog(
      title: Text(l10n.text('maxima.sessionExpired')),
      constraints: const BoxConstraints(maxWidth: 650, maxHeight: 400),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.text('maxima.sessionExpiredHint'),
            style: const TextStyle(
              color: kWhiteColor,
              fontSize: 15,
            ),
          ),
        ],
      ),
      actions: [
        KyberButton(
          text: l10n.text('maxima.restartLauncher'),
          onPressed: () async {
            final auth = File(
              '${Platform.environment['APPDATA']}\\ArmchairDevelopers\\Maxima\\data\\auth.toml',
            );
            if (await auth.exists()) await auth.delete();

            final executable = Platform.resolvedExecutable;
            final args = <String>['--restart'];
            final workingDirectory = Directory.current.path;

            await Process.start(
              executable,
              args,
              workingDirectory: workingDirectory,
            );
            exit(0);
          },
        ),
      ],
    );
  }
}
