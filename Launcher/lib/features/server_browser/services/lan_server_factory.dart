import 'package:fixnum/fixnum.dart' as $fixnum;
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:logging/logging.dart';

class LanServerFactory {
  LanServerFactory({Logger? logger})
    : _logger = logger ?? Logger('lan_server_factory');

  final Logger _logger;

  Server directConnect({
    required String address,
    required int port,
    bool requiresPassword = false,
  }) {
    final metadata = LanServerMetadata.direct(address: address);
    final server = Server(
      id: LanServerIdentity.makeSyntheticId(address, port),
      name: 'Direct $address:$port',
      levelSetup: LevelSetup(map: '', mode: '', mapName: '', modeName: ''),
      creator: address,
      creatorId: '',
      official: false,
      requiresPassword: requiresPassword,
      mods: const <ServerMod>[],
      playerCount: 0,
      maxPlayerCount: 0,
      requiresProxy: false,
      ip: address,
      port: port,
      description: '',
      meta: metadata.toMetaEntries(),
      region: '',
      mapImageHash: '',
    );

    _logger.info(
      'DIRECT_STAGE[server.normalize.direct.manual] '
      'id=${server.id} address=$address port=$port '
      'requiresPassword=$requiresPassword',
    );
    return server;
  }

  Server fromDirectMetadata(Map<String, dynamic> data, String address) {
    return _fromMetadataPayload(
      data,
      resolvedAddress: address,
      sourceAddress: address,
      stage: 'direct',
    );
  }

  Server fromExternalMetadata(
    Map<String, dynamic> data, {
    required String address,
    required int gamePort,
    required String stage,
  }) {
    return _fromMetadataPayload(
      data,
      resolvedAddress: address,
      sourceAddress: address,
      stage: stage,
      advertisedAddress: address,
      portOverride: gamePort,
    );
  }

  Server fromDiscovery(Map<String, dynamic> data, String address) {
    final advertisedAddress = (data['address'] as String?)?.trim();
    return _fromMetadataPayload(
      data,
      resolvedAddress: address,
      sourceAddress: address,
      stage: 'discovery',
      advertisedAddress: advertisedAddress,
    );
  }

  Server _fromMetadataPayload(
    Map<String, dynamic> data, {
    required String resolvedAddress,
    required String sourceAddress,
    required String stage,
    String? advertisedAddress,
    int? portOverride,
  }) {
    final authMode =
        data['authMode'] as String? ?? LanServerAuthMode.offline.value;
    final parsedAuthMode = LanServerAuthMode.parse(authMode);
    final joinable =
        parsedAuthMode != LanServerAuthMode.unavailable &&
        (data['joinable'] as bool? ?? true);
    final advertisedId = data['serverId'] as String? ?? '';
    final port =
        portOverride ??
        (data['port'] as num?)?.toInt() ??
        LanServerProtocol.defaultGamePort;
    final metadata = LanServerMetadata.discovery(
      authMode: authMode,
      joinable: joinable,
      address: resolvedAddress,
      dedicated: data['dedicated'] as bool? ?? false,
    );
    final serverId = metadata.hasApiBackedJoin && advertisedId.isNotEmpty
        ? advertisedId
        : LanServerIdentity.makeSyntheticId(resolvedAddress, port);

    final mods = ((data['mods'] as List?) ?? const <dynamic>[])
        .whereType<Map<dynamic, dynamic>>()
        .map(
          (mod) => ServerMod(
            name: mod['name'] as String? ?? '',
            version: mod['version'] as String? ?? '',
            link: mod['link'] as String? ?? '',
            fileSize: $fixnum.Int64((mod['fileSize'] as num?)?.toInt() ?? 0),
          ),
        )
        .toList();

    final server = Server(
      id: serverId,
      name: data['name'] as String? ?? 'Kyber Direct Server',
      levelSetup: LevelSetup(
        map: data['level'] as String? ?? '',
        mode: data['mode'] as String? ?? '',
        mapName: data['mapName'] as String? ?? '',
        modeName: data['modeName'] as String? ?? '',
      ),
      creator: data['creator'] as String? ?? resolvedAddress,
      creatorId: '',
      official: false,
      requiresPassword: data['requiresPassword'] as bool? ?? false,
      mods: mods,
      playerCount: (data['playerCount'] as num?)?.toInt() ?? 0,
      maxPlayerCount: (data['maxPlayerCount'] as num?)?.toInt() ?? 0,
      requiresProxy: false,
      ip: resolvedAddress,
      port: port,
      description: data['description'] as String? ?? '',
      meta: [
        ...metadata.toMetaEntries(),
        ..._modSyncMetaEntries(data, resolvedAddress: resolvedAddress),
      ],
      region: '',
      mapImageHash: '',
    );

    _logger.info(
      'DIRECT_STAGE[server.normalize.$stage] '
      'sourceAddress=$sourceAddress '
      'advertisedAddress=${advertisedAddress ?? ''} '
      'resolvedAddress=$resolvedAddress id=${server.id} '
      'authMode=$authMode apiBackedJoin=${metadata.hasApiBackedJoin} '
      'joinable=${metadata.joinable} port=$port mods=${mods.length}',
    );
    return server;
  }

  List<MapEntry<String, String>> _modSyncMetaEntries(
    Map<String, dynamic> data, {
    required String resolvedAddress,
  }) {
    final raw = data['modSync'];
    if (raw is! Map) {
      return const [];
    }

    final enabled = raw['enabled'] == true;
    final rawPort = raw['port'];
    final port = switch (rawPort) {
      int value => value,
      String value => int.tryParse(value),
      _ => null,
    };
    final effectivePort = port != null && port > 0 && port <= 65535
        ? port
        : LanServerProtocol.defaultModSyncPort;
    var baseUrl = (raw['baseUrl'] as String? ?? '').trim();
    baseUrl = _rewriteModSyncHost(baseUrl, resolvedAddress);
    if (enabled && baseUrl.isEmpty && resolvedAddress.trim().isNotEmpty) {
      baseUrl = Uri(
        scheme: 'http',
        host: resolvedAddress.trim(),
        port: effectivePort,
      ).toString().replaceFirst(RegExp(r'/$'), '');
    }
    var manifestUrl = (raw['manifestUrl'] as String? ?? '').trim();
    manifestUrl = _rewriteModSyncHost(manifestUrl, resolvedAddress);
    if (enabled && manifestUrl.isEmpty && baseUrl.isNotEmpty) {
      manifestUrl = '$baseUrl/manifest.json';
    }

    return [
      MapEntry(LanServerMetadata.modSyncEnabledKey, enabled ? '1' : '0'),
      MapEntry(
        LanServerMetadata.modSyncManifestUrlKey,
        manifestUrl,
      ),
      MapEntry(
        LanServerMetadata.modSyncManifestSha256Key,
        raw['manifestSha256'] as String? ?? '',
      ),
      MapEntry(
        LanServerMetadata.modSyncBaseUrlKey,
        baseUrl,
      ),
    ];
  }

  String _rewriteModSyncHost(String rawUrl, String resolvedAddress) {
    if (rawUrl.isEmpty || resolvedAddress.trim().isEmpty) {
      return rawUrl;
    }
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return rawUrl;
    }
    return uri.replace(host: resolvedAddress.trim()).toString();
  }
}
