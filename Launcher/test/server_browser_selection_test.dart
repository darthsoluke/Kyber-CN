import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_browser_cubit.dart';
import 'package:kyber_launcher/features/server_browser/screens/server_browser.dart';

void main() {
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
