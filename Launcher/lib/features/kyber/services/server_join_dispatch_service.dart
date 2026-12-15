import 'package:kyber/kyber.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/core/routing/app_router.dart';
import 'package:kyber_launcher/features/kyber/services/server_join_confirmation_service.dart';
import 'package:kyber_launcher/features/kyber/services/server_join_collection_service.dart';
import 'package:kyber_launcher/features/kyber/services/server_join_plan_service.dart';
import 'package:kyber_launcher/features/maxima/dialogs/maxima_start_game_dialog.dart';
import 'package:kyber_launcher/features/maxima/services/maxima_instance_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';
import 'package:logging/logging.dart';

class ServerJoinDispatchService {
  ServerJoinDispatchService({Logger? logger})
    : _logger = logger ?? Logger('server_join_dispatch');

  final Logger _logger;

  static bool sameLoadOrder(List<FrostyMod> active, List<FrostyMod> requested) {
    if (active.length != requested.length) return false;
    for (var i = 0; i < active.length; ++i) {
      final current = active[i];
      final next = requested[i];
      if (modPathKey(current.filename) != modPathKey(next.filename) ||
          current.details.name != next.details.name ||
          current.details.version != next.details.version)
        return false;
    }
    return true;
  }

  Future<void> dispatch({
    required ServerJoinPlan plan,
    required ServerJoinBundle bundle,
    bool requireFreshModLoad = false,
  }) async {
    final confirmation = ServerJoinConfirmationService();
    final clientInstance = sl.get<MaximaInstanceService>().clientInstance;
    _logger.info(
      'DIRECT_STAGE[join.dispatch.begin] '
      'hasClient=${clientInstance != null} '
      'isLan=${plan.isLanServer} apiBackedJoin=${plan.apiBackedJoin} '
      'id=${plan.request.id} ip=${plan.request.ip}:${plan.request.port} '
      'type=${plan.request.type.name} '
      'joinTokenPresent=${plan.request.joinToken.isNotEmpty} '
      'passwordPresent=${plan.request.password.isNotEmpty} '
      'collectionMods=${bundle.collection.mods.length} '
      'launchMods=${bundle.launchMods.length} '
      'requireFreshModLoad=$requireFreshModLoad',
    );
    if (clientInstance == null) {
      _logger.info('LAN_STAGE[join.dispatch.launch_game]');
      final result = await showKyberDialog<MaximaLaunchResult>(
        barrierDismissible: false,
        dismissWithEsc: false,
        context: navigatorKey.currentContext!,
        builder: (_) => MaximaStartGameDialog(
          mods: bundle.launchMods,
          initializeRequest: InitializeRequest(
            joinServer: plan.request,
            modData: bundle.modData,
          ),
        ),
      );
      if (result?.cancelled == true) return;
      if (result?.success != true) {
        _logger.warning(
          'DIRECT_STAGE[join.dispatch.launch_game.failed] '
          'message=${result?.message ?? ''}',
        );
        throw StateError(
          result?.message ?? 'BFII launch did not complete successfully.',
        );
      }
      _logger.info('DIRECT_STAGE[join.dispatch.launch_game.done]');
      return;
    }

    if (requireFreshModLoad ||
        !sameLoadOrder(clientInstance.mods, bundle.launchMods)) {
      _logger.warning(
        'MOD_SYNC[join.dispatch.blocked] reason=running_client_stale_mods '
        'pid=${clientInstance.pid}',
      );
      throw StateError('Running game mod mismatch');
    }

    _logger.info('LAN_STAGE[join.dispatch.live_rpc]');
    confirmation.resetJoinSignal();
    await clientInstance.clientService.client.joinServer(plan.request);
    _logger.info(
      'DIRECT_STAGE[join.dispatch.live_rpc.sent] pid=${clientInstance.pid}',
    );
    await confirmation.waitForJoin(clientInstance, plan.request);
    _logger.info(
      'DIRECT_STAGE[join.dispatch.live_rpc.confirmed] '
      'pid=${clientInstance.pid}',
    );
  }
}
