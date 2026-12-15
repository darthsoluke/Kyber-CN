import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:kyber_cli/controllers/dedicated_server_session_controller.dart';
import 'package:test/test.dart';

void main() {
  group('DedicatedServerSessionController', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kyber_session_test_');
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test(
      'uses explicit default map and mode when no rotation is configured',
      () {
        final config = DedicatedServerSessionController(
          argResults: _parseSessionArgs([]),
          environment: const {},
          defaultMap: 'MapA',
          defaultMode: 'ModeA',
        ).resolve();

        expect(config.mapRotation, hasLength(1));
        expect(config.mapRotation.single.map, 'MapA');
        expect(config.mapRotation.single.mode, 'ModeA');
        expect(config.startupCommands, isEmpty);
      },
    );

    test('parses map rotation file', () {
      final rotation = File('${tempDir.path}/rotation.txt')
        ..writeAsStringSync('# comment\nModeA;MapA\n\nModeB;MapB\n');

      final config = DedicatedServerSessionController(
        argResults: _parseSessionArgs(['--rotation-file', rotation.path]),
        environment: const {},
        defaultMap: '',
        defaultMode: '',
      ).resolve();

      expect(config.mapRotation, hasLength(2));
      expect(config.mapRotation.first.mode, 'ModeA');
      expect(config.mapRotation.first.map, 'MapA');
    });

    test('rejects conflicting rotation sources', () {
      final rotation = File('${tempDir.path}/rotation.txt')
        ..writeAsStringSync('ModeA;MapA\n');
      final encoded = base64.encode(utf8.encode('ModeB;MapB\n'));

      expect(
        () => DedicatedServerSessionController(
          argResults: _parseSessionArgs(['--rotation-file', rotation.path]),
          environment: {'KYBER_MAP_ROTATION': encoded},
          defaultMap: '',
          defaultMode: '',
        ).resolve(),
        throwsA(isA<DedicatedServerSessionConfigException>()),
      );
    });

    test('requires playable rotation entries', () {
      final rotation = File('${tempDir.path}/rotation.txt')
        ..writeAsStringSync('# comment only\n');

      expect(
        () => DedicatedServerSessionController(
          argResults: _parseSessionArgs(['--rotation-file', rotation.path]),
          environment: const {},
          defaultMap: '',
          defaultMode: '',
        ).resolve(),
        throwsA(isA<DedicatedServerSessionConfigException>()),
      );
    });

    test('loads startup commands from explicit file', () {
      final commands = File('${tempDir.path}/startup.txt')
        ..writeAsStringSync('vars.serverName Test\nadmin.say Ready\n');

      final config = DedicatedServerSessionController(
        argResults: _parseSessionArgs(['--startup-commands', commands.path]),
        environment: const {},
        defaultMap: 'MapA',
        defaultMode: 'ModeA',
      ).resolve();

      expect(config.startupCommands, [
        'vars.serverName Test',
        'admin.say Ready',
      ]);
    });
  });
}

ArgResults _parseSessionArgs(List<String> args) {
  return (ArgParser()
        ..addOption('rotation-file')
        ..addOption('startup-commands'))
      .parse(args);
}
