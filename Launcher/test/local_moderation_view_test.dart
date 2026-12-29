import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:protobuf/protobuf.dart';
import 'package:kyber_launcher/shared/ui/elements/kyber_tooltip.dart';
import 'package:kyber_launcher/core/i18n/app_localizations.dart';
import 'package:kyber_launcher/features/server_moderation/providers/moderation_cubit.dart';
import 'package:kyber_launcher/features/server_moderation/screens/server_moderation.dart';

class _Room extends ModerationCubit {
  _Room() {
    emit(
      ModerationServerState(
        id: 'direct:127.0.0.1:26100',
        localControl: true,
        selected: true,
        players: [
          ServerPlayer(
            id: '1',
            name: 'PlayerWithLongName',
            teamId: 1,
            localSession: 4,
          ),
          ServerPlayer(
            id: '2',
            name: '测试玩家',
            teamId: 2,
            localSession: 5,
            localModerator: true,
          ),
        ],
      ),
    );
  }
  void moveFirst(int team) {
    final first = state.players.first.deepCopy()..teamId = team;
    emit(state.copyWith(players: [first, ...state.players.skip(1)]));
  }

  final commands = <String>[];
  String? command;

  @override
  void sendCommand(String input) {
    commands.add(input);
    command = input;
  }

  int? toggled;
  @override
  void toggleSessionModerator(ServerPlayer player) {
    toggled = player.localSession;
  }
}

void main() {
  testWidgets(
    'bot sliders are independent, coalesce per team and cancel on exit',
    (tester) async {
      final room = _Room();
      addTearDown(room.close);
      room.setBotCount(1, 3);
      room.setBotCount(2, 4);
      room.setBotCount(1, 5);
      room.setBotCount(3, 2);
      room.setBotCount(1, 33);
      await tester.pump(const Duration(milliseconds: 350));
      expect(room.commands, [
        '/AutoPlayers.ForceFillGameplayBotsTeam2 4',
        '/AutoPlayers.ForceFillGameplayBotsTeam1 5',
      ]);
      room.setBotCount(2, 0);
      room.unloadServer();
      await tester.pump(const Duration(milliseconds: 350));
      expect(room.commands, hasLength(2));
    },
  );
  test(
    'broadcast does not run slash commands or allow command separators',
    () async {
      final room = _Room();
      addTearDown(room.close);
      room.broadcast('/Kyber.restart; second\nline');
      expect(room.command, '/Kyber.Broadcast /Kyber.restart  second line');
      room.broadcast('测试' * 60);
      expect(room.command, '/Kyber.Broadcast ${'测试' * 21}');
    },
  );

  test(
    'local team commands use the selected session and skip unassigned players',
    () async {
      final room = _Room();
      addTearDown(room.close);
      room.swapTeam(ServerPlayer(id: '3', teamId: 0));
      expect(room.command, isNull);
      room.swapTeam(room.state.players.first);
      expect(room.command, '/Kyber.SetTeamById 1 2 4');
      // Rapid duplicate swap for the same player & target team is coalesced/throttled.
      room.swapTeam(room.state.players.first);
      expect(room.commands, hasLength(1));
      room.swapTeam(room.state.players.last);
      expect(room.command, '/Kyber.SetTeamById 2 1 5');
      room.swapAllTeams();
      expect(room.command, '/Kyber.FullTeamSwap');
      // Immediate second bulk swap is throttled.
      room.shuffleTeams();
      expect(room.commands, hasLength(3));
    },
  );

  testWidgets('bot counts are clamped to room maxPlayerCount per team', (
    tester,
  ) async {
    final room = _Room();
    addTearDown(room.close);
    room.emit(
      room.state.copyWith(
        server: Server(id: 'direct:127.0.0.1:26100', maxPlayerCount: 20),
      ),
    );
    expect(room.maxBotsPerTeam, 10);
    room.setBotCount(1, 25);
    room.setBotCount(2, 10);
    await tester.pump(const Duration(milliseconds: 350));
    expect(room.commands, [
      '/AutoPlayers.ForceFillGameplayBotsTeam1 10',
      '/AutoPlayers.ForceFillGameplayBotsTeam2 10',
    ]);
  });

  testWidgets(
    'dedicated team lists and session roles fit a narrow panel without online services',
    (tester) async {
      final room = _Room();
      addTearDown(room.close);
      Future<void> show(int page) async {
        await tester.pumpWidget(
          FluentApp(
            locale: const Locale('zh', 'CN'),
            supportedLocales: AppLocalizations.supportedLocales,
            localizationsDelegates: const [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
              FluentLocalizations.delegate,
            ],
            home: BlocProvider<ModerationCubit>.value(
              value: room,
              child: Center(
                child: SizedBox(
                  width: 620,
                  height: 440,
                  child: ServerModeration(selectedPage: page),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('测试玩家'), findsOneWidget);
        expect(find.text('PlayerWithLongName'), findsOneWidget);
      }

      await show(0);
      final swap = find.byWidgetPredicate(
        (w) => w is KyberTooltip && w.message == '换边',
      );
      expect(swap, findsNWidgets(2));
      await tester.tap(swap.first);
      expect(room.command, '/Kyber.SetTeamById 1 2 4');
      room.moveFirst(2);
      await tester.pumpAndSettle();
      expect(find.text('等待玩家加入'), findsOneWidget);
      expect(swap, findsNWidgets(2));
      await tester.tap(swap.first);
      expect(room.command, '/Kyber.SetTeamById 1 1 4');
      room.moveFirst(1);
      await tester.pumpAndSettle();
      expect(find.text('等待玩家加入'), findsNothing);
      await show(1);
      expect(find.text('暂无封禁记录'), findsOneWidget);
      await tester.tap(find.text('测试玩家'));
      expect(room.toggled, 5);
    },
  );
}
