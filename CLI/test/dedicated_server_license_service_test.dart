import 'package:kyber_cli/services/dedicated_server_license_service.dart';
import 'package:test/test.dart';

void main() {
  group('DedicatedServerLicenseConfig', () {
    test('disables license sync when endpoint and token are absent', () {
      final config = DedicatedServerLicenseConfig.fromEnvironment(const {});

      expect(config.enabled, isFalse);
      expect(config.endpoint, isEmpty);
      expect(config.authToken, isEmpty);
      expect(config.pinnedProxyId, isEmpty);
    });

    test('requires endpoint and token together', () {
      expect(
        () => DedicatedServerLicenseConfig.fromEnvironment(const {
          'KYBER_LICENSE_ENDPOINT': 'https://license.example',
        }),
        throwsA(isA<DedicatedServerLicenseException>()),
      );
    });

    test('trims enabled settings and extracts pinned proxy id', () {
      final config = DedicatedServerLicenseConfig.fromEnvironment(const {
        'KYBER_LICENSE_ENDPOINT': ' https://license.example ',
        'KYBER_LICENSE_AUTH_TOKEN': ' secret ',
        'KYBER_SERVER_METADATA': ' pinned_proxy_id = sg-1 , owner = test ',
      });

      expect(config.enabled, isTrue);
      expect(config.endpoint, 'https://license.example');
      expect(config.authToken, 'secret');
      expect(config.pinnedProxyId, 'sg-1');
    });

    test('rejects malformed server metadata during config parsing', () {
      expect(
        () => DedicatedServerLicenseConfig.fromEnvironment(const {
          'KYBER_SERVER_METADATA': 'missing_equals',
        }),
        throwsA(isA<DedicatedServerLicenseException>()),
      );
    });
  });
}
