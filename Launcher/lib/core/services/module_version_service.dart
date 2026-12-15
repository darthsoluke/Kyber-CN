import 'dart:io';

import 'package:collection/collection.dart';
import 'package:ffi/ffi.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/gen/rust/api/archive.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/main.dart';
import 'package:logging/logging.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart';
import 'package:rhttp/rhttp.dart';
import 'package:win32/win32.dart';
import 'package:win32_registry/win32_registry.dart';

const kyberCnReleases = 'https://github.com/darthsoluke/Kyber-CN/releases';
const _installerKey =
    r'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\KyberCN.Win64_is1';

String _bundledModulePath() =>
    join(dirname(Platform.resolvedExecutable), 'module');

enum VersionModule {
  //launcher,
  module,
  installer,
}

extension VersionModuleExtension on VersionModule {
  Future<String?> getCurrentVersion() async {
    switch (this) {
      case VersionModule.module:
        final x = File(join(_bundledModulePath(), 'VERSION'));

        if (!x.existsSync()) {
          return null;
        }

        return x.readAsStringSync();
      case VersionModule.installer:
        final info = await PackageInfo.fromPlatform();

        return '${info.version}+${info.buildNumber}';
    }
  }

  Future<void> setReleaseChannel(String channel) async {
    if (this == VersionModule.module) {
      await box.put('${name}_release_channel', channel);
    }
  }

  String get releaseChannel {
    if (this == VersionModule.installer) return 'KyberCN';
    return box.get('${name}_release_channel') as String? ?? 'stable';
  }

  List<String> get requiredFiles {
    switch (this) {
      case VersionModule.installer:
        return [];
      case VersionModule.module:
        final modulePath = _bundledModulePath();
        return [
          '$modulePath/vivoxsdk.dll',
          '$modulePath/VanillaBundleAggregation.kb',
          '$modulePath/Kyber.dll',
          '$modulePath/ca_root.pem',
        ];
    }
  }

  String get name {
    switch (this) {
      case VersionModule.installer:
        return 'KyberCN.Win64';
      case VersionModule.module:
        return 'kyber-module';
    }
  }
}

class ModuleVersionService {
  final _logger = Logger('version_service');

  Directory get _bundledModuleDirectory =>
      Directory(join(dirname(Platform.resolvedExecutable), 'module'));
  File get _bundledModuleArchive =>
      File(join(_bundledModuleDirectory.path, 'kyber-module.zip'));

  void _tryClearReadOnly(String fileOrDirPath) {
    if (!Platform.isWindows) {
      return;
    }

    final pathPtr = fileOrDirPath.toNativeUtf16();
    try {
      final attrs = GetFileAttributes(pathPtr);
      // INVALID_FILE_ATTRIBUTES (0xFFFFFFFF)
      if (attrs == 0xFFFFFFFF) {
        return;
      }

      if ((attrs & FILE_ATTRIBUTE_READONLY) != 0) {
        SetFileAttributes(pathPtr, attrs & ~FILE_ATTRIBUTE_READONLY);
      }
    } catch (_) {
      // Best-effort only.
    } finally {
      calloc.free(pathPtr);
    }
  }

  void _prepareModuleDirectoryForOverwrite(
    String modulePath, {
    required bool includeModFiles,
  }) {
    _tryClearReadOnly(modulePath);
    for (final name in [
      'Kyber.dll',
      'vivoxsdk.dll',
      'ca_root.pem',
      if (includeModFiles) 'VanillaBundleAggregation.kb',
      'VERSION',
      'kyber-module.zip',
    ]) {
      final path = join(modulePath, name);
      if (File(path).existsSync()) {
        _tryClearReadOnly(path);
      }
    }
  }

  bool _hasModuleFiles(
    String modulePath, {
    bool requireModSupport = true,
  }) {
    final required = <String>[
      join(modulePath, 'Kyber.dll'),
      join(modulePath, 'vivoxsdk.dll'),
      join(modulePath, 'ca_root.pem'),
      if (requireModSupport) join(modulePath, 'VanillaBundleAggregation.kb'),
    ];

    return required.every((path) => File(path).existsSync());
  }

