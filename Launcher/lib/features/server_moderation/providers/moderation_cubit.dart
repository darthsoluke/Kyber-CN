import 'package:kyber_launcher/core/services/user_failure.dart';
import 'dart:async';
import 'dart:convert';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/maxima/services/maxima_instance_service.dart';
import 'package:kyber_launcher/features/server_browser/helpers/lan_server_helper.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/features/server_host/widgets/settings_box/server_settings_box.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:logging/logging.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class ModerationCubit extends Cubit<ModerationServerState> {
  ModerationCubit() : super(const ModerationServerState());

  static const _teamSwapCooldown = Duration(milliseconds: 1500);
  final _botTimers = <int, Timer>{};
  final _playerSwapCooldowns = <String, DateTime>{};
  DateTime? _bulkSwapCooldownUntil;

  int get maxBotsPerTeam {
    final maxPlayers = state.server?.maxPlayerCount ?? 0;
    if (maxPlayers > 0) {
      return ((maxPlayers + 1) ~/ 2).clamp(0, 32);
    }
    try {
      final configured = Preferences.hostServer.maxPlayers;
      if (configured > 0) {
        return ((configured + 1) ~/ 2).clamp(0, 32);
      }
    } catch (_) {}
    return 32;
  }

  void setBotCount(int team, int count) {
    if ((team != 1 && team != 2) || count < 0 || count > 32) return;
    final clamped = count.clamp(0, maxBotsPerTeam);
    final generation = _controlGeneration;
    _botTimers[team]?.cancel();
    _botTimers[team] = Timer(const Duration(milliseconds: 300), () {
      _botTimers.remove(team);
      if (isClosed || generation != _controlGeneration) return;
      sendCommand('/AutoPlayers.ForceFillGameplayBotsTeam$team $clamped');
    });
  }

  final _logger = Logger('moderation_cubit');
  final _pendingBlacklistKicks = <String>{};
  ClientGRPCService? _externalControlClient;
  int? _externalControlPort;
  Timer? _keepAliveTimer;
  Timer? _localPollTimer;
  int _localPollFailures = 0;
  int _controlGeneration = 0;

  WebSocketChannel? _channel;

  @override
  Future<void> close() async {
    unloadServer();
    await super.close();
  }

  Future<void> loadModerators() async {
    if (state.localControl) {
      emit(state.copyWith(moderators: <KyberPlayer>[]));
      return;
    }

    final moderators = await sl
        .get<KyberGRPCService>()
        .serverManagementClient
        .getModerators(ModeratorsRequest(serverId: state.id));
    emit(state.copyWith(moderators: moderators.users.toList()));
  }

  Future<void> loadPunishments() async {
    if (state.localControl) {
      emit(state.copyWith(localBlacklistEntries: _loadLocalBlacklist()));
      return;
    }

    final punishments = await sl
        .get<KyberGRPCService>()
        .serverManagementClient
        .getPunishments(PunishmentsRequest(serverId: state.id));
    punishments.punishments.sort((a, b) {
      final isAExpired = DateTime.fromMillisecondsSinceEpoch(
        a.expiresAt.toInt(),
      );
      final isBExpired = DateTime.fromMillisecondsSinceEpoch(
        b.expiresAt.toInt(),
      );

      if (isAExpired.isBefore(DateTime.now()) &&
          isBExpired.isBefore(DateTime.now())) {
        return 0;
      }

      if (isAExpired.isBefore(DateTime.now())) {
        return 1;
      }

      if (isBExpired.isBefore(DateTime.now())) {
        return -1;
      }

      return isAExpired.compareTo(isBExpired);
    });
    emit(state.copyWith(punishments: punishments.punishments));
  }

  Future<void> unbanPlayer(String id) async {
    if (state.localControl) {
      _logger.info('Removing local blacklist entry $id');
      final entries = _loadLocalBlacklist()
          .where((entry) => entry.id != id)
          .toList();
      _saveLocalBlacklist(entries);
      emit(state.copyWith(localBlacklistEntries: entries));
      _appendCommand('LOCAL: removed $id from dedicated server blacklist');
      return;
    }

    _logger.info('Unbanning player $id');
    await sl.get<KyberGRPCService>().serverManagementClient.unbanPlayer(
      UnbanPlayerRequest(userId: id, serverId: state.id),
    );

    await loadPunishments();
  }

  Future<void> promotePlayer(String id) {
    if (state.localControl) {
      NotificationService.info(
        message: 'Local dedicated servers do not use Kyber moderators.',
      );
      return Future.value();
    }

    _logger.info('Promoting player $id');
    return sl
        .get<KyberGRPCService>()
        .serverManagementClient
        .addModerator(
          AddModeratorRequest(id: id),
        )
        .then((_) => loadModerators());
  }

  Future<void> demotePlayer(String id) {
    if (state.localControl) {
      NotificationService.info(
        message: 'Local dedicated servers do not use Kyber moderators.',
      );
      return Future.value();
    }

    _logger.info('Demoting player $id');
    return sl
        .get<KyberGRPCService>()
        .serverManagementClient
        .removeModerator(
          RemoveModeratorRequest(id: id),
        )
        .then((_) => loadModerators());
  }

  Future<void> banPlayer({
    required String id,
    required String reason,
    required Duration duration,
  }) async {
    if (state.localControl) {
      final normalizedReason = reason.trim().isEmpty
          ? 'Banned by host'
          : reason.trim();
      final player = _findPlayer(id);
      if (player == null || id == '0')
        throw StateError('Player no longer in the room');
      final entry = LocalBlacklistEntry(
        id: id,
        name: player.name,
        reason: normalizedReason,
        expiresAt: duration == Duration.zero
            ? null
            : DateTime.now().add(duration),
      );
      final generation = _controlGeneration;
      await _sendLocalCommand(
        'Kyber.BanPlayerById $id ${_consoleText(normalizedReason)}',
        refreshAfter: false,
      );
      if (isClosed || generation != _controlGeneration) return;
      final entries =
          _loadLocalBlacklist().where((item) => item.id != id).toList()
            ..add(entry);
      _saveLocalBlacklist(entries);
      emit(state.copyWith(localBlacklistEntries: entries));
      return;
    }

    _logger.info('Banning player $id');
    await sl.get<KyberGRPCService>().serverManagementClient.banPlayer(
      ServerBanPlayerRequest(
        id: state.id,
        userId: id,
        reason: reason.isEmpty ? 'Banned by moderator' : reason,
        duration: Int64(duration.inSeconds),
      ),
    );
  }

  void toggleSessionModerator(ServerPlayer player) {
    if (!state.localControl || player.localSession == 0) return;
    sendCommand(
      '/Kyber.LocalModerator ${player.localSession} ${player.localModerator ? 0 : 1}',
    );
  }

  void swapTeam(ServerPlayer player) {
    if (player.teamId != 1 && player.teamId != 2) return;
    final team = 3 - player.teamId;
    final now = DateTime.now();
    final key = '${player.id}:${player.localSession}:$team';
    final cooldownUntil = _playerSwapCooldowns[key];
    if (cooldownUntil != null && now.isBefore(cooldownUntil)) return;
    _playerSwapCooldowns[key] = now.add(_teamSwapCooldown);
    final session = state.localControl && player.localSession != 0
        ? ' ${player.localSession}'
        : '';
    sendCommand('/Kyber.SetTeamById ${player.id} $team$session');
  }

  void shuffleTeams() {
    final now = DateTime.now();
    if (_bulkSwapCooldownUntil != null &&
        now.isBefore(_bulkSwapCooldownUntil!)) {
      return;
    }
    _bulkSwapCooldownUntil = now.add(_teamSwapCooldown);
    sendCommand('/Kyber.ShuffleTeams');
  }

  void swapAllTeams() {
    final now = DateTime.now();
    if (_bulkSwapCooldownUntil != null &&
        now.isBefore(_bulkSwapCooldownUntil!)) {
      return;
    }
    _bulkSwapCooldownUntil = now.add(_teamSwapCooldown);
    sendCommand('/Kyber.FullTeamSwap');
  }

  Future<void> kickAllPlayers({String reason = 'Kicked by host'}) async {
    final players = List<ServerPlayer>.from(state.players);
    for (final player in players) {
      await kickPlayer(player.id, reason: reason);
    }
  }

  Future<void> banAllPlayers({String reason = 'Banned by host'}) async {
    final players = List<ServerPlayer>.from(state.players);
    for (final player in players) {
      await banPlayer(id: player.id, reason: reason, duration: Duration.zero);
    }
  }

  Future<void> clearLocalBlacklist() async {
    if (!state.localControl) {
      return;
    }

    _saveLocalBlacklist(<LocalBlacklistEntry>[]);
    emit(state.copyWith(localBlacklistEntries: <LocalBlacklistEntry>[]));
    _appendCommand('LOCAL: dedicated server blacklist cleared');
  }

  Future<void> kickPlayer(String id, {String? reason = 'Kicked by moderator'}) {
    if (state.localControl) {
      final normalizedReason = (reason ?? '').trim().isEmpty
          ? 'Kicked by host'
          : reason!.trim();
      _logger.info('Kicking local player $id');
      return _sendLocalCommand(
        'Kyber.KickPlayerById $id ${_consoleText(normalizedReason)}',
      );
    }

    _logger.info('Kicking player $id');
    return sl.get<KyberGRPCService>().serverManagementClient.kickPlayer(
      ServerKickPlayerRequest(
        id: state.id,
        userId: id,
        reason: reason,
      ),
    );
  }

  void broadcast(String text) {
    if (text.trim().isEmpty) return;
    sendCommand('/Kyber.Broadcast ${_consoleText(text)}');
  }

  void sendCommand(String input) {
    if (state.server == null) {
      return;
    }

    if (input.trim().isEmpty) return;
    final command = _normalizeCommand(input.trim());

    if (state.localControl) {
      final generation = _controlGeneration;
      final ban = RegExp(
        r'^Kyber\.BanPlayerById +(\d+)(?: +(.+))?$',
        caseSensitive: false,
      ).firstMatch(command);
      final job = ban == null
          ? _sendLocalCommand(command)
          : banPlayer(
              id: ban.group(1)!,
              reason: ban.group(2) ?? '',
              duration: Duration.zero,
            );
      unawaited(
        job.catchError((Object error, StackTrace stack) {
          if (isClosed || generation != _controlGeneration) return;
          _logger.warning('Local command failed', error, stack);
          _appendCommand(FailureArea.control.describe(error));
        }),
      );
      return;
    }

    _logger.info('Sending command: $command');
    unawaited(
      sl.get<KyberGRPCService>().serverManagementClient.runCommand(
        ServerRunCommandRequest(
          id: state.id,
          command: command,
        ),
      ),
    );
  }

  void unloadServer() {
    _controlGeneration++;
    for (final timer in _botTimers.values) {
      timer.cancel();
    }
    _botTimers.clear();
    _playerSwapCooldowns.clear();
    _bulkSwapCooldownUntil = null;
    _logger.info('Unloading server');

    unawaited(_channel?.sink.close());
    _keepAliveTimer?.cancel();
    _localPollTimer?.cancel();
    _localPollFailures = 0;
    _pendingBlacklistKicks.clear();
    _shutdownExternalControlClient();

    emit(const ModerationServerState());

    if (isClosed) {
      return;
    }
  }

  Future<void> loadServer(Server server) async {
    emit(ModerationServerState(id: server.id, server: server));
  }

  Future<void> selectServer({String? serverId}) async {
    final localControlClient = _resolveLocalControlClient();
    if (state.server == null &&
        serverId == null &&
        localControlClient == null) {
      return;
    }

    final generation = ++_controlGeneration;
    await _channel?.sink.close();
    if (isClosed || generation != _controlGeneration) return;
    _keepAliveTimer?.cancel();
    _localPollTimer?.cancel();

    final external = sl.get<ExternalDedicatedHostService>().state;
    final id = serverId ?? (external.isRunning ? null : state.id);
    final shouldUseLocalControl =
        localControlClient != null &&
        (id == null || id.isEmpty || LanServerHelper.isLanServerId(id));

    if (shouldUseLocalControl) {
      await _selectLocalServer(requestedId: id);
      return;
    }

    try {
      if (id == null || id.isEmpty) {
        throw StateError('No server id was provided for moderation.');
      }

      _logger.info('Loading server $id');
      emit(ModerationServerState(id: id, selected: true));
      final service = sl.get<KyberGRPCService>();
      final server = await service.serverBrowserClient.getServer(
        ServerRequest(id: id),
      );
      emit(state.copyWith(id: id, server: server));

      hostingForm.currentState?.fields['serverName']?.didChange(server.name);

      _logger.info('Subscribing to server events');

      final url = service.webSocketUri('/ws/client/${server.id}');
      _logger.info('Subscribing to server events at $url');
      _channel = IOWebSocketChannel.connect(
        url,
        headers: {
          'Authorization': service.token,
        },
        connectTimeout: const Duration(seconds: 10),
      );

      await _channel?.ready;

      _channel?.stream.listen(
        (event) {
          try {
            final data = ServerManagementAPIEvent.fromBuffer(
              event as List<int>,
            );
            if (data.hasPlayers()) {
              _logger.fine('Received players event');
              emit(state.copyWith(players: data.players.players));
            } else if (data.hasConsole()) {
              _logger.fine('Received console event');
              final commands = List<String>.from(state.commands)
                ..add(data.console.message);
              emit(state.copyWith(commands: commands));
            }
          } on Object catch (e, s) {
            _logger.severe('Error parsing event', e, s);
          }
        },
        onDone: () {
          _logger.info('Stream done');
          unloadServer();
        },
        onError: (dynamic e, StackTrace s) {
          NotificationService.error(message: FailureArea.control.describe(e));
          _logger.severe('Stream error', e, s);
          unloadServer();
        },
      );

      _keepAliveTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) async => _channel?.sink.add(''),
      );

      _logger.info('Fetching moderators');
      await loadModerators();

      _logger.info('Fetching punishments');
      await loadPunishments();

      await Future<void>.delayed(const Duration(seconds: 3));

      final instance = sl.get<MaximaInstanceService>().serverControlInstance;
      if (instance != null && state.players.isEmpty) {
        final data = await instance.clientService.commonClient.getInfo(Empty());
        if (data.hasServer() &&
            state.players.isEmpty &&
            data.server.playerList.isNotEmpty) {
          _logger.info('Received players from game instance');
          emit(state.copyWith(players: data.server.playerList));
        }
      }
    } on Object catch (e, s) {
      _logger.severe('Error loading server', e, s);
      NotificationService.error(message: FailureArea.control.describe(e));
      unloadServer();
    }
  }

  Future<void> refreshLocalState() => _refreshLocalState();

  String _normalizeCommand(String input) => switch (input) {
    final command when command.startsWith('/') => command.substring(1),
    _ => 'Kyber.Broadcast ${_consoleText(input)}',
  };

  String _consoleText(String input) {
    final clean = input.replaceAll(RegExp(r'[\x00-\x1f;|\x7f]+'), ' ').trim();
    final buffer = StringBuffer();
    var remaining = 127;
    for (final code in clean.runes) {
      final character = String.fromCharCode(code);
      remaining -= utf8.encode(character).length;
      if (remaining < 0) break;
      buffer.write(character);
    }
    return buffer.toString();
  }

  ServerPlayer? _findPlayer(String id) {
    for (final player in state.players) {
      if (player.id == id) {
        return player;
      }
    }

    return null;
  }

  ClientGRPCService? _resolveLocalControlClient() {
    final externalState = sl.get<ExternalDedicatedHostService>().state;
    if (!externalState.isRunning) {
      return sl
          .get<MaximaInstanceService>()
          .serverControlInstance
          ?.clientService;
    }

    final port = externalState.interfacePort ?? 19103;
    if (_externalControlClient == null || _externalControlPort != port) {
      _shutdownExternalControlClient();
      _externalControlPort = port;
      _externalControlClient = ClientGRPCService(
        '127.0.0.1',
        port,
        connectTimeout: const Duration(seconds: 3),
      );
      _logger.info('Attached external dedicated control port $port');
    }

    return _externalControlClient;
  }

  void _shutdownExternalControlClient() {
    final client = _externalControlClient;
    if (client == null) {
      return;
    }

    unawaited(client.channel.shutdown());
    _externalControlClient = null;
    _externalControlPort = null;
  }

  Future<void> _selectLocalServer({String? requestedId}) async {
    final generation = _controlGeneration;
    try {
      final client = _resolveLocalControlClient();
      if (client == null) {
        throw StateError('Local dedicated server control instance is missing.');
      }

      final data = await client.commonClient
          .getInfo(Empty())
          .timeout(const Duration(seconds: 3));
      if (isClosed ||
          generation != _controlGeneration ||
          client != _resolveLocalControlClient())
        return;
      if (!data.hasServer()) {
        throw StateError(
          'Local dedicated server is not exposing server state.',
        );
      }

      final server = _buildLocalServer(data.server, requestedId: requestedId);
      final blacklist = _loadLocalBlacklist();
      emit(
        ModerationServerState(
          id: server.id,
          server: server,
          selected: true,
          players: data.server.playerList.toList(),
          commands: const [
            'LOCAL: dedicated server control channel attached',
          ],
          localControl: true,
          localBlacklistEntries: blacklist,
        ),
      );
      hostingForm.currentState?.fields['serverName']?.didChange(server.name);
      _startLocalPolling();
      await _enforceLocalBlacklist(data.server.playerList);
    } on Object catch (e, s) {
      if (isClosed || generation != _controlGeneration) return;
      _logger.severe('Error loading local dedicated server:', e, s);
      NotificationService.error(message: FailureArea.control.describe(e));
      unloadServer();
    }
  }

  Server _buildLocalServer(ServerState serverState, {String? requestedId}) {
    final host = Preferences.hostServer;
    final port = serverState.port == 0 ? host.port : serverState.port;
    final id = requestedId != null && requestedId.isNotEmpty
        ? requestedId
        : LanServerHelper.makeSyntheticId('127.0.0.1', port);
    final name = host.name.trim().isEmpty
        ? 'Local Dedicated Server'
        : host.name.trim();

    return Server(
      id: id,
      name: name,
      official: false,
      levelSetup: serverState.hasLevelSetup()
          ? serverState.levelSetup
          : LevelSetup(),
      creator: 'Local Host',
      creatorId: 'local-host',
      requiresPassword: host.password.isNotEmpty,
      playerCount: serverState.playerList.length,
      maxPlayerCount: host.maxPlayers,
      requiresProxy: false,
      ip: '127.0.0.1',
      port: port,
      description: host.description,
    );
  }

  void _startLocalPolling() {
    _localPollTimer?.cancel();
    _localPollFailures = 0;
    final generation = _controlGeneration;
    _localPollTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(
        _refreshLocalState().catchError((Object error, StackTrace stack) {
          if (isClosed || generation != _controlGeneration) return;
          _localPollFailures++;
          _logger.warning(
            'Local dedicated server refresh failed '
            '($_localPollFailures/3)',
            error,
            stack,
          );
          if (_localPollFailures >= 3 && state.localControl) {
            _appendCommand(
              'ERR: dedicated control channel disconnected after repeated '
              'health check failures',
            );
            NotificationService.error(
              message: FailureArea.control.describe(error),
            );
            unloadServer();
          }
        }),
      ),
    );
  }

  Future<void> _refreshLocalState() async {
    if (!state.localControl) {
      return;
    }

    final client = _resolveLocalControlClient();
    if (client == null) {
      throw StateError('Local dedicated server control instance is missing.');
    }

    final generation = _controlGeneration;
    final data = await client.commonClient
        .getInfo(Empty())
        .timeout(const Duration(seconds: 3));
    if (isClosed ||
        !state.localControl ||
        generation != _controlGeneration ||
        client != _resolveLocalControlClient())
      return;
    if (!data.hasServer()) {
      throw StateError('Local dedicated server state is unavailable.');
    }

    _localPollFailures = 0;

    final blacklist = _loadLocalBlacklist();
    emit(
      state.copyWith(
        server: _buildLocalServer(data.server, requestedId: state.id),
        players: data.server.playerList.toList(),
        localBlacklistEntries: blacklist,
      ),
    );
    await _enforceLocalBlacklist(data.server.playerList);
  }

  Future<void> _sendLocalCommand(
    String command, {
    bool refreshAfter = true,
  }) async {
    _logger.info('Sending local dedicated command: $command');
    _appendCommand('> $command');
    final generation = _controlGeneration;
    final client = _resolveLocalControlClient();
    if (!state.localControl || client == null) {
      throw StateError('Local dedicated server control instance is missing.');
    }

    await client.commonClient
        .runCommand(
          RunCommandRequest(command: command),
        )
        .timeout(const Duration(seconds: 3));

    if (refreshAfter && !isClosed && generation == _controlGeneration) {
      await _refreshLocalState();
    }
  }

  Future<void> _enforceLocalBlacklist(Iterable<ServerPlayer> players) async {
    final entries = _loadLocalBlacklist();
    if (entries.isEmpty) {
      return;
    }

    final generation = _controlGeneration;
    for (final player in players) {
      if (isClosed || generation != _controlGeneration) return;
      LocalBlacklistEntry? entry;
      for (final item in entries) {
        if (item.id == player.id) {
          entry = item;
          break;
        }
      }

      if (entry == null || _pendingBlacklistKicks.contains(player.id)) {
        continue;
      }

      _pendingBlacklistKicks.add(player.id);
      try {
        final reason = entry.reason.trim().isEmpty
            ? 'Banned by host'
            : entry.reason.trim();
        _appendCommand(
          'LOCAL: auto-kicking blacklisted player '
          '${player.name} (${player.id})',
        );
        await _sendLocalCommand(
          'Kyber.BanPlayerById ${player.id} ${_consoleText(reason)}',
          refreshAfter: false,
        );
      } finally {
        _pendingBlacklistKicks.remove(player.id);
      }
    }
  }

  List<LocalBlacklistEntry> _loadLocalBlacklist() {
    final rawEntries = Preferences.hostServer.dedicatedBlacklistEntries;
    final entries = rawEntries
        .map(LocalBlacklistEntry.tryDecode)
        .whereType<LocalBlacklistEntry>()
        .where((entry) => !entry.isExpired)
        .toList();

    final encoded = entries.map((entry) => entry.encode()).toList();
    if (encoded.length != rawEntries.length ||
        !_sameStringList(encoded, rawEntries)) {
      Preferences.hostServer.dedicatedBlacklistEntries = encoded;
    }

    return entries;
  }

  void _saveLocalBlacklist(List<LocalBlacklistEntry> entries) {
    Preferences.hostServer.dedicatedBlacklistEntries = entries
        .where((entry) => !entry.isExpired)
        .map((entry) {
          return entry.encode();
        })
        .toList();
  }

  bool _sameStringList(List<String> left, List<String> right) {
    if (left.length != right.length) {
      return false;
    }

    for (var i = 0; i < left.length; i++) {
      if (left[i] != right[i]) {
        return false;
      }
    }

    return true;
  }

  void _appendCommand(String command) {
    if (isClosed) {
      return;
    }

    emit(
      state.copyWith(commands: List<String>.from(state.commands)..add(command)),
    );
  }
}

