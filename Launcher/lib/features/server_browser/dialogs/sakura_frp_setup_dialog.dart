import 'package:kyber_launcher/features/server_browser/services/sakura_node_latency.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/public_invite_controller.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';
import 'package:url_launcher/url_launcher.dart';

class SakuraFrpSetupDialog extends StatefulWidget {
  const SakuraFrpSetupDialog({super.key});

  @override
  State<SakuraFrpSetupDialog> createState() => _SakuraFrpSetupDialogState();
}

class _SakuraFrpSetupDialogState extends State<SakuraFrpSetupDialog> {
  final host = sl.get<ExternalDedicatedHostService>();
  final keyInput = TextEditingController();
  bool loading = true;
  SakuraAccount? account;
  List<SakuraFrpTunnel> tunnels = [];
  final latency = <int, int?>{};
  int scanId = 0;
  bool shareMods = false;

  void _measure() {
    final id = ++scanId;
    setState(latency.clear);
    unawaited(
      SakuraNodeLatency.scan(
        nodes,
        cancelled: () => !mounted || scanId != id,
        report: (key, value) => setState(() => latency[key] = value),
      ),
    );
  }

  List<SakuraFrpNode> _orderedNodes() {
    final sorted = [...nodes];
    if (latency.length == nodes.length) {
      sorted.sort((a, b) {
        final delta = (latency[a.id] ?? 100000) - (latency[b.id] ?? 100000);
        return delta == 0 ? a.id.compareTo(b.id) : delta;
      });
    }
    return sorted;
  }

  String _latencyText(SakuraFrpNode n) {
    if (!latency.containsKey(n.id)) return '…';
    final ms = latency[n.id];
    return ms == null ? context.l10n.text('invite.unmeasured') : '$ms ms';
  }

  String? error;
  List<SakuraFrpNode> nodes = [];
  SakuraFrpNode? node;
  bool copied = false;

  @override
  void initState() {
    super.initState();
    unawaited(_login(saved: true));
  }

