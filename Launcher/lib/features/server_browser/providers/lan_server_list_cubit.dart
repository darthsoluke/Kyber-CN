import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/routing/app_router.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber_launcher/features/server_browser/helpers/lan_server_helper.dart';
import 'package:kyber_launcher/features/server_browser/models/server_filter.dart';
import 'package:kyber_launcher/features/server_browser/models/server_list_state.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:logging/logging.dart';

const _pageLimit = 12;

class LanServerListCubit extends Cubit<ServerListState> {
  LanServerListCubit({
    LanServerDiscoveryService? discoveryService,
    SakuraFrpDiscoveryService? sakuraFrpDiscoveryService,
  }) : _discoveryService = discoveryService ?? LanServerDiscoveryService(),
       _sakuraFrpDiscoveryService =
           sakuraFrpDiscoveryService ?? SakuraFrpDiscoveryService(),
       super(const ServerListInitial()) {
    filter = ServerFilter();
    emit(const ServerListLoading());
    unawaited(loadServers());

    _updateTimer = Timer.periodic(const Duration(seconds: 12), (timer) {
      final route = router.routeInformationProvider.value.uri.toString();
      if (!route.startsWith('/home')) {
        _needsUpdate = true;
        return;
      }

      unawaited(loadServers());
    });
  }

  final LanServerDiscoveryService _discoveryService;
  final SakuraFrpDiscoveryService _sakuraFrpDiscoveryService;
  final Logger _logger = Logger('lan_server_list');

  bool _needsUpdate = false;
  int _page = 1;
  List<Server> _allServers = const <Server>[];
  late Timer _updateTimer;
  Future<void>? _loadOperation;
  Timer? _queryProbeTimer;
  _DirectEndpointQuery? _target;
  Future<void>? _probeOperation;
  Server? _queryServer;

  late ServerFilter filter;

  @override
  Future<void> close() async {
    _queryProbeTimer?.cancel();
    _updateTimer.cancel();
    await super.close();
  }

  void checkUpdate() {
    if (_needsUpdate) {
      unawaited(loadServers());
      _needsUpdate = false;
    }
  }

  void setQuery(String value) {
    final query = value.trim();
    if (query == (filter.query ?? '')) {
      return;
    }

    filter = filter.copyWith()..query = query.isEmpty ? null : query;
    _page = 1;
    _queryProbeTimer?.cancel();
    _target = _DirectEndpointQuery.tryParse(query);
    _probeOperation = null;
    _queryServer = null;
    if (_target != null) {
      _queryProbeTimer = Timer(
        const Duration(milliseconds: 450),
        () => unawaited(loadServers()),
      );
    }
    _emitFilteredResults();
  }

  void nextPage() {
    if (state is! ServerListLoaded) {
      return;
    }

    final current = state as ServerListLoaded;
    if (current.page + 1 > current.pages) {
      return;
    }

    _page = current.page + 1;
    _emitFilteredResults();
  }

  void previousPage() {
    if (state is! ServerListLoaded) {
      return;
    }

    final current = state as ServerListLoaded;
    if (current.page - 1 < 1) {
      return;
    }

    _page = current.page - 1;
    _emitFilteredResults();
  }

  Future<void> loadServers() {
    _queryProbeTimer?.cancel();
    final target = _target;
    if (target != null) {
      return _probeOperation ??= _probe(target);
    }
    return _loadLobby();
  }

  Future<void> _loadLobby() {
    final activeOperation = _loadOperation;
    if (activeOperation != null) {
      return activeOperation;
    }

    late final Future<void> operation;
    operation = _refreshServers().whenComplete(() {
      if (identical(_loadOperation, operation)) {
        _loadOperation = null;
      }
    });
    _loadOperation = operation;
    return operation;
  }

  Future<void> _refreshServers() async {
    final hasLoadedSnapshot = state is ServerListLoaded;
    if (!hasLoadedSnapshot && state is! ServerListLoading) {
      emit(ServerListLoading(page: _page, pages: state.pages, filter: filter));
    }
    _needsUpdate = false;

    try {
      final servers = await _discoveryService.discover();
      final sakuraServers = await _discoverSakuraServers();
      if (isClosed) {
        return;
      }
      _allServers = _mergeServers([...servers, ...sakuraServers]);
      LanServerHelper.rememberAll(
        _allServers.where((server) => server.id != _queryServer?.id),
      );
      if (_target?.invite != null) return;
      _emitFilteredResults();
    } on Object catch (error, stackTrace) {
      if (isClosed) {
        return;
      }
      if (state is ServerListLoaded) {
        _logger
          ..warning(
            'LAN_STAGE[list.refresh.failed_retaining_snapshot] error=$error',
          )
          ..finer(stackTrace.toString());
        return;
      }
      emit(ServerListError(FailureArea.discovery.describe(error)));
    }
  }

