import 'package:kyber_cli/services/dedicated_server_auth_service.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

void main() {
  group('DedicatedServerAuthService', () {
    test(
      'interrupted direct login recovers without restarting the server',
      () async {
        var calls = 0;
        final result =
            await DedicatedServerAuthService(
              logger: Logger(),
              playerNameResolver: () async {
                if (++calls == 1) throw StateError('tls handshake eof');
                return 'Host';
              },
            ).resolve(
              onlineMode: false,
              credentials: null,
              explicitKyberToken: null,
              credentiallessHost: true,
            );
        expect(result.playerName, 'Host');
        expect(calls, 2);
      },
    );

    test(
      'credential errors stop immediately and remove URL parameters',
      () async {
        var calls = 0;
        final login =
            DedicatedServerAuthService(
              logger: Logger(),
              playerNameResolver: () async {
                calls++;
                throw StateError(
                  'invalid_grant https://example.invalid/?code=fake-value',
                );
              },
            ).resolve(
              onlineMode: false,
              credentials: null,
              explicitKyberToken: null,
              credentiallessHost: true,
            );
        await expectLater(
          login,
          throwsA(
            isA<DedicatedServerAuthException>().having(
              (e) => e.message,
              'reason',
              allOf(contains('invalid_grant'), isNot(contains('fake-value'))),
            ),
          ),
        );
        expect(calls, 1);
      },
    );

    test('uses offline sentinel without requiring Kyber login', () async {
      final context =
          await DedicatedServerAuthService(
            logger: Logger(),
            playerNameResolver: () async => 'ServerUser',
          ).resolve(
            onlineMode: false,
            credentials: null,
            explicitKyberToken: null,
            credentiallessHost: true,
          );

      expect(context.playerName, 'ServerUser');
      expect(context.kyberToken, 'offline-direct');
      expect(context.credentials, isNull);
      expect(context.licenseId, isNotEmpty);
      expect(context.denuvoId, isNotEmpty);
    });

    test('uses explicit Kyber token in online mode', () async {
      final context =
          await DedicatedServerAuthService(
            logger: Logger(),
            playerNameResolver: () async => 'ServerUser',
          ).resolve(
            onlineMode: true,
            credentials: null,
            explicitKyberToken: ' explicit-token ',
            credentiallessHost: false,
          );

      expect(context.playerName, 'ServerUser');
      expect(context.kyberToken, 'explicit-token');
    });

    test('rejects direct EA credentials', () {
      expect(
        () => DedicatedServerAuthService(logger: Logger()).resolve(
          onlineMode: false,
          credentials: 'persona:password',
          explicitKyberToken: null,
          credentiallessHost: false,
        ),
        throwsA(isA<DedicatedServerAuthException>()),
      );
    });

    test('rejects credentialless host mode online', () {
      expect(
        () => DedicatedServerAuthService(logger: Logger()).resolve(
          onlineMode: true,
          credentials: null,
          explicitKyberToken: 'token',
          credentiallessHost: true,
        ),
        throwsA(isA<DedicatedServerAuthException>()),
      );
    });

    test('rejects credentials in credentialless host mode', () {
      expect(
        () => DedicatedServerAuthService(logger: Logger()).resolve(
          onlineMode: false,
          credentials: 'persona:password',
          explicitKyberToken: null,
          credentiallessHost: true,
        ),
        throwsA(isA<DedicatedServerAuthException>()),
      );
    });
  });
}