  Map<String, List<int>> _captureBundledOverrides(String modulePath) {
    final overrides = <String, List<int>>{};
    for (final name in [
      'Kyber.dll',
      'vivoxsdk.dll',
      'ca_root.pem',
      'VERSION',
    ]) {
      final file = File(join(modulePath, name));
      if (!file.existsSync()) {
        continue;
      }

      overrides[name] = file.readAsBytesSync();
    }

    return overrides;
  }

  void _restoreBundledOverrides(
    String modulePath,
    Map<String, List<int>> overrides,
  ) {
    for (final entry in overrides.entries) {
      final file = File(join(modulePath, entry.key));
      _tryClearReadOnly(file.path);
      file.writeAsBytesSync(entry.value, flush: true);
    }
  }

  bool hasBundledModule({bool requireModSupport = true}) {
    return _hasModuleFiles(
          _bundledModuleDirectory.path,
          requireModSupport: requireModSupport,
        ) ||
        _bundledModuleArchive.existsSync();
  }

  Future<bool> installBundledModuleIfAvailable({
    bool requireModSupport = true,
  }) async {
    final sourceDir = _bundledModuleDirectory;
    if (!sourceDir.existsSync()) {
      return false;
    }

    if (!_hasModuleFiles(
          sourceDir.path,
          requireModSupport: requireModSupport,
        ) &&
        !_bundledModuleArchive.existsSync()) {
      return false;
    }

    if (!sourceDir.existsSync()) {
      sourceDir.createSync(recursive: true);
    }

    if (_hasModuleFiles(
      sourceDir.path,
      requireModSupport: requireModSupport,
    )) {
      return true;
    }

    if (_bundledModuleArchive.existsSync()) {
      final preservedOverrides = _captureBundledOverrides(sourceDir.path);
      _prepareModuleDirectoryForOverwrite(
        sourceDir.path,
        includeModFiles: requireModSupport,
      );
      await extract(
        filePath: _bundledModuleArchive.path,
        targetDir: sourceDir.path,
      );
      if (preservedOverrides.isNotEmpty) {
        _restoreBundledOverrides(sourceDir.path, preservedOverrides);
      }
      _prepareModuleDirectoryForOverwrite(
        sourceDir.path,
        includeModFiles: requireModSupport,
      );
    }

    final prepared = _hasModuleFiles(
      sourceDir.path,
      requireModSupport: requireModSupport,
    );
    if (prepared) {
      _logger.info('Prepared bundled module in ${sourceDir.path}');
    }

    return prepared;
  }

  bool hasLaunchableModule({bool requireModSupport = true}) {
    return _hasModuleFiles(
      _bundledModuleDirectory.path,
      requireModSupport: requireModSupport,
    );
  }

  Future<String> getLaunchModuleDirectory({
    bool requireModSupport = true,
  }) async {
    if (await installBundledModuleIfAvailable(
      requireModSupport: requireModSupport,
    )) {
      return _bundledModuleDirectory.path;
    }

    return _bundledModuleDirectory.path;
  }

  Future<String> getRuntimeVersion({
    VersionModule module = VersionModule.module,
    String? moduleDirectory,
  }) async {
    if (module == VersionModule.module && moduleDirectory != null) {
      final versionFile = File(join(moduleDirectory, 'VERSION'));
      if (versionFile.existsSync()) {
        final bundledVersion = versionFile.readAsStringSync().trim();
        if (bundledVersion.isNotEmpty) {
          return bundledVersion;
        }
      }
    }

    final currentVersion = await module.getCurrentVersion();
    if (currentVersion != null && currentVersion.isNotEmpty) {
      return currentVersion;
    }

    final cachedVersion = box.get(module.name) as String?;
    if (cachedVersion != null && cachedVersion.isNotEmpty) {
      return cachedVersion;
    }

    return 'local';
  }

  bool isStandalone() {
    if (!Platform.isWindows) return true;

    RegistryKey? key;
    try {
      key = Registry.openPath(RegistryHive.currentUser, path: _installerKey);
      final location = key.getStringValue('InstallLocation')?.trim();
      return location == null ||
          location.isEmpty ||
          !equals(location, dirname(Platform.resolvedExecutable));
    } on WindowsException {
      return true;
    } finally {
      key?.close();
    }
  }

