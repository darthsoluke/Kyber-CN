import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_browser_cubit.dart';
import 'package:kyber_launcher/features/server_browser/screens/server_browser.dart';

void main() {
  Server room({String hash = 'original', int players = 0}) => Server(
    id: 'stable',
    ip: '127.0.0.1',
    port: 27103,
    playerCount: players,
    meta: [
      const MapEntry(LanServerMetadata.modSyncEnabledKey, '1'),
      MapEntry(LanServerMetadata.modSyncManifestSha256Key, hash),
    ],
  );

  test(
    'refresh and pagination preserve a pending invitation; switching cancels it',
    () {
      final browser = ServerBrowserCubit();
      addTearDown(browser.close);
      final target = room();
      browser
        ..selectServer(target)
        ..joinServer();
      syncSelectedServerSnapshot(browser, [room(players: 1)]);
      expect(browser.state.joiningServer, same(target));
      syncSelectedServerSnapshot(browser, []);
      expect(browser.state.joiningServer, same(target));
      browser.selectServer(Server(id: 'another'));
      expect(browser.state.joiningServer, isNull);
      expect((browser.state.selectedServer as Server).id, 'another');
    },
  );

  test('a replacement manifest invalidates the original join', () {
    final browser = ServerBrowserCubit();
    addTearDown(browser.close);
    browser
      ..selectServer(room())
      ..joinServer();
    final changed = room(hash: 'changed');
    syncSelectedServerSnapshot(browser, [changed]);
    expect(browser.state.joiningServer, isNull);
    expect(browser.state.selectedServer, same(changed));
  });

  testWidgets('return from downloads completes before leaving the lobby', (
    tester,
  ) async {
    final navigation = GoRouter(
      initialLocation: '/home',
      routes: [
        GoRoute(path: '/home', builder: (_, _) => const Text('Home')),
        GoRoute(
          path: '/downloads/overview',
          builder: (_, _) => const Text('Downloads'),
        ),
      ],
    );
    addTearDown(navigation.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: navigation));
    await tester.pumpAndSettle();
    navigation.push('/downloads/overview');
    await tester.pumpAndSettle();
    expect(find.text('Downloads'), findsOneWidget);
    var resumed = false;
    ServerBrowserCubit.returnToLobby(navigation).then((_) => resumed = true);
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    expect(resumed, isTrue);
  });
  test('refreshed server replaces the selected snapshot by stable ID', () {
    final browser = ServerBrowserCubit();
    addTearDown(browser.close);
    final selected = Server(id: 'stable', name: 'Initial');
    final refreshed = Server(id: 'stable', name: 'Refreshed');
    browser.selectServer(selected);

    syncSelectedServerSnapshot(browser, [refreshed]);

    expect(identical(browser.state.selectedServer, refreshed), isTrue);
  });
}
