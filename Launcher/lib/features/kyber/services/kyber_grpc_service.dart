import 'dart:io';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:grpc/grpc.dart';
import 'package:kyber/gen/Proto/kyber_interface.pbgrpc.dart'
    hide CustomLevelDataRequest, CustomLevelDataResponse, InitializeRequest;
import 'package:kyber/kyber.dart' hide Server;
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/core.dart';
import 'package:kyber_launcher/features/kyber/providers/kyber_status_cubit.dart';
import 'package:kyber_launcher/features/maxima/services/maxima_instance_service.dart';
import 'package:kyber_launcher/features/mods/services/level_declaration_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:logging/logging.dart';

class LauncherService extends LauncherCommonServiceBase {
  @override
  Future<InitializeRequest> initialize(ServiceCall _, Empty __) {
    return Future.value(sl.get<KyberGRPCServer>().getInitializeRequest());
  }

  @override
  Future<CustomLevelDataResponse> getCustomLevelData(
    ServiceCall call,
    CustomLevelDataRequest req,
  ) {
    final instance = sl.get<MaximaInstanceService>().primaryInstance;
    if (instance == null) {
      throw Exception(
        'No Maxima game instance is registered in MaximaInstanceService',
      );
    }

    final levelService = sl.get<LevelDeclarationService>();
    final collection = ModCollectionMetaData(
      localId: '',
      title: '',
      mods: instance.mods.map((e) => e.toCollectionMod()).toList(),
    );
    final map = levelService.getMapByMode(
      map: req.map,
      mode: req.mode,
      collection: collection,
    );
    final mode = levelService.getModeName(
      mode: req.mode,
      collection: collection,
    );

    return Future.value(
      CustomLevelDataResponse(mapName: map?.name, modeName: mode),
    );
  }

  @override
  Future<Empty> onServerJoined(ServiceCall call, Empty request) {
    final status = navigatorKey.currentContext!.read<KyberStatusCubit>();
    status.joinSignal.onJoined();
    status.onTick();
    Logger.root.info('Server joined notification received');
    return Future.value(Empty());
  }

  @override
  Future<Empty> onServerLeft(ServiceCall call, Empty request) {
    final status = navigatorKey.currentContext!.read<KyberStatusCubit>();
    status.joinSignal.onLeft();
    status.onTick();
    Logger.root.info('Server left notification received');
    return Future.value(Empty());
  }
}

class KyberGRPCServer {
  final _logger = Logger('grpc_server');

  Server? _server;
  InitializeRequest? _initializeRequest;

  InitializeRequest getInitializeRequest() {
    final request = _initializeRequest;
    if (request == null) {
      throw Exception('Initialize request is not set');
    }

    return _initializeRequest!;
  }

  void setInitializeRequest(InitializeRequest request) {
    _initializeRequest = request;
  }

  Future<void> start() async {
    if (_server != null) {
      _logger.fine('gRPC server is already running');
      return;
    }

    _logger.info('Starting gRPC server');
    _server = Server.create(
      services: [
        LauncherService(),
      ],
      errorHandler: (error, trace) {
        _logger.severe('An error occurred: $error', error, trace);
      },
    );

    final port = await KyberNetworkHelper.findAvailablePort();
    await _server?.serve(address: InternetAddress.loopbackIPv4, port: port);
    ProcessEnv.set('KYBER_LAUNCHER_PORT', port.toString());

    _logger.info('Server listening on port $port');
  }

  Future<void> dispose() async {
    final server = _server;
    _server = null;
    await server?.shutdown();
  }
}
