import 'dart:io';

import 'package:args/args.dart';
import 'package:kyber_cli/controllers/dedicated_server_launch_controller.dart';
import 'package:test/test.dart';

void main() {
  group('DedicatedServerLaunchController', () {
    late Directory tempDir;
    late File gameFile;
    late Directory moduleDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('kyber_launch_test_');
      gameFile = File('${tempDir.path}/starwarsbattlefrontii.exe')
        ..createSync(recursive: true);
      moduleDir = Directory('${tempDir.path}/module')..createSync();
      File('${moduleDir.path}/Kyber.dll').createSync();
      File('${moduleDir.path}/vivoxsdk.dll').createSync();
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test('resolves explicit command line values', () {
      final config = DedicatedServerLaunchController(
        argResults: _parseLaunchArgs([
          '--server-name',
          'Dedicated Test',
          '--game-path',
          gameFile.path,
          '--module-path',
          moduleDir.path,
          '--server-port',
          '25200',
          '--max-players',
          '40',
          '--map',
          'S5_1/Levels/MP/Geonosis_01/Geonosis_01',
          '--mode',
          'HeroesVersusVillains',
          '--game-args',
          '-RenderDevice.NullDriverEnable',
        ]),
        environment: const {},
      ).resolve();

      expect(config.serverName, 'Dedicated Test');
      expect(config.gamePath, gameFile.path);
      expect(config.modulePath, moduleDir.path);
      expect(config.onlineMode, isTrue);
      expect(config.serverPort, 25200);
      expect(config.maxPlayers, 40);
      expect(config.gameArgs, ['-RenderDevice.NullDriverEnable']);
    });

    test('requires module path to contain Kyber.dll', () {
      final emptyModuleDir = Directory('${tempDir.path}/empty_module')
        ..createSync();

      expect(
        () => DedicatedServerLaunchController(
          argResults: _parseLaunchArgs([
            '--server-name',
            'Dedicated Test',
            '--game-path',
            gameFile.path,
            '--module-path',
            emptyModuleDir.path,
            '--server-port',
            '25200',
            '--max-players',
            '40',
            '--map',
            'Map',
            '--mode',
            'Mode',
          ]),
          environment: const {},
        ).resolve(),
        throwsA(isA<DedicatedServerConfigException>()),
      );
    });

    test('requires module path to contain vivoxsdk.dll', () {
      final incompleteModuleDir = Directory('${tempDir.path}/incomplete_module')
        ..createSync();
      File('${incompleteModuleDir.path}/Kyber.dll').createSync();

      expect(
        () => DedicatedServerLaunchController(
          argResults: _parseLaunchArgs([
            '--server-name',
            'Dedicated Test',
            '--game-path',
            gameFile.path,
            '--module-path',
            incompleteModuleDir.path,
            '--server-port',
            '25200',
            '--max-players',
            '40',
            '--map',
            'Map',
            '--mode',
            'Mode',
          ]),
          environment: const {},
        ).resolve(),
        throwsA(isA<DedicatedServerConfigException>()),
      );
    });

    test('rejects conflicting offline mode inputs', () {
      expect(
        () => DedicatedServerLaunchController(
          argResults: _parseLaunchArgs([
            '--offline',
            '--server-name',
            'Dedicated Test',
            '--game-path',
            gameFile.path,
            '--module-path',
            moduleDir.path,
            '--server-port',
            '25200',
            '--max-players',
            '40',
            '--map',
            'Map',
            '--mode',
            'Mode',
          ]),
          environment: const {'KYBER_ONLINE_MODE': '1'},
        ).resolve(),
        throwsA(isA<DedicatedServerConfigException>()),
      );
    });

    test('does not invent required values', () {
      expect(
        () => DedicatedServerLaunchController(
          argResults: _parseLaunchArgs([
            '--server-name',
            'Dedicated Test',
            '--game-path',
            gameFile.path,
            '--module-path',
            moduleDir.path,
            '--map',
            'Map',
            '--mode',
            'Mode',
          ]),
          environment: const {},
        ).resolve(),
        throwsA(isA<DedicatedServerConfigException>()),
      );
    });
  });
}

ArgResults _parseLaunchArgs(List<String> args) {
  return (ArgParser()
        ..addFlag('offline', negatable: false)
        ..addOption('server-name')
        ..addOption('game-path')
        ..addOption('module-path')
        ..addOption('server-port')
        ..addOption('max-players')
        ..addOption('map')
        ..addOption('mode')
        ..addMultiOption('game-args')
        ..addOption('rotation-file'))
      .parse(args);
}
