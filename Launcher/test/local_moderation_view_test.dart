import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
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
  int? toggled;
  @override
  void toggleSessionModerator(ServerPlayer player) {
    toggled = player.localSession;
  }
}

void main() {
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
      await show(1);
      expect(find.text('暂无封禁记录'), findsOneWidget);
      await tester.tap(find.text('测试玩家'));
      expect(room.toggled, 5);
    },
  );
}