  Future<List<Server>> _discoverSakuraServers() async {
    late final List<SakuraFrpEndpoint> endpoints;
    try {
      endpoints = await _sakuraFrpDiscoveryService.resolveEndpoints();
    } on Object catch (error, stackTrace) {
      _logger
        ..warning('SAKURA_STAGE[list.resolve.failed] error=$error')
        ..finer(stackTrace.toString());
      return const <Server>[];
    }

    if (endpoints.isEmpty) {
      return const <Server>[];
    }

    final servers = <Server>[];
    final acceptedEndpoints = <SakuraFrpEndpoint>[];
    for (final endpoint in endpoints) {
      try {
        final server = await _discoveryService.discoverSakuraEndpoint(endpoint);
        servers.add(server);
        acceptedEndpoints.add(endpoint);
        _logger.info(
          'SAKURA_STAGE[list.endpoint.accepted] '
          'host=${endpoint.host} metadataPort=${endpoint.metadataPort} '
          'gamePort=${endpoint.gamePort} serverId=${server.id}',
        );
      } on Object catch (error, stackTrace) {
        _logger
          ..warning(
            'SAKURA_STAGE[list.endpoint.failed] '
            'host=${endpoint.host} metadataPort=${endpoint.metadataPort} '
            'gamePort=${endpoint.gamePort} error=$error',
          )
          ..finer(stackTrace.toString());
      }
    }

    if (acceptedEndpoints.isNotEmpty) {
      _sakuraFrpDiscoveryService.rememberSuccessfulEndpoints(
        acceptedEndpoints,
      );
    }

    return servers;
  }

  Future<void> _probe(_DirectEndpointQuery target) async {
    if (target.invite == null) unawaited(_loadLobby());
    try {
      final server = await LanServerHelper.discoverAddress(
        address: target.host,
        port: target.port,
        invite: target.invite,
        discoveryService: _discoveryService,
        sakuraFrpDiscoveryService: _sakuraFrpDiscoveryService,
      );
      if (isClosed || target != _target) return;
      _queryServer = server;
      LanServerHelper.remember(server);
      _emitFilteredResults();
    } on Object catch (error, stackTrace) {
      if (isClosed || target != _target) return;
      if (target.invite != null) {
        _queryServer = null;
        emit(ServerListError(FailureArea.discovery.describe(error)));
      }
      _logger
        ..warning(
          'DIRECT_STAGE[list.query_probe.failed] '
          'host=${target.host} port=${target.port ?? 0} error=$error',
        )
        ..finer(stackTrace.toString());
    } finally {
      if (target == _target) _probeOperation = null;
    }
  }

  void _emitFilteredResults() {
    final normalized = filter.query?.toLowerCase() ?? '';
    final target = _target;
    final result = _queryServer;
    final filtered = <Server>[
      if (result != null) result,
      if (target?.invite == null)
        for (final server in _allServers)
          if (server.id != result?.id &&
              (normalized.isEmpty ||
                  target?.matches(server) == true ||
                  server.name.toLowerCase().contains(normalized) ||
                  server.creator.toLowerCase().contains(normalized) ||
                  server.ip.toLowerCase().contains(normalized)))
            server,
    ];

    final pages = (filtered.length / _pageLimit).ceil();
    if (_page > pages && pages > 0) {
      _page = pages;
    }

    final paginated = pages == 0
        ? const <Object>[]
        : filtered.skip((_page - 1) * _pageLimit).take(_pageLimit).toList();

    emit(
      ServerListLoaded(
        servers: paginated,
        page: pages == 0 ? 1 : _page,
        pages: pages == 0 ? 1 : pages,
        filter: filter,
      ),
    );
  }

  List<Server> _mergeServers(List<Server> servers) {
    final merged = <String, Server>{};
    for (final server in servers) {
      merged[server.id] = server;
    }
    return merged.values.toList();
  }
}

class _DirectEndpointQuery {
  const _DirectEndpointQuery({
    required this.host,
    required this.port,
    this.invite,
  });

  final String host;
  final int? port;
  final SakuraFrpEndpoint? invite;

  bool matches(Server server) =>
      server.ip.toLowerCase() == host.toLowerCase() &&
      (port == null || server.port == port);

  static _DirectEndpointQuery? tryParse(String query) {
    final invite = SakuraFrpDiscoveryService.parseInvite(query);
    if (invite != null) {
      return _DirectEndpointQuery(
        host: invite.host,
        port: invite.gamePort,
        invite: invite,
      );
    }
    if (query.isEmpty || query.contains(RegExp(r'[\s=>/]'))) {
      return null;
    }

    var host = query;
    int? port;
    if (query.contains(':')) {
      final index = query.lastIndexOf(':');
      host = query.substring(0, index).trim();
      port = int.tryParse(query.substring(index + 1).trim());
      if (host.isEmpty || port == null || port <= 0 || port > 65535) {
        return null;
      }
    }

    if (!_looksLikeNetworkHost(host)) {
      return null;
    }

    return _DirectEndpointQuery(host: host, port: port);
  }

  static bool _looksLikeNetworkHost(String host) {
    final lower = host.toLowerCase();
    if (lower == 'localhost' || lower.endsWith('.local')) {
      return true;
    }

    final ipv4 = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$');
    if (ipv4.hasMatch(host)) {
      return true;
    }

    return host.contains('.') || host.contains('-');
  }
}
