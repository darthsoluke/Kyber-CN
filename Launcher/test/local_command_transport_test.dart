import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart' as grpc;
import 'package:hive_ce/hive.dart';
import 'package:kyber/gen/Proto/kyber_interface.pbgrpc.dart'
    show CommonServiceBase;
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/features/server_moderation/providers/moderation_cubit.dart';
import 'package:kyber_launcher/injection_container.dart';

class _Host extends ExternalDedicatedHostService {
  _Host(int port)
    : state = ExternalDedicatedHostState(
        status: ExternalDedicatedHostStatus.running,
        interfacePort: port,
        port: 26143,
      );
  @override
  final ExternalDedicatedHostState state;
}

class _Control extends CommonServiceBase {
  final commands = <String>[];
  bool reject = false;
  final room = ServerState(
    port: 26143,
    playerList: [
      ServerPlayer(id: '23', name: 'QA player', teamId: 1, localSession: 7),
    ],
  );
  @override
  Future<CommonState> getInfo(grpc.ServiceCall call, Empty request) async =>
      CommonState(server: room);

  @override
  Future<Empty> runCommand(
    grpc.ServiceCall call,
    RunCommandRequest request,
  ) async {
    if (reject) throw const grpc.GrpcError.failedPrecondition('Map loading');
    commands.add(request.command);
    return Empty();
  }

  Future<void> waitForCount(int count) async {
    for (int i = 0; i < 100 && commands.length < count; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(commands, hasLength(count));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'local RPC keeps commands scoped to the room and applies manual bans on reconnect',
    () async {
      final tmp = await Directory.systemTemp.createTemp('kyber-commands-');
      Hive.init(tmp.path);
      await Hive.openBox<dynamic>('data');
      final control = _Control();
      final rpc = grpc.Server.create(services: [control]);
      await rpc.serve(address: InternetAddress.loopbackIPv4, port: 0);
      final host = _Host(rpc.port!);
      sl.registerSingleton<ExternalDedicatedHostService>(host);
      final cubit = ModerationCubit();
      addTearDown(() async {
        await cubit.close();
        await rpc.shutdown();
        await sl.reset();
        host.dispose();
        await Hive.close();
        await tmp.delete(recursive: true);
      });
      await cubit.selectServer();
      expect(cubit.state.localControl, isTrue);
      final player = cubit.state.players.single;
      cubit.swapTeam(player);
      await control.waitForCount(1);
      expect(control.commands.last, 'Kyber.SetTeamById 23 2 7');
      cubit.toggleSessionModerator(player);
      await control.waitForCount(2);
      expect(control.commands.last, 'Kyber.LocalModerator 7 1');
      control.room.playerList.single.localModerator = true;
      await cubit.refreshLocalState();
      cubit.toggleSessionModerator(cubit.state.players.single);
      await control.waitForCount(3);
      expect(control.commands.last, 'Kyber.LocalModerator 7 0');
      cubit.broadcast('/Kyber.Restart');
      await control.waitForCount(4);
      expect(control.commands.last, 'Kyber.Broadcast /Kyber.Restart');
      await cubit.kickPlayer('23', reason: 'test');
      expect(control.commands.last, 'Kyber.KickPlayerById 23 test');
      control.reject = true;
      await expectLater(
        cubit.banPlayer(id: '23', reason: 'test', duration: Duration.zero),
        throwsA(isA<grpc.GrpcError>()),
      );
      expect(cubit.state.localBlacklistEntries, isEmpty);
      control.reject = false;
      final before = control.commands.length;
      final banned = cubit.stream
          .firstWhere((s) => s.localBlacklistEntries.isNotEmpty)
          .timeout(const Duration(seconds: 3));
      cubit.sendCommand('/Kyber.BanPlayerById 23 manual ban');
      await banned;
      await control.waitForCount(before + 1);
      expect(cubit.state.localBlacklistEntries.single.id, '23');
      expect(control.commands.last, 'Kyber.BanPlayerById 23 manual ban');
      control.room.playerList.single.localSession = 12;
      await cubit.refreshLocalState();
      expect(control.commands.last, 'Kyber.BanPlayerById 23 manual ban');
      expect(control.commands.length, before + 2);
      await cubit.unbanPlayer('23');
      await cubit.refreshLocalState();
      expect(control.commands.length, before + 2);
      expect(cubit.state.localBlacklistEntries, isEmpty);
    },
  );
}
