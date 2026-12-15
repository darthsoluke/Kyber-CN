import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/direct_mod_sync_service.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_node_latency.dart';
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
  final mirrorInput = TextEditingController();
  bool checking = false;
  Uri? get verifiedMirror => host.sharing.verifiedMirror;
  set verifiedMirror(Uri? url) => host.sharing.verifiedMirror = url;

  Future<void> _checkMirror(SakuraFrpEndpoint endpoint) async {
    final url = SakuraFrpDiscoveryService.parseModMirror(mirrorInput.text);
    if (url == null || url.host == endpoint.host.toLowerCase()) {
      setState(() => error = 'pack.invalidUrl');
      return;
    }
    final state = host.state;
    setState(() {
      checking = true;
      error = null;
    });
    try {
      final room = await LanServerDiscoveryService().discoverEndpoint(
        host: '127.0.0.1',
        expectedGamePort: state.port!,
        metadataPort: state.discoveryPort,
        timeout: const Duration(milliseconds: 900),
      );
      room.meta[LanServerMetadata.modPackageKey] = '1';
      room.meta[LanServerMetadata.modMirrorKey] = url.toString();
      await DirectModSyncService().fetchManifest(room, approvedMirror: url);
      if (!mounted ||
          host.sharing.endpoint != endpoint ||
          host.state.startedAt != state.startedAt)
        return;
      setState(() => verifiedMirror = url);
    } on Object {
      if (mounted) setState(() => error = 'pack.unavailable');
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  bool loading = false;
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
        report: (key, value) => setState(() {
          latency[key] = value;
          if (latency.length == nodes.length &&
              node == null &&
              host.state.isRunning &&
              account != null) {
            for (final candidate in _orderedNodes()) {
              final plan = _plan(candidate);
              if (plan.fits(account!.limit, tunnels) &&
                  (latency[candidate.id] != null ||
                      plan.requiredSlots(tunnels) == 0)) {
                node = candidate;
                break;
              }
            }
          }
        }),
      ),
    );
  }

  SakuraHostPlan _plan(SakuraFrpNode n) => SakuraHostPlan(
    node: n,
    gamePort: host.state.port!,
    discoveryPort: host.state.discoveryPort,
    modSyncPort: host.state.modSyncPort,
    mods: host.state.modSyncEnabled && shareMods && !n.mainland,
  );

  List<SakuraFrpNode> _orderedNodes() {
    final sorted = [...nodes];
    if (latency.length == nodes.length) {
      sorted.sort((a, b) {
        if (host.state.isRunning) {
          final slots = _plan(
            a,
          ).requiredSlots(tunnels).compareTo(_plan(b).requiredSlots(tunnels));
          if (slots != 0) return slots;
        }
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
    mirrorInput.text = verifiedMirror?.toString() ?? '';
    host.sharing.addListener(_sharingChanged);
    _sharingChanged();
  }

  void _sharingChanged() {
    final channel = host.sharing;
    if (channel.active || loading) return;
    mirrorInput.clear();
    copied = false;
    if (channel.errorKey == 'invite.loginFailed') {
      setState(_resetAccount);
      return;
    }
    unawaited(_login(saved: true));
  }

  void _resetAccount() {
    ++scanId;
    mirrorInput.clear();
    verifiedMirror = null;
    account = null;
    tunnels = [];
    latency.clear();
    node = null;
    nodes = [];
    shareMods = false;
    copied = false;
    error = null;
  }

  Future<void> _login({bool saved = false}) async {
    setState(() {
      _resetAccount();
      loading = true;
    });
    try {
      // An outstanding POST may consume a slot even after cancellation.
      await host.sharing.settled;
      if (!mounted || host.sharing.active) return;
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
      if (!saved && host.sharing.phase == InvitePhase.failed) {
        host.sharing.disconnect();
      }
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
        if (nodes.isEmpty) error = 'tunnel.none';
        _measure();
      }
    } on Object catch (e) {
      if (SakuraFrpApiService.sessionExpired(e)) {
        _resetAccount();
        error = 'invite.loginFailed';
      } else {
        error = account == null
            ? FailureArea.sakuraLogin.key(e)
            : FailureArea.sakuraNode.key(e);
      }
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
    setState(_resetAccount);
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
      if (token.isEmpty) {
        _resetAccount();
        error = 'invite.loginFailed';
        return;
      }
      final plan = _plan(node!);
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
    host.sharing.removeListener(_sharingChanged);
    keyInput.dispose();
    mirrorInput.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([host, host.sharing]),
    builder: (context, _) {
      final t = context.l10n.text;
      final channel = host.sharing;
      final online = channel.endpoint;
      final external =
          online != null &&
          online.modSyncPort == null &&
          host.state.modSyncEnabled;
      final invite = online == null
          ? ''
          : online.toEndpointLine() +
                (external && verifiedMirror != null
                    ? '#mods=$verifiedMirror'
                    : '');
      final active = host.state.isRunning;
      final plan = !active || node == null ? null : _plan(node!);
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
          maxHeight: external
              ? 510
              : active && account != null && online == null
              ? 685
              : 355,
        ),
        content: SingleChildScrollView(
          child: KyberEntrance(
            key: ValueKey((channel.phase, loading, account != null)),
            offset: const Offset(0, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (online != null) ...[
                  SelectableText(invite),
                  if (external) ...[
                    const SizedBox(height: 12),
                    Text(t('pack.mirrorHint')),
                    const SizedBox(height: 6),
                    KyberInput(
                      controller: mirrorInput,
                      disabled: checking,
                      placeholder: 'https://cdn.example.com/KyberCN-…/',
                      onChanged: (_) => setState(() {
                        verifiedMirror = null;
                        copied = false;
                        error = null;
                      }),
                    ),
                    if (mirrorInput.text.trim().isNotEmpty)
                      HyperlinkButton(
                        onPressed: checking || verifiedMirror != null
                            ? null
                            : () => _checkMirror(online),
                        child: Text(
                          t(
                            verifiedMirror != null
                                ? 'pack.verified'
                                : checking
                                ? 'pack.checking'
                                : 'pack.verify',
                          ),
                        ),
                      ),
                  ],
                  const SizedBox(height: 12),
                  KyberButton(
                    tone: copied
                        ? KyberButtonTone.secondary
                        : KyberButtonTone.primary,
                    text: t(copied ? 'tunnel.copied' : 'tunnel.copy'),
                    onPressed:
                        external &&
                            mirrorInput.text.trim().isNotEmpty &&
                            verifiedMirror == null
                        ? null
                        : () async {
                            await Clipboard.setData(
                              ClipboardData(text: invite),
                            );
                            if (mounted) setState(() => copied = true);
                          },
                  ),
                ] else if (loading || channel.busy) ...[
                  KyberStatusText(
                    t(
                      loading
                          ? 'invite.checkAccount'
                          : channel.phase == InvitePhase.preparing
                          ? 'invite.preparing'
                          : 'invite.connecting',
                    ),
                  ),
                  const SizedBox(height: 14),
                  const KyberProgressTrack(),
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
        ),
        actions: [
          if (!loading && !channel.active && account == null)
            KyberButton.highlight(text: t('invite.login'), onPressed: _login),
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
              tone: KyberButtonTone.primary,
              text: t(nodes.isEmpty ? 'common.retry' : 'invite.publish'),
              onPressed: nodes.isEmpty
                  ? () => _login(saved: true)
                  : !enough
                  ? null
                  : _publish,
            ),
          if (channel.active)
            KyberButton(
              tone: channel.busy
                  ? KyberButtonTone.secondary
                  : KyberButtonTone.danger,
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
