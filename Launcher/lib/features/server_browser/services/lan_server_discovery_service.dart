import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_factory.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:logging/logging.dart';

class LanServerDiscoveryService {
  final Logger _logger = Logger('lan_server_discovery');
  final LanServerFactory _factory = LanServerFactory();

  Future<List<Server>> discover({
    Duration timeout = const Duration(seconds: 2),
  }) async {
    _logger.info(
      'DIRECT_STAGE[discovery.local.start] timeoutMs=${timeout.inMilliseconds}',
    );

    final servers = await _collectResponses(
      targets: [
        for (final port in LanServerProtocol.discoveryPorts) ...[
          _ProbeTarget(InternetAddress('255.255.255.255'), port),
          _ProbeTarget(InternetAddress.loopbackIPv4, port),
        ],
      ],
      timeout: timeout,
      mode: _DiscoveryMode.local,
    );

    _logger.info(
      'DIRECT_STAGE[discovery.local.finished] count=${servers.length}',
    );
    return servers;
  }

  Future<Server> discoverEndpoint({
    required String host,
    required int expectedGamePort,
    int? metadataPort,
    bool requiresPasswordOverride = false,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    _logger.info(
      'DIRECT_STAGE[discovery.endpoint.start] '
      'host=$host expectedGamePort=$expectedGamePort '
      'timeoutMs=${timeout.inMilliseconds}',
    );

    final server = await discoverHost(
      host: host,
      timeout: timeout,
      metadataPort: metadataPort,
      expectedGamePort: expectedGamePort,
    );
    if (server.port != expectedGamePort) {
      throw StateError(
        'Dedicated server metadata responded from $host, but advertised game '
        'port ${server.port} does not match requested port $expectedGamePort.',
      );
    }

    if (requiresPasswordOverride && !server.requiresPassword) {
      throw StateError(
        'Direct connect marked the server as password protected, but the '
        'dedicated metadata says it does not require a password.',
      );
    }

    _logger.info(
      'DIRECT_STAGE[discovery.endpoint.finished] '
      'id=${server.id} ip=${server.ip} port=${server.port} '
      'mods=${server.mods.length}',
    );
    return server;
  }

  Future<Server> discoverPublicAddress({
    required String host,
    required int? gamePort,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (gamePort == null) {
      return discoverHost(host: host, timeout: timeout);
    }

    final metadataPorts = _candidateMetadataPorts(gamePort);
    final destination = await _resolveTarget(host);
    if (destination.isLoopback ||
        destination.isLinkLocal ||
        destination.rawAddress[0] == 10 ||
        (destination.rawAddress[0] == 192 &&
            destination.rawAddress[1] == 168) ||
        (destination.rawAddress[0] == 172 &&
            destination.rawAddress[1] >= 16 &&
            destination.rawAddress[1] <= 31)) {
      return discoverEndpoint(
        host: host,
        expectedGamePort: gamePort,
        timeout: timeout,
      );
    }
    StackTrace? lastStackTrace;

    _logger.info(
      'DIRECT_STAGE[discovery.public.start] '
      'host=$host gamePort=$gamePort metadataCandidates=$metadataPorts '
      'timeoutMs=${timeout.inMilliseconds}',
    );

    for (final metadataPort in metadataPorts) {
      try {
        final server = await discoverExternalEndpoint(
          host: host,
          metadataPort: metadataPort,
          gamePort: gamePort,
          source: 'direct_public_query',
          timeout: timeout,
        );
        _logger.info(
          'DIRECT_STAGE[discovery.public.accepted] '
          'host=$host metadataPort=$metadataPort gamePort=$gamePort '
          'serverId=${server.id}',
        );
        return server;
      } on Object catch (error, stackTrace) {
        lastStackTrace = stackTrace;
        _logger
          ..warning(
            'DIRECT_STAGE[discovery.public.candidate_failed] '
            'host=$host metadataPort=$metadataPort gamePort=$gamePort '
            'error=$error',
          )
          ..finer(stackTrace.toString());
      }
    }

    Error.throwWithStackTrace(
      StateError(
        'No KYBER metadata response for $host:$gamePort. If this is a '
        'SakuraFRP server, ask the host to expose a second UDP metadata '
        'tunnel to local port $discoveryPort, preferably using the game '
        'public port plus or minus 1.',
      ),
      lastStackTrace ?? StackTrace.current,
    );
  }

  Future<Server> discoverHost({
    required String host,
    int? metadataPort,
    int? expectedGamePort,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    _logger.info(
      'DIRECT_STAGE[discovery.host.start] '
      'host=$host timeoutMs=${timeout.inMilliseconds}',
    );

    final target = await _resolveTarget(host);
    final servers = await _collectResponses(
      targets: [
        for (final port
            in metadataPort == null
                ? LanServerProtocol.discoveryPorts
                : [metadataPort])
          _ProbeTarget(target, port),
      ],
      timeout: timeout,
      mode: _DiscoveryMode.endpoint,
      expectedGamePort: expectedGamePort,
    );

    if (servers.isEmpty) {
      throw StateError(
        'No dedicated server metadata response from $host:$discoveryPort. '
        'Open UDP $discoveryPort on the host, router, and cloud firewall.',
      );
    }

    final server = servers.first;
    _logger.info(
      'DIRECT_STAGE[discovery.host.finished] '
      'id=${server.id} ip=${server.ip} port=${server.port} '
      'mods=${server.mods.length}',
    );
    return server;
  }

  List<int> _candidateMetadataPorts(int gamePort) {
    final candidates = <int>[
      discoveryPort,
      gamePort + 1,
      gamePort - 1,
      gamePort,
    ];
    return candidates
        .where((port) => port > 0 && port <= 65535)
        .fold<List<int>>(
          <int>[],
          (unique, port) => unique.contains(port) ? unique : [...unique, port],
        );
  }

  Future<Server> discoverSakuraEndpoint(SakuraFrpEndpoint endpoint) async {
    final room = await discoverExternalEndpoint(
      host: endpoint.host,
      metadataPort: endpoint.metadataPort,
      gamePort: endpoint.gamePort,
      source: endpoint.httpMetadata ? 'invite_http' : endpoint.source,
      publicModSyncBaseUrl: endpoint.modSyncBaseUrl,
    );
    if (endpoint.modMirror != null) {
      if (room.meta[LanServerMetadata.modPackageKey] != '1') {
        throw const FormatException('Room has no mod manifest');
      }
      room.meta[LanServerMetadata.modMirrorKey] = endpoint.modMirror.toString();
    }
    return room;
  }

  Future<Server> discoverExternalEndpoint({
    required String host,
    required int metadataPort,
    required int gamePort,
    required String source,
    String? publicModSyncBaseUrl,
    Duration timeout = const Duration(seconds: 2),
  }) async {
    _logger.info(
      'SAKURA_STAGE[discovery.endpoint.start] '
      'host=$host metadataPort=$metadataPort gamePort=$gamePort '
      'source=$source timeoutMs=${timeout.inMilliseconds}',
    );

    if (source == 'invite_http') {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 5);
      try {
        final uri = Uri(
          scheme: 'http',
          host: host,
          port: metadataPort,
          path: '/room.json',
        );
        final request = await client.getUrl(uri);
        request.followRedirects = false;
        final response = await request.close().timeout(
          const Duration(seconds: 8),
        );
        if (response.statusCode != 200)
          throw StateError('No KYBER metadata response');
        final bytes = <int>[];
        await for (final chunk in response.timeout(timeout)) {
          if (bytes.length + chunk.length > 65536)
            throw const FormatException('Invalid room size');
          bytes.addAll(chunk);
        }
        final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
        if (data['protocol'] != LanServerProtocol.discoveryProtocol ||
            data['authMode'] != 'offline' ||
            data['modSync']?['enabled'] != true) {
          throw const FormatException('Invalid room metadata');
        }
        return _factory.fromExternalMetadata(
          _withPublicModSyncBaseUrl(data, 'http://$host:$metadataPort'),
          address: host,
          gamePort: gamePort,
          stage: source,
        );
      } finally {
        client.close(force: true);
      }
    }
    final target = await _resolveTarget(host);
    final servers = await _collectResponses(
      targets: [_ProbeTarget(target, metadataPort)],
      timeout: timeout,
      mode: _DiscoveryMode.endpoint,
      externalAddress: host,
      externalGamePort: gamePort,
      externalStage: source,
      publicModSyncBaseUrl: publicModSyncBaseUrl,
    );

    if (servers.isEmpty) {
      throw StateError(
        'No KYBER metadata response from SakuraFRP endpoint '
        '$host:$metadataPort. Expose UDP $discoveryPort through SakuraFRP '
        'and keep the BFII host-server process running.',
      );
    }

    final server = servers.first;
    _logger.info(
      'SAKURA_STAGE[discovery.endpoint.finished] '
      'id=${server.id} ip=${server.ip} port=${server.port} '
      'mods=${server.mods.length}',
    );
    return server;
  }

  Future<InternetAddress> _resolveTarget(String host) async {
    final addresses = await InternetAddress.lookup(host);
    for (final address in addresses) {
      if (address.type == InternetAddressType.IPv4) {
        return address;
      }
    }

    throw StateError('No IPv4 address found for $host.');
  }

  Map<String, dynamic> _withPublicModSyncBaseUrl(
    Map<String, dynamic> metadata,
    String? publicBaseUrl,
  ) {
    final normalizedBaseUrl = publicBaseUrl?.trim().replaceFirst(
      RegExp(r'/+$'),
      '',
    );
    if (normalizedBaseUrl == null || normalizedBaseUrl.isEmpty) {
      return metadata;
    }

    final rawModSync = metadata['modSync'];
    if (rawModSync is! Map) {
      return metadata;
    }

    final modSync =
        <String, dynamic>{
            for (final entry in rawModSync.entries)
              if (entry.key is String) entry.key as String: entry.value,
          }
          ..['baseUrl'] = normalizedBaseUrl
          ..['manifestUrl'] = '$normalizedBaseUrl/manifest.json';
    return <String, dynamic>{
      ...metadata,
      'modSync': modSync,
    };
  }

  Future<List<Server>> _collectResponses({
    required List<_ProbeTarget> targets,
    required Duration timeout,
    required _DiscoveryMode mode,
    int? expectedGamePort,
    String? externalAddress,
    int? externalGamePort,
    String externalStage = 'direct',
    String? publicModSyncBaseUrl,
  }) async {
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? subscription;
    final discovered = <String, Server>{};
    final direct =
        mode == _DiscoveryMode.endpoint &&
        (targets.length == 1 || expectedGamePort != null);
    final received = Completer<void>();
    final probeNonce = _newProbeNonce();

    try {
      final discoverySocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
      );
      socket = discoverySocket
        ..broadcastEnabled = true
        ..readEventsEnabled = true;
      _logger.info(
        'DIRECT_STAGE[discovery.socket.bound] '
        'local=${socket.address.address}:${socket.port} '
        'broadcast=${socket.broadcastEnabled}',
      );

      subscription = socket.listen((event) {
        if (event != RawSocketEvent.read) {
          return;
        }

        Datagram? datagram;
        while ((datagram = socket!.receive()) != null) {
          try {
            final sender = datagram!;
            if (!targets.any(
              (target) =>
                  target.port == sender.port &&
                  (mode == _DiscoveryMode.local ||
                      target.address == sender.address),
            )) {
              continue;
            }
            final payload = utf8.decode(sender.data, allowMalformed: true);
            _logger.fine(
              'DIRECT_STAGE[discovery.response.received] '
              'from=${datagram.address.address}:${datagram.port} '
              'bytes=${datagram.data.length}',
            );
            final decoded = jsonDecode(payload);
            if (decoded is! Map<String, dynamic>) {
              _logger.fine(
                'DIRECT_STAGE[discovery.response.ignored] reason=not_json_map',
              );
              continue;
            }

            if (decoded['protocol'] != LanServerProtocol.discoveryProtocol) {
              _logger.fine(
                'DIRECT_STAGE[discovery.response.ignored] '
                'reason=protocol_mismatch protocol=${decoded['protocol']}',
              );
              continue;
            }

            final rawModSync = decoded['modSync'];
            if (expectedGamePort != null &&
                decoded['port'] != expectedGamePort) {
              continue;
            }
            final modSyncEnabled =
                rawModSync is Map && rawModSync['enabled'] == true;
            if (modSyncEnabled && decoded['probeNonce'] != probeNonce) {
              _logger.fine(
                'DIRECT_STAGE[discovery.response.ignored] '
                'reason=probe_nonce_mismatch',
              );
              continue;
            }

            final localModsOnly =
                (externalStage == 'invite' ||
                    externalStage.startsWith('sakura_')) &&
                publicModSyncBaseUrl == null;
            final normalizedMetadata = localModsOnly
                ? <String, dynamic>{
                    ...decoded,
                    'modSync': {
                      'enabled': false,
                      if (modSyncEnabled)
                        'manifestSha256': rawModSync['manifestSha256'],
                    },
                  }
                : _withPublicModSyncBaseUrl(decoded, publicModSyncBaseUrl);
            final server = mode == _DiscoveryMode.endpoint
                ? externalAddress == null || externalGamePort == null
                      ? _factory.fromDirectMetadata(
                          normalizedMetadata,
                          datagram.address.address,
                        )
                      : _factory.fromExternalMetadata(
                          normalizedMetadata,
                          address: externalAddress,
                          gamePort: externalGamePort,
                          stage: externalStage,
                        )
                : _factory.fromDiscovery(
                    normalizedMetadata,
                    datagram.address.address,
                  );
            if (localModsOnly && modSyncEnabled && server.mods.isNotEmpty) {
              server.meta[LanServerMetadata.modPackageKey] = '1';
            }
            final existing = discovered[server.id];
            if (existing == null ||
                (existing.ip == InternetAddress.loopbackIPv4.address &&
                    server.ip != InternetAddress.loopbackIPv4.address)) {
              discovered[server.id] = server;
              if (direct && !received.isCompleted) received.complete();
              _logger.info(
                'DIRECT_STAGE[discovery.server.accepted] '
                'id=${server.id} ip=${server.ip} port=${server.port} '
                'name=${server.name} replaced=${existing != null}',
              );
            } else {
              _logger.fine(
                'DIRECT_STAGE[discovery.server.duplicate] '
                'id=${server.id} existingIp=${existing.ip} '
                'candidateIp=${server.ip}',
              );
            }
          } on Object catch (error, stackTrace) {
            _logger
              ..fine(
                'DIRECT_STAGE[discovery.response.parse_error] error=$error',
              )
              ..finer(stackTrace.toString());
          }
        }
      });

      final correlatedProbe = utf8.encode(
        '${LanServerProtocol.discoveryProbe}:$probeNonce',
      );
      final legacyProbe = utf8.encode(LanServerProtocol.discoveryProbe);
      for (final target in targets) {
        final sent = socket.send(
          correlatedProbe,
          target.address,
          target.port,
        );
        _logger.info(
          'DIRECT_STAGE[discovery.probe.sent] '
          'target=${target.address.address}:${target.port} bytes=$sent '
          'correlated=1',
        );
        socket.send(legacyProbe, target.address, target.port);
      }

      if (direct) {
        final retry = Timer.periodic(timeout ~/ 3, (_) {
          if (received.isCompleted) return;
          for (final target in targets) {
            discoverySocket.send(correlatedProbe, target.address, target.port);
          }
        });
        try {
          await received.future.timeout(timeout, onTimeout: () {});
        } finally {
          retry.cancel();
        }
      } else {
        await Future<void>.delayed(timeout);
      }
    } on Object catch (error, stackTrace) {
      _logger
        ..warning('DIRECT_STAGE[discovery.error] error=$error')
        ..finer(stackTrace.toString());
      rethrow;
    } finally {
      await subscription?.cancel();
      socket?.close();
      _logger.fine(
        'DIRECT_STAGE[discovery.socket.closed]',
      );
    }

    final servers = discovered.values.toList()
      ..sort((a, b) {
        if (a.playerCount != b.playerCount) {
          return b.playerCount.compareTo(a.playerCount);
        }

        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });

    return servers;
  }

  static const int discoveryPort = LanServerProtocol.discoveryPort;

  static String _newProbeNonce() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }
}

enum _DiscoveryMode { local, endpoint }

class _ProbeTarget {
  const _ProbeTarget(this.address, this.port);

  final InternetAddress address;
  final int port;
}
