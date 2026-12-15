import 'dart:async';
import 'package:flutter/material.dart' as mt;
import 'package:kyber_launcher/features/server_browser/dialogs/lan_direct_connect_dialog.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/i18n/app_localizations.dart';
import 'package:kyber_launcher/features/launcher_mode/providers/launcher_mode_cubit.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_browser_cubit.dart';
import 'package:kyber_launcher/features/server_browser/widgets/server_info_box/download_progress.dart';
import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:kyber_launcher/shared/ui/navigation_bar/navigation_bar_list.dart';

Widget app(Widget child, {bool reduced = false}) => FluentApp(
  locale: const Locale('zh', 'CN'),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: const [
    AppLocalizations.delegate,
    GlobalMaterialLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
    GlobalCupertinoLocalizations.delegate,
    FluentLocalizations.delegate,
  ],
  theme: FluentThemeData(brightness: Brightness.dark),
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
      child: child,
    ),
  ),
);

class _Browser extends ServerBrowserCubit {
  void show(int done) {
    final server = Server(id: 'direct:test', name: 'Test');
    emit(
      ServerBrowserState(
        selectedServer: server,
        joiningServer: server,
        progress: (stage: 'motion.verify', done: done, total: 76),
      ),
    );
  }
}

void main() {
  testWidgets(
    'probe stays visible, prevents repeats and ignores late results after cancellation',
    (tester) async {
      final reply = Completer<Server>();
      var calls = 0;
      Server? selected;
      await tester.pumpWidget(
        app(
          Builder(
            builder: (context) => Center(
              child: KyberButton(
                text: '连接',
                onPressed: () async {
                  selected = await showKyberDialog<Server>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => mt.Material(
                      type: mt.MaterialType.transparency,
                      child: LanDirectConnectDialog(
                        initial: 'bad address',
                        discover: ({required address, required port}) {
                          calls++;
                          return reply.future;
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('加入服务器'));
      await tester.pumpAndSettle();
      expect(calls, 0);
      expect(find.text('bad address'), findsOneWidget);
      await tester.enterText(find.byType(mt.TextFormField), '127.0.0.1:26000');
      await tester.pumpAndSettle();
      await tester.tap(find.text('加入服务器'));
      await tester.tap(find.text('加入服务器'));
      await tester.pump();
      expect(calls, 1);
      expect(find.text('正在连接房间…'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      reply.complete(Server(id: 'late'));
      await tester.pump();
      expect(selected, isNull);
      expect(find.text('连接'), findsOneWidget);
    },
  );
  testWidgets('reduced motion skips entrance; disabled buttons cannot fire', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      app(
        Center(
          child: KyberEntrance(
            index: 3,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const KyberButton(text: '关闭', onPressed: null),
                KyberButton.highlight(text: '确认', onPressed: () => taps++),
              ],
            ),
          ),
        ),
        reduced: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(KyberEntrance), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(KyberEntrance),
        matching: find.byType(TweenAnimationBuilder<double>),
      ),
      findsNothing,
    );
    await tester.tap(find.text('关闭'), warnIfMissed: false);
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(taps, 1);
  });
  testWidgets('Chinese dialogs have one title; actions fit a narrow width', (
    tester,
  ) async {
    await tester.pumpWidget(
      app(
        KyberContentDialog(
          constraints: const BoxConstraints(maxWidth: 390, maxHeight: 330),
          title: const Text('加入房间'),
          content: const Text('房间已就绪'),
          actions: [
            for (final label in ['取消', '停止服务器', '确认并加入'])
              KyberButton(text: label, onPressed: () {}),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('加入房间'), findsOneWidget);
  });
  testWidgets('join activity is cancellable without changing selection', (
    tester,
  ) async {
    final cubit = _Browser();
    addTearDown(cubit.close);
    await tester.pumpWidget(
      app(
        BlocProvider<ServerBrowserCubit>.value(
          value: cubit,
          child: const Center(child: ServerDownloadProgress()),
        ),
      ),
    );
    cubit.show(1);
    await tester.pump();
    cubit.show(12);
    await tester.pumpAndSettle();
    expect(find.text('12 / 76'), findsOneWidget);
    await tester.tap(find.text('取消加入'));
    await tester.pumpAndSettle();
    expect(cubit.state.joiningServer, isNull);
    expect(cubit.state.selectedServer, isNotNull);
    expect(find.text('12 / 76'), findsNothing);
  });
  testWidgets('direct navigation follows route and accepts rapid changes', (
    tester,
  ) async {
    final mode = LauncherModeCubit()..selectDedicated();
    addTearDown(mode.close);
    for (final route in [
      '/home',
      '/mods',
      '/server_host?mode=dedicated',
      '/settings',
    ]) {
      await tester.pumpWidget(
        app(
          BlocProvider.value(
            value: mode,
            child: Center(
              child: SizedBox(
                width: 560,
                child: NavigationBarList(route: route),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 45));
    }
    await tester.pumpAndSettle();
    expect(find.text('设置'), findsOneWidget);
    expect(find.text('统计'), findsNothing);
    expect(
      tester.widget<AnimatedPositioned>(find.byType(AnimatedPositioned)).left,
      396,
    );
  });
}