class LocalBlacklistEntry {
  const LocalBlacklistEntry({
    required this.id,
    required this.name,
    required this.reason,
    required this.expiresAt,
  });

  final String id;
  final String name;
  final String reason;
  final DateTime? expiresAt;

  bool get isExpired =>
      expiresAt != null && expiresAt!.isBefore(DateTime.now());

  String encode() => [
    id,
    name,
    reason,
    expiresAt?.millisecondsSinceEpoch.toString() ?? '0',
  ].map(Uri.encodeComponent).join('\t');

  static LocalBlacklistEntry? tryDecode(String value) {
    final parts = value.split('\t');
    if (parts.length != 4) {
      return null;
    }

    final expiresAtMs = int.tryParse(Uri.decodeComponent(parts[3])) ?? 0;
    return LocalBlacklistEntry(
      id: Uri.decodeComponent(parts[0]),
      name: Uri.decodeComponent(parts[1]),
      reason: Uri.decodeComponent(parts[2]),
      expiresAt: expiresAtMs == 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(expiresAtMs),
    );
  }
}

class ModerationServerState {
  const ModerationServerState({
    this.id,
    this.server,
    this.players = const [],
    this.commands = const [],
    this.moderators = const [],
    this.punishments = const [],
    this.selected = false,
    this.localControl = false,
    this.localBlacklistEntries = const [],
  });

  final String? id;
  final bool selected;
  final bool localControl;
  final Server? server;
  final List<ServerPlayer> players;
  final List<Punishment> punishments;
  final List<String> commands;
  final List<KyberPlayer> moderators;
  final List<LocalBlacklistEntry> localBlacklistEntries;

  bool isModerator(String userId) {
    return moderators.any((moderator) => moderator.id == userId);
  }

  ModerationServerState copyWith({
    String? id,
    Server? server,
    List<KyberPlayer>? moderators,
    List<ServerPlayer>? players,
    List<String>? commands,
    List<Punishment>? punishments,
    bool? selected,
    bool? localControl,
    List<LocalBlacklistEntry>? localBlacklistEntries,
  }) {
    return ModerationServerState(
      id: id ?? this.id,
      server: server ?? this.server,
      players: players ?? this.players,
      commands: commands ?? this.commands,
      punishments: punishments ?? this.punishments,
      selected: selected ?? this.selected,
      localControl: localControl ?? this.localControl,
      moderators: moderators ?? this.moderators,
      localBlacklistEntries:
          localBlacklistEntries ?? this.localBlacklistEntries,
    );
  }
}
