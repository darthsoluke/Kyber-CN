import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';

typedef TunnelSpec = ({String type, int port});

class SakuraHostPlan {
  SakuraHostPlan({
    required this.node,
    required this.gamePort,
    required this.mods,
  }) {
    if (!node.supportsHosting ||
        (mods && node.mainland) ||
        gamePort < 1 ||
        gamePort > 65535 ||
        gamePort == LanServerProtocol.discoveryPort) {
      throw ArgumentError('Invalid UDP node or game port');
    }
  }

  final SakuraFrpNode node;
  final int gamePort;
  final bool mods;

  List<TunnelSpec> get tunnels => [
    (type: 'udp', port: gamePort),
    if (mods)
      (type: 'tcp', port: LanServerProtocol.defaultModSyncPort)
    else
      (type: 'udp', port: LanServerProtocol.discoveryPort),
  ];

  String name(TunnelSpec spec) => 'Kyber_${spec.type}_${spec.port}';

  SakuraFrpTunnel? match(TunnelSpec spec, List<SakuraFrpTunnel> available) {
    final matches = available.where(
      (t) =>
          t.node == node.id &&
          t.type == spec.type &&
          t.localPort == spec.port &&
          t.localIp == '127.0.0.1' &&
          t.name == name(spec),
    );
    return matches.singleOrNull;
  }

  int requiredSlots(List<SakuraFrpTunnel> available) =>
      tunnels.where((spec) => match(spec, available) == null).length;

  bool fits(int limit, List<SakuraFrpTunnel> available) {
    final needed = requiredSlots(available);
    return needed == 0 ||
        (node.acceptsNew && available.length + needed <= limit);
  }

  SakuraFrpEndpoint? onlineEndpoint(List<SakuraFrpTunnel> available) {
    final ports = <int>[];
    for (final spec in tunnels) {
      final t = match(spec, available);
      if (t == null ||
          !t.online ||
          t.status != 0 ||
          t.remotePort == null ||
          t.remotePort! < 1 ||
          t.remotePort! > 65535)
        return null;
      ports.add(t.remotePort!);
    }
    return SakuraFrpEndpoint(
      host: node.host,
      gamePort: ports[0],
      metadataPort: ports[1],
      localGamePort: gamePort,
      modSyncPort: mods ? ports[1] : null,
      httpMetadata: mods,
      source: 'sakura_managed',
      label: node.name,
    );
  }
}

class SakuraHostService {
  SakuraHostService(this.api);
  final SakuraFrpApiService api;

  // Re-read the account before each attempt so partially created sets can resume.
  Future<SakuraFrpEndpoint?> provision(
    SakuraHostPlan plan, {
    required bool create,
    bool Function()? cancelled,
  }) async {
    final available = await api.listTunnels();
    if (!create) return plan.onlineEndpoint(available);
    if (cancelled?.call() == true) return null;
    final account = await api.account();
    if (!plan.node.usableBy(account) || !plan.fits(account.limit, available)) {
      throw const SakuraFrpApiException('Insufficient tunnel quota');
    }
    // Check the entire plan before creating anything, even for partial retries.
    for (final spec in plan.tunnels) {
      final existing = plan.match(spec, available);
      if (existing != null && existing.status != 0)
        throw StateError('Tunnel is unavailable');
      if (existing == null &&
          available.any(
            (t) => t.name == plan.name(spec) && t.node == plan.node.id,
          )) {
        throw StateError('Tunnel name in use: ${plan.name(spec)}');
      }
    }
    for (final spec in plan.tunnels) {
      if (cancelled?.call() == true) return null;
      if (plan.match(spec, available) != null) continue;
      await api.createTunnel(
        name: plan.name(spec),
        node: plan.node.id,
        type: spec.type,
        port: spec.port,
      );
    }
    if (cancelled?.call() == true) return null;
    return plan.onlineEndpoint(await api.listTunnels());
  }
}
