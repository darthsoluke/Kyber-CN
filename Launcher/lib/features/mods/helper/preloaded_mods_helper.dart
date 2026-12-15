import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/main.dart' show box;
import 'package:logging/logging.dart';
import 'package:path/path.dart';
import 'package:uuid/uuid.dart';

class PreloadCache {
  PreloadCache(String basePath)
    : directory = Directory(
        join(
          Directory(basePath).resolveSymbolicLinksSync(),
          '.kyber-preloaded',
        ),
      );

  final Directory directory;

  String _key(File file) => 'preload:${sha256.convert(utf8.encode(file.path))}';

  Future<void> prepare() async {
    await directory.create();
    if (!equals(await directory.resolveSymbolicLinks(), directory.path)) {
      throw FileSystemException('Invalid preload cache', directory.path);
    }
  }

  Future<void> record(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    await box.put(_key(file), digest.toString());
  }

  Future<void> removeStale(String relativePath) async {
    if (!equals(dirname(relativePath), basename(directory.path))) return;
    final file = File(join(directory.path, basename(relativePath)));
    final key = _key(file);
    final expected = box.get(key);
    if (expected == null) return;
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    final digest = await sha256.bind(file.openRead()).first;
    if (digest.toString() == expected) await file.delete();
    await box.delete(key);
  }
}

class PreloadedModsHelper {
  static Future<List<String>> preloadMods() async {
    final modsToPreload = await sl<KyberGRPCService>().launcherClient
        .getPreloadedMods(Empty());
    var installedMods = sl.get<ModService>().mods;
    final cache = PreloadCache(ModService.getBasePath());
    await cache.prepare();

    for (final mod in installedMods) {
      final shouldKeep = modsToPreload.mods.any(
        (m) => m.name == mod.details.name && m.version == mod.details.version,
      );
      if (!shouldKeep) {
        try {
          await cache.removeStale(mod.filename);
        } catch (e) {
          Logger.root.warning(
            'Failed to remove preloaded mod ${mod.details.name} v${mod.details.version}: $e',
          );
        }
      }
    }

    for (final mod in modsToPreload.mods.toList()) {
      final installed = installedMods.any(
        (m) => m.details.name == mod.name && m.details.version == mod.version,
      );

      if (installed) {
        continue;
      }

      final uuid = const Uuid().v4();
      final file = File(join(cache.directory.path, '$uuid.fbmod'));
      await Dio().download(mod.url, file.path);
      await cache.record(file);
    }

    await sl<ModService>().refresh();
    installedMods = sl.get<ModService>().mods;

    final preloadedMods = modsToPreload.mods.map((mod) {
      final localMod = installedMods.singleWhere(
        (m) => m.details.name == mod.name && m.details.version == mod.version,
      );
      return localMod.filename;
    });

    return preloadedMods.toList();
  }
}
