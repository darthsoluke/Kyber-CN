import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:logging/logging.dart';

class SakuraFrpDiscoveryService {
  SakuraFrpDiscoveryService({SakuraFrpApiService? apiService})
    : _apiService = apiService ?? SakuraFrpApiService();

  final SakuraFrpApiService _apiService;
  final Logger _logger = Logger('sakura_frp_discovery');

  static SakuraFrpEndpoint? parseInvite(String value) {
    final fields = value.trim().split('#mods=');
    if (fields.length > 2) return null;
    final text = fields.first;
    final mirror = fields.length == 2 ? parseModMirror(fields.last) : null;
    if (fields.length == 2 && mirror == null) return null;
    final http = text.startsWith('kyber://');
    final parts = _parseManualEndpointParts(http ? text.substring(8) : text);
    if (http && parts?.$4 != null) return null;
    if (parts == null) return null;
    if (mirror != null &&
        (http || parts.$4 != null || mirror.host == parts.$1.toLowerCase()))
      return null;
    return SakuraFrpEndpoint(
      modMirror: mirror,
      host: parts.$1,
      metadataPort: parts.$2,
      gamePort: parts.$3,
      modSyncPort: http ? parts.$2 : parts.$4,
      httpMetadata: http,
      label: parts.$1,
      source: http ? 'invite_http' : 'invite',
    );
  }

