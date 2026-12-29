import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';

typedef TunnelSpec = ({String type, int port});

class SakuraHostPlan {
  SakuraHostPlan({
    required this.node,
    required this.gamePort,
    required this.mods,
    this.discoveryPort = LanServerProtocol.discoveryPort,
    this.modSyncPort = LanServerProtocol.defaultModSyncPort,
  }) {
    if (!node.supportsHosting ||
        (mods && node.mainland) ||
        gamePort < 1 ||
        gamePort > 65535 ||
        gamePort == discoveryPort ||
        !LanServerProtocol.discoveryPorts.contains(discoveryPort) ||
        (mods && (modSyncPort < 1 || modSyncPort > 65535))) {
      throw ArgumentError('Invalid UDP node or game port');
    }
  }

  final SakuraFrpNode node;
  final int gamePort;
  final int discoveryPort;
  final int modSyncPort;
  final bool mods;

  List<TunnelSpec> get tunnels => [
    (type: 'udp', port: gamePort),
    if (mods)
      (type: 'tcp', port: modSyncPort)
    else
      (type: 'udp', port: discoveryPort),
  ];

  String name(TunnelSpec spec) {
    if (spec.type == 'udp' &&
        spec.port == discoveryPort &&
        discoveryPort != LanServerProtocol.discoveryPort) {
      return 'Kyber_discovery_$discoveryPort';
    }
    return 'Kyber_${spec.type}_${spec.port}';
  }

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

  SakuraFrpEndpoint? onlineEndpoint(
    List<SakuraFrpTunnel> available,
    List<int> ids,
  ) {
    if (ids.length != tunnels.length || ids.toSet().length != ids.length)
      return null;
    final ports = <int>[];
    for (final (index, spec) in tunnels.indexed) {
      final t = match(spec, available);
      if (t == null ||
          t.id != ids[index] ||
          !t.online ||
          t.status != 0 ||
          t.remotePort == null ||
          t.remotePort! < 1 ||
          t.remotePort! > 65535) {
        return null;
      }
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

class SakuraTunnelInUse implements Exception {
  const SakuraTunnelInUse();
}

class SakuraHostService {
  SakuraHostService(this.api);
  final SakuraFrpApiService api;

  // Re-read the account before each attempt so partially created sets can resume.
  Future<List<int>?> prepare(
    SakuraHostPlan plan, {
    List<int> stopping = const [],
    bool Function()? cancelled,
  }) async {
    var available = await api.listTunnels();
    // A stopped client can still appear online for a few seconds.
    for (var attempt = 0; attempt < 5; attempt++) {
      final online = plan.tunnels
          .map((spec) => plan.match(spec, available))
          .whereType<SakuraFrpTunnel>()
          .where((t) => t.online);
      if (online.isEmpty) break;
      if (online.any((t) => !stopping.contains(t.id))) {
        throw const SakuraTunnelInUse();
      }
      await Future<void>.delayed(const Duration(seconds: 2));
      if (cancelled?.call() == true) return null;
      available = await api.listTunnels();
    }
    if (cancelled?.call() == true) return null;
    final account = await api.account();
    if (!plan.node.usableBy(account) || !plan.fits(account.limit, available)) {
      throw const SakuraFrpApiException('Insufficient tunnel quota');
    }
    // Check the entire plan before creating anything, even for partial retries.
    for (final spec in plan.tunnels) {
      final existing = plan.match(spec, available);
      if (existing?.online == true) throw const SakuraTunnelInUse();
      if (existing != null && (existing.status != 0 || existing.id <= 0)) {
        throw StateError('Tunnel is unavailable');
      }
      if (existing == null &&
          available.any(
            (t) => t.name == plan.name(spec) && t.node == plan.node.id,
          )) {
        throw StateError('Tunnel name in use: ${plan.name(spec)}');
      }
    }
    final ids = <int>[];
    for (final spec in plan.tunnels) {
      if (cancelled?.call() == true) return null;
      final id =
          plan.match(spec, available)?.id ??
          await api.createTunnel(
            name: plan.name(spec),
            node: plan.node.id,
            type: spec.type,
            port: spec.port,
          );
      if (id <= 0 || ids.contains(id))
        throw StateError('Tunnel is unavailable');
      ids.add(id);
    }
    if (cancelled?.call() == true) return null;
    final current = await api.listTunnels();
    for (final (index, spec) in plan.tunnels.indexed) {
      final tunnel = plan.match(spec, current);
      if (tunnel == null || tunnel.id != ids[index] || tunnel.status != 0) {
        throw StateError('Tunnel is unavailable');
      }
      if (tunnel.online) throw const SakuraTunnelInUse();
    }
    return ids;
  }
}
