import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:path/path.dart' as p;

void main() {
  test('only a newly created session supplies a cancellation target', () {
    final reused = DedicatedHostReport([
      'Dedicated session: 101-12345',
      'Dedicated server already running. PID: 202',
    ]);
    expect(reused.session, '101-12345');
    expect(reused.created, isNull);
    expect(DedicatedHostReport([]).created, isNull);
    final earlyExit = DedicatedHostReport([
      'Dedicated session created: 303-56789',
    ]);
    expect(earlyExit.created, '303-56789');
  });

  test('partial sessions are recoverable but never count as stopped', () {
    for (final role in ['kyber_cli', 'kyber_starwarsbattlefrontii']) {
      final report = DedicatedHostReport([
        'Dedicated session: 101-12345',
        'Dedicated host process: partial (PID: 202, name: $role)',
      ]);
      expect(report.session, '101-12345');
      expect(report.partial, isTrue);
      expect(report.running, isFalse);
      expect(report.confirmsStopped(0), isFalse);
    }
    expect(
      ExternalDedicatedHostStatus.idle.accepts(
        ExternalDedicatedHostStatus.failed,
      ),
      isTrue,
    );
    final stopped = DedicatedHostReport(['Dedicated host process: not running']);
    expect(stopped.confirmsStopped(1), isFalse);
    expect(stopped.confirmsStopped(0), isTrue);
    expect(DedicatedHostReport([]).confirmsStopped(0), isFalse);
  });

  test('Stop rejects a replacement session before looking up PIDs', () async {
    final root = await Directory.systemTemp.createTemp('kyber_session_');
    addTearDown(() => root.delete(recursive: true));
    await Directory(p.join(root.path, 'scripts')).create();
    await Directory(p.join(root.path, 'logs')).create();
    final script = await File('../scripts/run-dedicated.ps1').copy(
      p.join(root.path, 'scripts', 'run-dedicated.ps1'),
    );
    final marker = File(p.join(root.path, 'logs', 'dedicated_host.pid'));
    const record = '{"schema":"kyber_dedicated_pid_v2","port":26100,'
        '"cli":{"Id":123,"StartTimeUtc":"2026-01-01T12:00:00Z"}}';
    await marker.writeAsString(record);
    final result = await Process.run('powershell.exe', [
      '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
      '-File', script.path, '-Action', 'Stop', '-ServerPort', '26100',
      '-ExpectedSession', '123-1',
    ]);
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('Dedicated session changed'));
    expect(await marker.readAsString(), record);
  }, skip: !Platform.isWindows);

  test('ValidateOnly enforces host port and omits passwords', () async {
    final root = await Directory.systemTemp.createTemp('kyber_validate_');
    addTearDown(() => root.delete(recursive: true));
    String path(String name) => p.join(root.path, name);
    for (final name in [
      'bin/kyber_cli.exe',
      'lib/rust_lib.dll',
      'game.exe',
      'Kyber.dll',
      'vivoxsdk.dll',
    ]) {
      await File(path(name)).create(recursive: true);
    }
    final script = await File('../scripts/run-dedicated.ps1').copy(
      path('bin/run-dedicated.ps1'),
    );
    const secret = 'test-only password';
    Future<ProcessResult> validate(String action, int port) => Process.run(
      'powershell.exe',
      [
        '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', script.path, '-ValidateOnly',
        '-Action', action, '-ServerPort', '$port',
        '-ServerAddress', '127.0.0.1',
        '-CliExe', path('bin/kyber_cli.exe'),
        '-GamePath', path('game.exe'),
        '-ModulePath', root.path,
        '-ServerPassword', secret,
      ],
      environment: {'KYBER_DEDICATED_CREDENTIALS': ''},
    );
    final reserved = await validate('Host', 25249);
    expect(reserved.exitCode, isNot(0));
    expect(reserved.stdout, isNot(contains('Validation succeeded')));
    for (final action in ['Host', 'Join']) {
      final result = await validate(action, 26100);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(result.stdout, contains('--server-port 26100'));
      expect('${result.stdout}${result.stderr}', isNot(contains(secret)));
    }
  }, skip: !Platform.isWindows);
}