  Future<void> _login({bool saved = false}) async {
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final token = saved
          ? await Preferences.sakuraFrp.readToken()
          : keyInput.text.trim();
      if (!mounted) return;
      if (token.isEmpty) {
        if (!saved) error = 'invite.loginFailed';
        return;
      }
      final api = SakuraFrpApiService(token: token);
      final name = await api.account();
      if (!mounted) return;
      if (!saved) await Preferences.sakuraFrp.saveToken(token);
      if (!mounted) return;
      account = name;
      keyInput.clear();
      if (host.state.isRunning) {
        final choices = await api.listNodes();
        tunnels = await api.listTunnels();
        if (!mounted) return;
        nodes = choices.values
            .where(
              (n) =>
                  n.usableBy(name) &&
                  (n.acceptsNew || tunnels.any((t) => t.node == n.id)),
            )
            .toList();
        node = null;
        shareMods = false;
        if (nodes.isEmpty) error = 'tunnel.none';
        _measure();
      }
    } on Object catch (e) {
      error = account == null
          ? FailureArea.sakuraLogin.key(e)
          : FailureArea.sakuraNode.key(e);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Future<void> _logout() async {
    try {
      await Preferences.sakuraFrp.saveToken('');
    } on Object {
      if (mounted) setState(() => error = 'failure.signOut');
      return;
    }
    if (!mounted) return;
    setState(() {
      ++scanId;
      account = null;
      tunnels = [];
      latency.clear();
      node = null;
      error = null;
      nodes = [];
    });
  }

  Future<void> _publish() async {
    final state = host.state;
    if (!state.isRunning || node == null || loading) return;
    setState(() {
      loading = true;
      error = null;
    });
    try {
      final token = await Preferences.sakuraFrp.readToken();
      if (!mounted ||
          host.state.startedAt != state.startedAt ||
          !host.state.isRunning)
        return;
      if (token.isEmpty) throw StateError('Missing account');
      final plan = SakuraHostPlan(
        node: node!,
        gamePort: state.port!,
        mods: state.modSyncEnabled && shareMods,
      );
      unawaited(
        host.sharing.connect(plan, token, SakuraFrpApiService(token: token)),
      );
    } on Object catch (e) {
      error = FailureArea.sakuraLogin.key(e);
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  void dispose() {
    keyInput.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([host, host.sharing]),
    builder: (context, _) {
      final t = context.l10n.text;
      final channel = host.sharing;
      final online = channel.endpoint;
      final active = host.state.isRunning;
      final plan = !active || node == null
          ? null
          : SakuraHostPlan(
              node: node!,
              gamePort: host.state.port!,
              mods: host.state.modSyncEnabled && shareMods,
            );
      final enough =
          plan != null && account != null && plan.fits(account!.limit, tunnels);
      final free = account == null
          ? 0
          : (account!.limit - tunnels.length).clamp(0, account!.limit);
      return KyberContentDialog(
        decorativeTitle: false,
        title: const Text('SakuraFRP'),
        constraints: BoxConstraints(
          maxWidth: 570,
          maxHeight: active && account != null && online == null ? 635 : 355,
        ),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (online != null) ...[
                SelectableText(online.toEndpointLine()),
                const SizedBox(height: 12),
                KyberButton(
                  text: t(copied ? 'tunnel.copied' : 'tunnel.copy'),
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: online.toEndpointLine()),
                    );
                    if (mounted) setState(() => copied = true);
                  },
                ),
              ] else if (loading || channel.busy) ...[
                Text(
                  t(
                    loading
                        ? 'invite.checkAccount'
                        : channel.phase == InvitePhase.preparing
                        ? 'invite.preparing'
                        : 'invite.connecting',
                  ),
                ),
                const SizedBox(height: 14),
                const ProgressBar(),
              ] else if (account == null) ...[
                HyperlinkButton(
                  onPressed: () => launchUrl(
                    Uri.parse('https://www.natfrp.com/user/profile'),
                    mode: LaunchMode.externalApplication,
                  ),
                  child: Text(t('invite.getKey')),
                ),
                const SizedBox(height: 12),
                KyberInput(
                  controller: keyInput,
                  isSensitive: true,
                  placeholder: t('sakuraFrp.apiTokenPlaceholder'),
                  onFieldSubmitted: (_) => _login(),
                ),
              ] else ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        account!.name,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (active)
                      Text(
                        t(
                          'invite.slots',
                          params: {'free': free, 'limit': account!.limit},
                        ),
                      ),
                    const SizedBox(width: 10),
                    HyperlinkButton(
                      onPressed: _logout,
                      child: Text(t('common.logout')),
                    ),
                  ],
                ),
                if (active && nodes.isNotEmpty) ...[
                  Row(
                    children: [
                      Expanded(child: Text(t('invite.latency'))),
                      HyperlinkButton(
                        onPressed: latency.length == nodes.length
                            ? _measure
                            : null,
                        child: Text(t('invite.recheck')),
                      ),
                    ],
                  ),
                  SizedBox(
                    height: 193,
                    child: ListView(
                      children: [
                        for (final n in _orderedNodes())
                          ListTile.selectable(
                            key: ValueKey(n.id),
                            selected: node == n,
                            onPressed: () => setState(() {
                              node = n;
                              if (n.mainland) shareMods = false;
                              copied = false;
                              error = null;
                            }),
                            title: Text(
                              n.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: Text(_latencyText(n)),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (host.state.modSyncEnabled) ...[
                    Checkbox(
                      checked: shareMods,
                      content: Text(t('invite.downloads')),
                      onChanged: node == null || node!.mainland
                          ? null
                          : (value) =>
                                setState(() => shareMods = value == true),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      t(
                        shareMods
                            ? 'invite.shareMods'
                            : node?.mainland == true
                            ? 'invite.mainland'
                            : 'invite.preinstall',
                      ),
                    ),
                  ],
                  if (plan != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      t(
                        enough
                            ? 'invite.newSlots'
                            : !node!.acceptsNew
                            ? 'invite.nodeFull'
                            : 'invite.short',
                        params: {
                          'need': plan.requiredSlots(tunnels),
                          'free': free,
                        },
                      ),
                      style: TextStyle(
                        color: enough ? Colors.green : Colors.orange,
                      ),
                    ),
                  ],
                ],
              ],
              if (!loading &&
                  !channel.busy &&
                  (error ?? channel.errorKey) != null) ...[
                const SizedBox(height: 12),
                Text(
                  t((error ?? channel.errorKey)!),
                  style: TextStyle(color: Colors.orange),
                ),
              ],
            ],
          ),
        ),
        actions: [
          if (!loading && !channel.active && account == null)
            KyberButton(text: t('invite.login'), onPressed: _login),
          if (!loading &&
              !channel.active &&
              active &&
              account != null &&
              nodes.isNotEmpty &&
              !enough)
            KyberButton(
              text: t('common.refresh'),
              onPressed: () => _login(saved: true),
            ),
          if (!loading && !channel.active && active && account != null)
            KyberButton(
              text: t(nodes.isEmpty ? 'common.retry' : 'invite.publish'),
              onPressed: nodes.isEmpty
                  ? () => _login(saved: true)
                  : !enough
                  ? null
                  : _publish,
            ),
          if (channel.active)
            KyberButton(
              text: t(channel.busy ? 'common.cancel' : 'invite.disconnect'),
              onPressed: channel.disconnect,
            ),
          KyberButton(
            text: t('common.close'),
            onPressed: () => Navigator.of(context).pop(true),
          ),
        ],
      );
    },
  );
}
