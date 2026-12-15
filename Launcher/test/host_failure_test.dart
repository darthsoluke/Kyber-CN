import 'package:flutter_test/flutter_test.dart';
import 'package:kyber/diagnostics.dart';
import 'package:kyber_launcher/features/server_host/models/host_start_progress_event.dart';

void main() {
  test('EA transport interruption does not imply invalid room settings', () {
    const raw =
        'error sending request for url (https://ea.invalid/licenses?'
        'machineHash=test-machine&ea_eadmtoken=test-secret): tls handshake eof';
    final result = safeDiagnostic(raw);
    expect(result, isNot(contains('test-secret')));
    expect(result, isNot(contains('test-machine')));
    expect(hostFailureHint(result), 'room.eaNetwork');
    expect(hostFailureHint('EA_LICENSE_NETWORK'), 'room.eaNetwork');
    expect(hostFailureHint('EA_LICENSE_CERTIFICATE'), 'room.certificate');
    expect(hostFailureHint('EA_LICENSE_HTTP_403'), 'room.account');
    expect(hostFailureHint('EA_LICENSE_HTTP_429'), 'room.eaLimit');
    expect(hostFailureHint('EA_LICENSE_HTTP_503'), 'room.eaUnavailable');
    expect(hostFailureHint('UDP 25249 already in use'), 'room.portBusy');
  });

  test('wrapped old log entries cannot reappear in exported logs', () {
    const text =
        '[2026-12-15 10:40:43] startup\n'
        '[2026-12-15 10:41:23] error sending request for url (https://\n'
        '  ea.invalid/licenses?machineHash=x&ea_eadmtoken=secret\n'
        '  more-sensitive-data\n'
        '[2026-12-15 10:41:24] stopped\n';
    expect(
      safeLogExport(text),
      allOf(
        contains('startup'),
        contains('stopped'),
        isNot(contains('secret')),
        isNot(contains('sensitive-data')),
      ),
    );
  });

  test('removes standalone credentials before storage', () {
    for (final raw in [
      'Bearer secret',
      'ea_password=secret',
      'Got Denuvo Token: secret',
      '{"access_token":"secret"}',
      'eyJabc.secret.end',
    ]) {
      expect(safeDiagnostic(raw), isNot(contains('secret')));
    }
  });
}
