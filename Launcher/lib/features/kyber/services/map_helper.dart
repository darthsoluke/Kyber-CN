import 'package:collection/collection.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/kyber/models/mode.dart';
import 'package:kyber_launcher/features/map_rotation/services/custom_rotation_service.dart';
import 'package:kyber_launcher/gen/assets.gen.dart';

class MapHelper {
  static KyberMap? getMap(String mode, String map) {
    final kMap = getMapsForMode(mode).where((x) => x.map == map).firstOrNull;
    /*if (kMap == null) {
      final kMap = maps.firstWhereOrNull((e) => e['map'] == map);
      if (kMap != null) {
        return KyberMap(map: kMap['map']!, name: kMap['name']!);
      }
    }*/

    return kMap;
  }

  static Mode? getMode(String mode) {
    return KyberMapService.gameModes
        .where((element) => element.mode == mode)
        .firstOrNull;
  }

  static AssetGenImage? getImageForMap(String map) {
    final image = Assets.images.maps.values.firstWhereOrNull(
      (x) => x.path.contains(map.replaceAll('/', '-')),
    );
    if (image != null) {
      return image;
    }

    return Assets.images.kyberNoImage;
  }

  static List<KyberMap> getMapsForMode(String x) {
    final mode = KyberMapService.gameModes
        .where((element) => element.mode == x)
        .firstOrNull;
    if (mode == null) {
      return [];
    }

    return [
      for (final id in mode.maps) KyberMap(map: id, name: getMapName(mode, id)),
    ];
  }

  static String getMapName(Mode mode, String map) {
    final custom = mode.mapOverrides?.firstWhereOrNull((x) => x.map == map);
    if (custom != null && custom.name.isNotEmpty) return custom.name;
    return KyberMapService.maps.firstWhereOrNull(
          (x) => x['map'] == map,
        )?['name'] ??
        map;
  }
}
