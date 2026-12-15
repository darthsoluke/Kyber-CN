import 'package:kyber_launcher/core/i18n/localization.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/mods/constants/categories.dart';
import 'package:kyber_launcher/features/mods/services/level_declaration_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:stream_transform/stream_transform.dart';

class ModService with ChangeNotifier {
  ModService({List<FrostyMod>? mods, List<FrostyMod>? hiddenMods}) {
    _mods = mods ?? [];
    _hiddenMods = hiddenMods ?? [];

    if (Preferences.general.setup) {
      unawaited(watchDirectory());
    }
  }

  static final Logger _logger = Logger('mod_service');
  static const String serverHostedCacheDirectory = '.kyber_server_mods';

  late List<FrostyMod> _hiddenMods;
  late List<FrostyMod> _mods;

  Future<void>? _refreshing;

  StreamSubscription<Object?>? _modFileSubscription;

  List<FrostyMod> get mods => List.unmodifiable(_mods);

  List<FrostyMod> get hiddenMods => List.unmodifiable(_hiddenMods);

  bool _paused = false;
  bool _enqueuedRefresh = false;

  static Future<void> setBasePath(String path) async {
    Preferences.general.modsPath = path;
    if (sl.isReadySync<ModService>()) {
      final service = sl.get<ModService>();
      await service.refresh();
      await service.watchDirectory();
    }
  }

  void setPaused(bool paused) {
    _paused = paused;
  }

  static String getBasePath() => Preferences.general.modsPath;

  static Directory getBasePathAsDir() =>
      Directory(Preferences.general.modsPath);

  @override
  void dispose() {
    unawaited(_modFileSubscription?.cancel());
    super.dispose();
  }

  Map<String, List<FrostyMod>> filterByCategory([List<FrostyMod>? mods]) {
    final modsByCategory = <String, List<FrostyMod>>{};
    for (final mod in mods ?? this.mods) {
      if (!modsByCategory.containsKey(mod.details.category)) {
        modsByCategory[mod.details.category] = [];
      }

      modsByCategory[mod.details.category]!.add(mod);
    }

    return modsByCategory;
  }

  Future<void> refresh() {
    if (_refreshing != null) {
      _enqueuedRefresh = true;
      return _refreshing!;
    }
    return _refreshing = _refreshUntilCurrent();
  }

  Future<void> _refreshUntilCurrent() async {
    try {
      do {
        _enqueuedRefresh = false;
        await _refresh();
      } while (_enqueuedRefresh);
    } finally {
      _refreshing = null;
    }
  }

  Future<void> _refresh() async {
    _logger.info('Refreshing mods');

    try {
      final dir = ModService.getBasePathAsDir();
      if (!dir.existsSync()) {
        final fallback = FileHelper.getModsDirectory();
        await fallback.create(recursive: true);
        Preferences.general.modsPath = fallback.path;
        NotificationService.error(
          message: Localization.current.text('failure.modReset'),
        );
      }

      final x = await Future.wait([_loadMods(), _loadCollections()]);
      _mods = [
        ...x[0].where((e) => !extension(e.filename, 2).contains('.bsm')),
        ...x[1],
      ];
      _hiddenMods = x[0]
          .where((e) => extension(e.filename, 2).contains('.bsm'))
          .toList();
      notifyListeners();
    } catch (error, stackTrace) {
      _logger.severe('Failed to refresh mods', error, stackTrace);
      rethrow;
    }
  }

  Future<void> watchDirectory() async {
    try {
      final dir = getBasePathAsDir();
      if (!dir.existsSync()) {
        _logger.warning('Cannot watch directory, it does not exist');
        return;
      }

      if (_modFileSubscription != null) {
        _logger.warning('Cancelling previous file subscription');
        await _modFileSubscription?.cancel();
      }

      _logger.info('Watching directory for changes');
      _modFileSubscription =
          StreamTransformer.fromBind(
            (s) => s.debounce(const Duration(seconds: 2)),
          ).bind(dir.watch(recursive: true)).listen((event) {
            if (event is! FileSystemEvent) {
              return;
            }
            if (_isServerHostedCachePath(event.path, dir.path)) {
              return;
            }
            if (event is FileSystemCreateEvent &&
                    event.path.contains('com.bbflight.background_downloader') ||
                event is FileSystemModifyEvent &&
                    event.path.contains('com.bbflight.background_downloader') ||
                event is FileSystemDeleteEvent &&
                    event.path.contains('com.bbflight.background_downloader')) {
              return;
            }

            if (_paused) {
              return;
            }

            _logger.fine('Detected file system event: $event');
            unawaited(
              refresh().catchError((Object error, StackTrace stackTrace) {
                _logger.severe(
                  'Failed to refresh after a Mod directory change',
                  error,
                  stackTrace,
                );
              }),
            );
          });
    } catch (e, s) {
      _logger.severe('Failed to watch directory:', e, s);
      unawaited(Sentry.captureException(e, stackTrace: s));
      NotificationService.error(
        message: Localization.current.text('failure.modWatch'),
      );
    }
  }

  Future<bool> hasDuplicates() async {
    return mods.toSet().length != mods.length;
  }

  Future<List<FrostyMod>> getDuplicates() async {
    final seen = <FrostyMod>{};
    return mods.where((mod) => !seen.add(mod)).toList(growable: false);
  }

