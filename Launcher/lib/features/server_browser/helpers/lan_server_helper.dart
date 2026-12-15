import 'package:flutter/foundation.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_factory.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_registry.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:logging/logging.dart';

class LanServerHelper {
  LanServerHelper._();

  static final LanServerFactory _factory = LanServerFactory();
  static final LanServerRegistry _registry = LanServerRegistry.shared;
  static final LanServerDiscoveryService _discovery =
      LanServerDiscoveryService();
  static final SakuraFrpDiscoveryService _sakuraFrpDiscovery =
      SakuraFrpDiscoveryService();
  static final Logger _logger = Logger('lan_server_helper');

  static const String discoveryProbe = LanServerProtocol.discoveryProbe;
  static const String discoveryProtocol = LanServerProtocol.discoveryProtocol;
  static const int discoveryPort = LanServerProtocol.discoveryPort;
  static const int defaultGamePort = LanServerProtocol.defaultGamePort;

  static bool isLanServer(Server server) =>
      LanServerMetadata.fromServer(server).source || isLanServerId(server.id);

  static bool isLanServerId(String id) => LanServerIdentity.isSyntheticId(id);

  static bool hasApiBackedJoin(Server server) =>
      isLanServer(server) &&
      LanServerMetadata.fromServer(server).hasApiBackedJoin &&
      !isLanServerId(server.id) &&
      server.id.isNotEmpty;

  static bool isJoinable(Server server) =>
      !isLanServer(server) || LanServerMetadata.fromServer(server).joinable;

  static String makeSyntheticId(String address, int port) =>
      LanServerIdentity.makeSyntheticId(address, port);

  static void remember(Server server) => _registry.remember(server);

  static void rememberAll(Iterable<Server> servers) =>
      _registry.rememberAll(servers);

  static Server? lookup(String id) => _registry.lookup(id);

  static Future<Server> directConnect({
    required String address,
    required int? port,
    bool requiresPassword = false,
  }) => directConnectWithServices(
    address: address,
    port: port,
    requiresPassword: requiresPassword,
    discoveryService: _discovery,
    sakuraFrpDiscoveryService: _sakuraFrpDiscovery,
  );

  @visibleForTesting
  static Future<Server> directConnectWithServices({
    required String address,
    required int? port,
    required LanServerDiscoveryService discoveryService,
    required SakuraFrpDiscoveryService sakuraFrpDiscoveryService,
    bool requiresPassword = false,
  }) async {
    final invite = SakuraFrpDiscoveryService.parseInvite(address);
    if (invite != null) {
      final server = await discoveryService.discoverExternalEndpoint(
        host: invite.host,
        metadataPort: invite.metadataPort,
        gamePort: invite.gamePort,
        source: invite.source,
        publicModSyncBaseUrl: invite.modSyncBaseUrl,
      );
      return _acceptDirectServer(server, requiresPassword: requiresPassword);
    }
    List<SakuraFrpEndpoint> storedEndpoints;
    try {
      storedEndpoints = sakuraFrpDiscoveryService.resolveStoredEndpointsFor(
        host: address,
        port: port,
      );
    } on Object catch (error, stackTrace) {
      _logger
        ..warning(
          'DIRECT_STAGE[connect.sakura_resolve_failed] '
          'host=$address port=${port ?? 0} error=$error',
        )
        ..finer(stackTrace.toString());
      storedEndpoints = const <SakuraFrpEndpoint>[];
    }

    for (final endpoint in storedEndpoints) {
      late final Server server;
      try {
        server = await discoveryService.discoverExternalEndpoint(
          host: endpoint.host,
          metadataPort: endpoint.metadataPort,
          gamePort: endpoint.gamePort,
          source: endpoint.source,
          publicModSyncBaseUrl: endpoint.modSyncBaseUrl,
        );
      } on Object catch (error, stackTrace) {
        _logger
          ..warning(
            'DIRECT_STAGE[connect.sakura_failed] '
            'host=${endpoint.host} metadataPort=${endpoint.metadataPort} '
            'gamePort=${endpoint.gamePort} error=$error',
          )
          ..finer(stackTrace.toString());
        continue;
      }

      return _acceptDirectServer(
        server,
        requiresPassword: requiresPassword,
      );
    }

    final server = await discoveryService.discoverPublicAddress(
      host: address,
      gamePort: port,
    );
    return _acceptDirectServer(
      server,
      requiresPassword: requiresPassword,
    );
  }

  static Server _acceptDirectServer(
    Server server, {
    required bool requiresPassword,
  }) {
    if (requiresPassword && !server.requiresPassword) {
      throw StateError(
        'Direct connect marked the server as password protected, but the '
        'dedicated metadata says it does not require a password.',
      );
    }
    remember(server);
    return server;
  }

  static Server fromDirectMetadata(Map<String, dynamic> data, String address) {
    final server = _factory.fromDirectMetadata(data, address);
    remember(server);
    return server;
  }

  static Server fromDiscovery(Map<String, dynamic> data, String address) {
    final server = _factory.fromDiscovery(data, address);
    remember(server);
    return server;
  }
}