  static Uri? parseModMirror(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        !uri.hasAuthority ||
        !_isValidHost(uri.host) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !uri.host.contains('.') ||
        uri.host.endsWith('.localhost') ||
        uri.host.startsWith('127.') ||
        uri.host.startsWith('10.') ||
        uri.host.startsWith('192.168.') ||
        uri.host.startsWith('169.254.') ||
        RegExp(r'^172\.(1[6-9]|2\d|3[01])\.').hasMatch(uri.host) ||
        uri.host.endsWith('.local') ||
        uri.port < 1 ||
        uri.port > 65535 ||
        value.contains(r'\') ||
        uri.pathSegments.any((s) => s.contains('/') || s.contains(r'\')))
      return null;
    if (uri.path.endsWith('/manifest.json')) return uri;
    return uri.replace(
      pathSegments: [
        ...uri.pathSegments.where((s) => s.isNotEmpty),
        'manifest.json',
      ],
    );
  }

  static List<int> invalidManualEndpointLines(String value) {
    final invalidLines = <int>[];
    final lines = value.split(RegExp(r'\r?\n'));
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (line.isEmpty || line.startsWith('#')) {
        continue;
      }
      if (parseInvite(line) == null) {
        invalidLines.add(index + 1);
      }
    }
    return invalidLines;
  }

  static List<int> invalidNodeOverrideLines(String value) {
    final invalidLines = <int>[];
    final lines = value.split(RegExp(r'\r?\n'));
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (line.isEmpty || line.startsWith('#')) {
        continue;
      }
      final separator = line.indexOf('=');
      final nodeId = separator <= 0
          ? null
          : int.tryParse(line.substring(0, separator).trim());
      final host = separator < 0 ? '' : line.substring(separator + 1).trim();
      if (separator <= 0 ||
          separator == line.length - 1 ||
          nodeId == null ||
          nodeId <= 0 ||
          !_isValidHost(host)) {
        invalidLines.add(index + 1);
      }
    }
    return invalidLines;
  }

  Future<List<SakuraFrpEndpoint>> resolveEndpoints() async {
    if (!Preferences.sakuraFrp.enabled) {
      return const <SakuraFrpEndpoint>[];
    }

    final manualEndpoints = _parseManualEndpoints(
      Preferences.sakuraFrp.manualEndpoints,
      source: 'sakura_frp_manual',
      label: 'Manual SakuraFRP endpoint',
    );
    final cachedEndpoints = _parseManualEndpoints(
      Preferences.sakuraFrp.cachedEndpoints,
      source: 'sakura_frp_cached',
      label: 'Saved SakuraFRP endpoint',
    );
    final token = (await Preferences.sakuraFrp.readToken()).trim();
    if (token.isEmpty) {
      final storedEndpoints = _deduplicate([
        ...manualEndpoints,
        ...cachedEndpoints,
      ]);
      if (storedEndpoints.isNotEmpty) {
        _logger.info(
          'SAKURA_STAGE[resolve.stored_only] count=${storedEndpoints.length}',
        );
        return storedEndpoints;
      }

      throw const SakuraFrpApiException(
        'SakuraFRP scanning is enabled, but no API token or manual '
        'endpoints are configured.',
      );
    }

    final apiEndpoints = await _resolveApiEndpoints();
    final endpoints = <SakuraFrpEndpoint>[
      ...manualEndpoints,
      ...cachedEndpoints,
      ...apiEndpoints,
    ];

    _logger.info(
      'SAKURA_STAGE[resolve.finished] '
      'manual=${manualEndpoints.length} cached=${cachedEndpoints.length} '
      'api=${apiEndpoints.length} '
      'total=${endpoints.length}',
    );
    return _deduplicate(endpoints);
  }

  void rememberSuccessfulEndpoints(Iterable<SakuraFrpEndpoint> endpoints) {
    final current = _parseManualEndpoints(
      Preferences.sakuraFrp.cachedEndpoints,
      source: 'sakura_frp_cached',
      label: 'Saved SakuraFRP endpoint',
    );
    final merged = _deduplicate([...current, ...endpoints]);
    Preferences.sakuraFrp.cachedEndpoints = merged
        .map((endpoint) => endpoint.toEndpointLine())
        .join('\n');
    _logger.info(
      'SAKURA_STAGE[cache.update] count=${merged.length}',
    );
  }

  List<SakuraFrpEndpoint> resolveStoredEndpointsFor({
    required String host,
    int? port,
  }) {
    final endpoints = _deduplicate([
      ..._parseManualEndpoints(
        Preferences.sakuraFrp.manualEndpoints,
        source: 'sakura_frp_manual',
        label: 'Manual SakuraFRP endpoint',
      ),
      ..._parseManualEndpoints(
        Preferences.sakuraFrp.cachedEndpoints,
        source: 'sakura_frp_cached',
        label: 'Saved SakuraFRP endpoint',
      ),
    ]);
    final normalizedHost = host.toLowerCase();

    return endpoints.where((endpoint) {
      final sameHost = endpoint.host.toLowerCase() == normalizedHost;
      if (!sameHost) {
        return false;
      }

      return port == null ||
          endpoint.gamePort == port ||
          endpoint.metadataPort == port ||
          endpoint.modSyncPort == port;
    }).toList();
  }

  Future<SakuraFrpEndpoint?> resolveHostEndpointForLocalGamePort(
    int localGamePort,
  ) async {
    if (!Preferences.sakuraFrp.enabled) {
      return null;
    }

    final storedEndpoints = _deduplicate([
      ..._parseManualEndpoints(
        Preferences.sakuraFrp.manualEndpoints,
        source: 'sakura_frp_manual',
        label: 'Manual SakuraFRP endpoint',
      ),
      ..._parseManualEndpoints(
        Preferences.sakuraFrp.cachedEndpoints,
        source: 'sakura_frp_cached',
        label: 'Saved SakuraFRP endpoint',
      ),
    ]);
    final storedEndpoint = _chooseHostEndpoint(
      storedEndpoints,
      localGamePort,
      allowUnmapped: true,
    );

    if ((await Preferences.sakuraFrp.readToken()).trim().isEmpty) {
      _logger.info(
        'SAKURA_STAGE[host.resolve.stored_only] '
        'localGamePort=$localGamePort found=${storedEndpoint != null}',
      );
      return storedEndpoint;
    }

    try {
      final apiEndpoint = _chooseHostEndpoint(
        await _resolveApiEndpoints(),
        localGamePort,
        allowUnmapped: false,
      );
      if (apiEndpoint != null) {
        return apiEndpoint;
      }
    } on Object catch (error, stackTrace) {
      if (storedEndpoint == null) {
        rethrow;
      }
      _logger
        ..warning(
          'SAKURA_STAGE[host.resolve.api_failed_using_stored] '
          'localGamePort=$localGamePort error=$error',
        )
        ..finer(stackTrace.toString());
    }

    return storedEndpoint;
  }

  SakuraFrpEndpoint? _chooseHostEndpoint(
    List<SakuraFrpEndpoint> endpoints,
    int localGamePort, {
    required bool allowUnmapped,
  }) {
    for (final endpoint in endpoints) {
      if (endpoint.localGamePort == localGamePort &&
          endpoint.modSyncPort != null) {
        return endpoint;
      }
    }

    for (final endpoint in endpoints) {
      if (endpoint.localGamePort == localGamePort) {
        return endpoint;
      }
    }

    for (final endpoint in endpoints) {
      if (endpoint.gamePort == localGamePort && endpoint.modSyncPort != null) {
        return endpoint;
      }
    }

    for (final endpoint in endpoints) {
      if (endpoint.gamePort == localGamePort) {
        return endpoint;
      }
    }

    if (!allowUnmapped) {
      return null;
    }

    return endpoints.isEmpty ? null : endpoints.first;
  }

  Future<List<SakuraFrpEndpoint>> _resolveApiEndpoints() async {
    _logger.info('SAKURA_STAGE[api.resolve.start]');
    final nodes = await _apiService.listNodes();
    final tunnels = await _apiService.listTunnels();
    final overrides = _parseNodeHostOverrides(
      Preferences.sakuraFrp.nodeHostOverrides,
    );
    final endpoints = <SakuraFrpEndpoint>[];

    final grouped = <int, List<SakuraFrpTunnel>>{};
    for (final tunnel in tunnels.where(
      (item) => item.isUsableUdp || item.isUsableTcp,
    )) {
      grouped.putIfAbsent(tunnel.node, () => <SakuraFrpTunnel>[]).add(tunnel);
    }

    for (final entry in grouped.entries) {
      final nodeId = entry.key;
      final host = overrides[nodeId] ?? nodes[nodeId]?.host ?? '';
      if (host.isEmpty) {
        _logger.warning(
          'SAKURA_STAGE[api.node.skip] node=$nodeId reason=missing_host',
        );
        continue;
      }

      bool isDiscovery(SakuraFrpTunnel tunnel) =>
          tunnel.localPort == LanServerProtocol.discoveryPort ||
          (LanServerProtocol.discoveryPorts.contains(tunnel.localPort) &&
              tunnel.name == 'Kyber_discovery_${tunnel.localPort}');
      final metadataTunnels = entry.value
          .where(
            (tunnel) => tunnel.isUsableUdp && isDiscovery(tunnel),
          )
          .toList();
      final gameTunnels = entry.value
          .where(
            (tunnel) => tunnel.isUsableUdp && !isDiscovery(tunnel),
          )
          .toList();
      if (gameTunnels.isEmpty) {
        _logger.warning(
          'SAKURA_STAGE[api.node.skip] node=$nodeId host=$host '
          'reason=missing_game_udp',
        );
        continue;
      }

      final modSyncTunnels = entry.value
          .where(
            (tunnel) =>
                tunnel.isUsableTcp &&
                (tunnel.localPort == LanServerProtocol.defaultModSyncPort ||
                    tunnel.name == 'Kyber_tcp_${tunnel.localPort}'),
          )
          .toList();

      for (final gameTunnel in gameTunnels) {
        final metadataTunnel = _chooseMetadataTunnel(
          metadataTunnels,
          gameTunnel,
        );
        if (metadataTunnel == null) {
          final shared = _chooseModSyncTunnel(modSyncTunnels, gameTunnel);
          if (shared != null &&
              nodes[nodeId]?.mainland == false &&
              gameTunnel.name == 'Kyber_udp_${gameTunnel.localPort}' &&
              shared.name == 'Kyber_tcp_${shared.localPort}') {
            endpoints.add(
              SakuraFrpEndpoint(
                host: host,
                metadataPort: shared.remotePort!,
                gamePort: gameTunnel.remotePort!,
                modSyncPort: shared.remotePort,
                httpMetadata: true,
                localGamePort: gameTunnel.localPort,
                label: gameTunnel.name,
                source: 'invite_http',
              ),
            );
            continue;
          }
          _logger.warning(
            'SAKURA_STAGE[api.game.skip] node=$nodeId game=${gameTunnel.id} '
            'reason=ambiguous_metadata_tunnel',
          );
          continue;
        }
        final modSyncTunnel = _chooseModSyncTunnel(
          modSyncTunnels,
          gameTunnel,
        );
        final metadataPort = metadataTunnel.remotePort;
        final gamePort = gameTunnel.remotePort;
        if (metadataPort == null || gamePort == null) {
          continue;
        }

        endpoints.add(
          SakuraFrpEndpoint(
            host: host,
            metadataPort: metadataPort,
            gamePort: gamePort,
            localGamePort: gameTunnel.localPort,
            modSyncPort: modSyncTunnel?.remotePort,
            label: gameTunnel.name.isNotEmpty
                ? gameTunnel.name
                : 'SakuraFRP tunnel ${gameTunnel.id}',
            source: 'sakura_frp_api',
          ),
        );
      }
    }

    _logger.info(
      'SAKURA_STAGE[api.resolve.finished] '
      'nodes=${nodes.length} tunnels=${tunnels.length} '
      'endpoints=${endpoints.length}',
    );
    return endpoints;
  }

  SakuraFrpTunnel? _chooseMetadataTunnel(
    List<SakuraFrpTunnel> metadataTunnels,
    SakuraFrpTunnel gameTunnel,
  ) {
    return _chooseCompanionTunnel(metadataTunnels, gameTunnel);
  }

  SakuraFrpTunnel? _chooseModSyncTunnel(
    List<SakuraFrpTunnel> modSyncTunnels,
    SakuraFrpTunnel gameTunnel,
  ) {
    return _chooseCompanionTunnel(modSyncTunnels, gameTunnel);
  }

  SakuraFrpTunnel? _chooseCompanionTunnel(
    List<SakuraFrpTunnel> candidates,
    SakuraFrpTunnel gameTunnel,
  ) {
    if (candidates.isEmpty) {
      return null;
    }
    if (candidates.length == 1) {
      return candidates.single;
    }

    final gameGroup = _tunnelGroupKey(gameTunnel.name);
    if (gameGroup.isEmpty) {
      return null;
    }
    final matches = candidates
        .where((candidate) => _tunnelGroupKey(candidate.name) == gameGroup)
        .toList(growable: false);
    return matches.length == 1 ? matches.single : null;
  }

  String _tunnelGroupKey(String name) {
    const roleTokens = {
      'game',
      'server',
      'host',
      'udp',
      'tcp',
      'metadata',
      'meta',
      'scan',
      'discovery',
      'mod',
      'mods',
      'sync',
      'download',
    };
    return name
        .trim()
        .toLowerCase()
        .replaceAll(RegExp('[^a-z0-9]+'), ' ')
        .split(' ')
        .where((token) => token.isNotEmpty && !roleTokens.contains(token))
        .join('-');
  }

  List<SakuraFrpEndpoint> _parseManualEndpoints(
    String value, {
    required String source,
    required String label,
  }) {
    final endpoints = <SakuraFrpEndpoint>[];
    final lines = value
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'));

    for (final line in lines) {
      final endpoint = _parseManualEndpoint(
        line,
        source: source,
        label: label,
      );
      if (endpoint == null) {
        _logger.warning(
          'SAKURA_STAGE[manual.skip] line="$line" reason=invalid_format',
        );
        continue;
      }
      endpoints.add(endpoint);
    }

    return endpoints;
  }

  SakuraFrpEndpoint? _parseManualEndpoint(
    String line, {
    required String source,
    required String label,
  }) {
    if (line.startsWith('kyber://') || line.contains('#mods='))
      return parseInvite(line);
    final parsed = _parseManualEndpointParts(line);
    if (parsed == null) {
      return null;
    }

    return SakuraFrpEndpoint(
      host: parsed.$1,
      metadataPort: parsed.$2,
      gamePort: parsed.$3,
      modSyncPort: parsed.$4,
      label: label,
      source: source,
    );
  }

  static (String, int, int, int?)? _parseManualEndpointParts(String line) {
    final parts = line.split(RegExp(r'\s*(?:->|=)\s*'));
    if (parts.length != 2 && parts.length != 3) {
      return null;
    }

    final hostAndMetadata = _splitHostPort(parts[0]);
    final gamePort = int.tryParse(parts[1]);
    final modSyncPort = parts.length == 3 ? int.tryParse(parts[2]) : null;
    if (hostAndMetadata == null || !_isValidPort(gamePort)) {
      return null;
    }
    if (parts.length == 3 && !_isValidPort(modSyncPort)) {
      return null;
    }

    return (
      hostAndMetadata.$1,
      hostAndMetadata.$2,
      gamePort!,
      modSyncPort,
    );
  }

  static (String, int)? _splitHostPort(String value) {
    final index = value.lastIndexOf(':');
    if (index <= 0 || index == value.length - 1) {
      return null;
    }

    final host = value.substring(0, index).trim();
    final port = int.tryParse(value.substring(index + 1).trim());
    if (!_isValidHost(host) || !_isValidPort(port)) {
      return null;
    }

    return (host, port!);
  }

  Map<int, String> _parseNodeHostOverrides(String value) {
    final overrides = <int, String>{};
    final lines = value
        .split(RegExp(r'[\r\n]+'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty && !line.startsWith('#'));

    for (final line in lines) {
      final index = line.indexOf('=');
      if (index <= 0 || index == line.length - 1) {
        continue;
      }

      final nodeId = int.tryParse(line.substring(0, index).trim());
      final host = line.substring(index + 1).trim();
      if (nodeId != null && nodeId > 0 && _isValidHost(host)) {
        overrides[nodeId] = host;
      }
    }

    return overrides;
  }

  List<SakuraFrpEndpoint> _deduplicate(List<SakuraFrpEndpoint> endpoints) {
    final byKey = <String, SakuraFrpEndpoint>{};
    for (final endpoint in endpoints) {
      final key =
          '${endpoint.host}:${endpoint.metadataPort}:'
          '${endpoint.gamePort}';
      final current = byKey[key];
      if (current == null || _isBetterEndpoint(endpoint, current)) {
        byKey[key] = endpoint;
      }
    }
    return byKey.values.toList();
  }

  bool _isBetterEndpoint(
    SakuraFrpEndpoint candidate,
    SakuraFrpEndpoint current,
  ) {
    if (candidate.modMirror != null && current.modMirror == null) return true;
    if (candidate.modMirror == null && current.modMirror != null) return false;
    if (candidate.modSyncPort != null && current.modSyncPort == null) {
      return true;
    }
    if (candidate.modSyncPort == null && current.modSyncPort != null) {
      return false;
    }
    if (candidate.localGamePort != null && current.localGamePort == null) {
      return true;
    }
    return false;
  }

  static bool _isValidPort(int? port) =>
      port != null && port > 0 && port <= 65535;

  static bool _isValidHost(String host) {
    if (host.isEmpty ||
        host.contains(RegExp(r'\s')) ||
        host.contains('/') ||
        host.contains(':')) {
      return false;
    }
    return RegExp(
      r'^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$',
    ).hasMatch(host);
  }
}

class SakuraFrpEndpoint {
  const SakuraFrpEndpoint({
    required this.host,
    required this.metadataPort,
    required this.gamePort,
    required this.label,
    required this.source,
    this.localGamePort,
    this.modSyncPort,
    this.httpMetadata = false,
    this.modMirror,
  });

  final String host;
  final int metadataPort;
  final int gamePort;
  final String label;
  final String source;
  final int? localGamePort;
  final int? modSyncPort;
  final bool httpMetadata;
  final Uri? modMirror;

  String? get modSyncBaseUrl =>
      modSyncPort == null ? null : 'http://$host:$modSyncPort';

  String toEndpointLine() {
    if (httpMetadata) return 'kyber://$host:$metadataPort->$gamePort';
    final modSyncSuffix = modSyncPort == null ? '' : '->$modSyncPort';
    final mirror = modMirror == null ? '' : '#mods=$modMirror';
    return '$host:$metadataPort->$gamePort$modSyncSuffix$mirror';
  }
}
