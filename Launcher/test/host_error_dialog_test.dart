import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/core/i18n/app_localizations.dart';
import 'package:kyber_launcher/features/server_host/dialogs/host_start_progress_dialog.dart';
import 'package:kyber_launcher/features/server_host/models/host_start_progress_event.dart';

void main() {
  testWidgets('EA error dialog shows one Chinese explanation and safe details', (
    tester,
  ) async {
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
        home: HostStartProgressDialog(
          titleKey: 'host.progress.dedicatedTitle',
          onConfigure: () async => true,
          onCleanup: (_) async {},
          onStart: (progress) async {
            progress(
              HostStartProgressEvent(
                status: HostStartProgressStatus.error,
                message:
                    'https://example.invalid/licenses?ea_eadmtoken=sample-secret tls handshake eof',
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('房间未能开启'), findsOneWidget);
    expect(find.textContaining('连接 EA 授权服务时中断'), findsOneWidget);
    expect(find.textContaining('tls handshake'), findsNothing);
    await tester.tap(find.text('查看详情'));
    await tester.pumpAndSettle();
    expect(find.textContaining('sample-secret'), findsNothing);
    expect(find.textContaining('tls handshake'), findsOneWidget);
    expect(find.textContaining('清理残留'), findsNothing);
    expect(find.textContaining('更改配置'), findsNothing);
  });
}
