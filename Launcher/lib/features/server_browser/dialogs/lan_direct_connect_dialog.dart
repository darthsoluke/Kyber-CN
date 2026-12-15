import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber_launcher/features/server_browser/helpers/lan_server_helper.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_browser_cubit.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';

Future<void> openDirectConnect(
  BuildContext context, {
  String address = '',
}) async {
  final cubit = context.read<ServerBrowserCubit>();
  if (cubit.state.joiningServer != null) return;
  final result = await showKyberDialog<Server>(
    context: context,
    barrierDismissible: false,
    builder: (_) => LanDirectConnectDialog(initial: address),
  );
  if (context.mounted && result != null && !cubit.isClosed) {
    cubit.selectServer(result);
    cubit.joinServer();
  }
}

class LanDirectConnectDialog extends StatefulWidget {
  const LanDirectConnectDialog({
    this.initial = '',
    this.discover = LanServerHelper.directConnect,
    super.key,
  });
  final Future<Server> Function({required String address, required int? port})
  discover;
  final String initial;

  @override
  State<LanDirectConnectDialog> createState() => _LanDirectConnectDialogState();
}

class _LanDirectConnectDialogState extends State<LanDirectConnectDialog> {
  late final input = TextEditingController(text: widget.initial);
  bool busy = false;
  String? error;

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (busy) return;
    final parsed = _parseAddress(input.text);
    if (parsed == null) {
      setState(
        () => error = context.l10n.text('lan.directConnect.enterValidAddress'),
      );
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final room = await widget.discover(
        address: parsed.$1,
        port: parsed.$2,
      );
      if (!mounted) return;
      if (ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context, room);
      } else {
        setState(() => busy = false);
      }
    } on Object catch (e) {
      if (mounted)
        setState(() {
          busy = false;
          error = FailureArea.discovery.describe(e);
        });
    }
  }

  (String, int?)? _parseAddress(String value) {
    final trimmed = value.trim();
    final invite = SakuraFrpDiscoveryService.parseInvite(trimmed);
    if (invite != null) return (trimmed, invite.gamePort);
    if (trimmed.contains('->') ||
        trimmed.isEmpty ||
        trimmed.contains(RegExp(r'\s'))) {
      return null;
    }

    var host = trimmed;
    int? port;
    if (trimmed.contains(':')) {
      final index = trimmed.lastIndexOf(':');
      host = trimmed.substring(0, index).trim();
      port = int.tryParse(trimmed.substring(index + 1).trim());
      if (host.isEmpty || port == null || port <= 0 || port > 65535) {
        return null;
      }
    }

    if (!RegExp(r'^[a-zA-Z0-9.-]+$').hasMatch(host)) {
      return null;
    }
    return (host, port);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return KyberContentDialog(
      title: Text(l10n.text('lan.directConnect.title')),
      constraints: const BoxConstraints(maxWidth: 580, maxHeight: 350),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: KyberInput(
                  controller: input,
                  autofocus: true,
                  disabled: busy,
                  placeholder: l10n.text(
                    'lan.directConnect.addressPlaceholder',
                  ),
                  onChanged: (_) {
                    if (error != null) setState(() => error = null);
                  },
                  onFieldSubmitted: (_) => _submit(),
                ),
              ),
              const SizedBox(width: 10),
              KyberButton(
                text: l10n.text('motion.paste'),
                onPressed: busy
                    ? null
                    : () async {
                        final data = await Clipboard.getData(
                          Clipboard.kTextPlain,
                        );
                        if (!mounted || busy) return;
                        input.text = data?.text?.trim() ?? '';
                        setState(() => error = null);
                      },
              ),
            ],
          ),
          const SizedBox(height: 15),
          if (busy) ...[const KyberProgressTrack(), const SizedBox(height: 10)],
          Flexible(
            child: SingleChildScrollView(
              child: KyberStatusText(
                error ?? l10n.text(busy ? 'motion.probe' : 'motion.inviteHint'),
                style: TextStyle(
                  color: error == null
                      ? const Color(0xffc1ced6)
                      : const Color(0xffff8985),
                ),
              ),
            ),
          ),
        ],
      ),
      actions: [
        KyberButton(
          text: l10n.text('common.cancel'),
          onPressed: () => Navigator.pop(context),
        ),
        KyberButton.highlight(
          text: l10n.text('common.joinServer'),
          onPressed: busy ? null : _submit,
        ),
      ],
    );
  }
}
