import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/diagnostics.dart';

void main() {
  test('protocol links and detached credentials stay out of diagnostics', () {
    for (final message in [
      'NXM://starwarsbattlefront22017/mods/1/files/2?key=secret&expires=3',
      'kl://join_server?server_id=42&password=secret',
      'nxm%3A%2F%2Fgame%2Fsecret',
      'key=secret&expires=42',
      'api_key=secret',
      'KYBER_API_TOKEN=secret',
      '{"joinToken":"secret"}',
      'password: secret',
      '-Password secret',
      'access_token secret',
      '?code=secret',
    ]) {
      expect(containsSensitiveDiagnostic(message), isTrue);
      expect(safeDiagnostic(message), isNot(contains('secret')));
      expect(safeLogExport(message), isNot(contains('secret')));
    }
    const flags = 'code: 14 joinTokenPresent=true passwordPresent=false fileId=42';
    expect(safeDiagnostic(flags), flags);
  });

  test('export drops wrapped nxm records without dropping their neighbors', () {
    const log = '[2026-12-15 11:01:00] before\n'
        '[2026-12-15 11:01:01] Received nxm protocol url: nxm://game/\n'
        'mods/1/files/2?key=secret\n'
        'continuation&user_id=123\n'
        '[2026-12-15 11:01:02] after\n';
    expect(
      safeLogExport(log),
      allOf(
        contains('before'),
        contains('after'),
        isNot(contains('secret')),
        isNot(contains('continuation')),
      ),
    );
  });
}