  static Future<ModService> getInstance([Directory? baseDir]) async {
    if (!Preferences.general.setup) {
      return ModService(mods: [], hiddenMods: []);
    }

    if (!FileHelper.getModsDirectory().existsSync()) {
      await FileHelper.getModsDirectory().create(recursive: true);
    }

    final dir = baseDir ?? ModService.getBasePathAsDir();
    if (!dir.existsSync()) {
      await setBasePath(FileHelper.getModsDirectory().path);
      NotificationService.error(
        message: Localization.current.text('failure.modReset'),
      );
    }

    final time = DateTime.now();
    final x = await Future.wait([
      _loadMods(baseDir),
      _loadCollections(baseDir),
    ]);
    final mods = x[0]
        .where((e) => !extension(e.filename, 2).contains('.bsm'))
        .toList();
    final hiddenMods = x[0]
        .where((e) => extension(e.filename, 2).contains('.bsm'))
        .toList();
    final collections = x[1];

    final loadTime = DateTime.now().difference(time).inMilliseconds;
    _logger.info('Loaded ${mods.length} mods in $loadTime ms');

    mods.addAll(collections);

    return ModService(mods: mods, hiddenMods: hiddenMods);
  }

  static Future<List<FrostyMod>> _loadMods([Directory? baseDir]) async {
    baseDir ??= getBasePathAsDir();
    final entities = await baseDir
        .list(recursive: true, followLinks: false)
        .whereType<File>()
        .where((file) => !_isServerHostedCachePath(file.path, baseDir!.path))
        .toList();

    const cores = 2;
    final chunkSize = (entities.length / cores).ceil();

    final chunks = <List<String>>[];
    for (var i = 0; i < entities.length; i += chunkSize) {
      chunks.add(
        entities
            .sublist(
              i,
              i + chunkSize > entities.length ? entities.length : i + chunkSize,
            )
            .map((e) => e.path)
            .toList(),
      );
    }

    _logger.info('Loading mods in $cores chunks');

    final results = await Future.wait(
      List.generate(
        chunks.length,
        (i) => compute(_loadModsI, [baseDir!.path, chunks[i]]),
      ),
    );
    final mods = results.expand((element) => element).toList();

    final stopwatch = Stopwatch()..start();
    final modEntries = <String, ModEntry>{};
    for (final mod in mods.where(
      (element) =>
          kRequiredCategories.contains(
            element.details.category.toLowerCase(),
          ) &&
          element.customFrostyData != null,
    )) {
      final modes = mod.customFrostyData!.modes
          .map(
            (e) => CustomMode(
              e.name,
              e.id,
              e.maxPlayers ?? -1,
              base64.decode(e.image),
            ),
          )
          .toList();
      final maps = mod.customFrostyData!.maps
          .map(
            (e) => CustomMap(
              e.name,
              e.id,
              e.supportedModes ?? [],
              base64.decode(e.image),
            ),
          )
          .toList();

      modEntries[mod.filename] = ModEntry(
        maps,
        modes,
        mod.customFrostyData!.modeMappings ?? {},
        mod.customFrostyData!.modeNameOverrides ?? {},
      );
    }

    sl.get<LevelDeclarationService>().set(modEntries);
    stopwatch.stop();
    _logger.info(
      'Loaded ${modEntries.length} mods with custom level data in '
      '${stopwatch.elapsedMilliseconds} ms',
    );

    return mods;
  }

  static Future<List<FrostyMod>> _loadCollections([Directory? baseDir]) async {
    final resolvedBaseDir = baseDir ?? getBasePathAsDir();
    final entities = await resolvedBaseDir
        .list(recursive: true, followLinks: false)
        .where(
          (entity) =>
              entity is File &&
              entity.path.toLowerCase().endsWith('.fbcollection') &&
              !_isServerHostedCachePath(entity.path, resolvedBaseDir.path),
        )
        .toList();
    return compute(
      _loadCollectionsI,
      [
        resolvedBaseDir.path,
        entities.map((e) => e.path).toList(),
      ],
    );
  }

  static bool _isServerHostedCachePath(String candidate, String basePath) {
    final relativePath = relative(
      normalize(candidate),
      from: normalize(basePath),
    );
    final segments = split(relativePath);
    return segments.isNotEmpty &&
        (segments.first.toLowerCase() == serverHostedCacheDirectory ||
            segments.first.startsWith('.kyber-import-'));
  }
}

Future<List<FrostyMod>> _loadCollectionsI(List<dynamic> args) async {
  final loadedCollections = <FrostyMod>[];
  final y = List<String>.from(
    args[1] as List<String>,
  ).where((x) => x.toLowerCase().endsWith('.fbcollection')).toList();
  await Future.forEach(y, (String element) async {
    try {
      final file = await File(element).open();
      final mod = FrostyCollectionReader(
        file,
        relative(element, from: args[0] as String),
      ).readMod();
      if (mod != null) {
        loadedCollections.add(mod);
      }
    } catch (e) {
      Logger.root.warning('Failed to load mod: $e');
    }
  });
  return loadedCollections;
}

Future<List<FrostyMod>> _loadModsI(List<dynamic> args) async {
  final loadedMods = <FrostyMod>[];
  final y = List<String>.from(
    args[1] as List<String>,
  ).where((x) => x.toLowerCase().endsWith('.fbmod')).toList();

  await Future.forEach(y, (String x) async {
    try {
      final file = await File(x).open();
      final mod = ModReader(
        file,
        relative(x, from: args[0] as String),
      ).readMod();
      if (mod != null) {
        loadedMods.add(mod);
      }
    } catch (e) {
      Logger.root.warning('Failed to load mod: $e');
    }
  });

  return loadedMods;
}