  Future<bool> checkChannel({
    required VersionModule module,
    required String channel,
  }) async {
    if (module == VersionModule.installer) {
      return channel.trim().toLowerCase() ==
          module.releaseChannel.toLowerCase();
    }

    final rq = ServiceVersionsRequest(id: module.name, channel: channel);
    final versions = await sl.get<KyberGRPCService>().launcherClient.versions(
      rq,
    );
    return versions.versions.isNotEmpty &&
        versions.versions.firstWhereOrNull((x) => x.isLatest) != null;
  }

  Future<bool> updateAvailable({
    required VersionModule module,
    String? channel,
    KyberGRPCService? service,
  }) async {
    // KyberCN ships complete releases, not upstream launcher artifacts.
    if (module == VersionModule.installer) return false;

    channel ??= module.releaseChannel;
    final rq = ServiceVersionsRequest(id: module.name, channel: channel);
    final versions = await (service ?? sl.get<KyberGRPCService>())
        .launcherClient
        .versions(rq);

    final currentVersion = await module.getCurrentVersion();
    final latestVersion = versions.versions.firstWhereOrNull((x) => x.isLatest);
    if (currentVersion == null) {
      _logger.info('No version found for ${module.name}.');
      return true;
    }

    if (latestVersion == null) {
      _logger.info(
        'No latest version found for ${module.name}. Switching to stable.',
      );
      await module.setReleaseChannel('stable');
      return true;
    }

    if (latestVersion.version != currentVersion) {
      _logger.info(
        'New version available for ${module.name}: ${latestVersion.version}',
      );
      return true;
    }

    if (module.requiredFiles.any((x) => !File(x).existsSync())) {
      _logger.info('Required files missing for ${module.name}.');
      return true;
    }

    return false;
  }

  Future<void> updateVersion({
    required VersionModule module,
    String? channel,
    String? token,
    KyberGRPCService? service,
    void Function(int, int)? onProgress,
  }) async {
    if (module == VersionModule.installer) {
      throw UnsupportedError('KyberCN: $kyberCnReleases');
    }

    final x = service ?? sl.get<KyberGRPCService>();
    channel ??= module.releaseChannel;
    final versions = await x.launcherClient.versions(
      ServiceVersionsRequest(id: module.name, channel: channel),
    );
    final latestVersion = versions.versions
        .where((x) => x.isLatest)
        .firstOrNull;

    if (latestVersion == null) {
      NotificationService.showNotification(
        message:
            'No latest version found for "${module.name}" on channel "$channel".',
      );
      _logger.warning('No latest version found for ${module.name}');
      return;
    }

    _logger.info('Updating ${module.name} to version ${latestVersion.version}');

    final download = await x.launcherClient.downloadUrl(
      ServiceVersionDownloadUrlRequest(
        id: module.name,
        version: latestVersion.version,
        channel: channel,
      ),
    );
    final filename = basename(download.url).split('?').first;
    final downloadDir = _bundledModulePath();
    final downloadPath = join(downloadDir, filename);
    final downloadDirectory = Directory(downloadDir);

    if (!downloadDirectory.existsSync()) {
      downloadDirectory.createSync(recursive: true);
    }

    _logger.fine('Downloading to $downloadPath');

    final file = File(downloadPath);
    if (file.existsSync()) {
      file.deleteSync();
    }

    final raf = file.openSync(mode: FileMode.write);

    try {
      final stream = await Rhttp.getStream(
        download.url,
        onReceiveProgress: onProgress,
      );

      await stream.body.forEach(raf.writeFromSync);
    } finally {
      raf.closeSync();
    }

    _logger.fine('Extracting artifact...');
    _prepareModuleDirectoryForOverwrite(downloadDir, includeModFiles: true);
    await extract(filePath: downloadPath, targetDir: downloadDir);
    _prepareModuleDirectoryForOverwrite(downloadDir, includeModFiles: true);

    try {
      File(downloadPath).deleteSync();
    } catch (_) {}

    await box.put(module.name, latestVersion.version);
    File(join(downloadDir, 'VERSION')).writeAsStringSync(latestVersion.version);
    _logger.info('Updated ${module.name} to version ${latestVersion.version}');
  }
}
