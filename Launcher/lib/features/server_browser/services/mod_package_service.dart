import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/download_manager/services/server_hosted_mod_file_service.dart';
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/direct_mod_sync_service.dart';
import 'package:path/path.dart' as p;

class ModPackageService {
  ModPackageService(this.sync, this.library) {
    if (!p.isAbsolute(library.path))
      throw const FormatException('Missing Mod library');
  }
  final DirectModSyncService sync;
  final Directory library;
  static const _files = ServerHostedModFileService();

  String _digest(Server server) {
    final value = server.meta[LanServerMetadata.modSyncManifestSha256Key] ?? '';
    if (!RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(value)) {
      throw const DirectModSyncException('Invalid room manifest digest');
    }
    return value.toLowerCase();
  }

  File _cached(Server server) => File(
    p.join(library.path, '.kyber_server_mods', '${_digest(server)}.json'),
  );

  Future<void> remember(Server server) async {
    final file = _cached(server);
    await _ensureParent(file);
    if (sha256.convert(sync.manifestBytes).toString() != _digest(server)) {
      throw const DirectModSyncException('Mod manifest hash mismatch');
    }
    final stage = await file.parent.createTemp('manifest-');
    try {
      final tmp = File(p.join(stage.path, 'manifest.json'));
      await tmp.writeAsBytes(sync.manifestBytes, flush: true);
      await tmp.rename(file.path);
    } finally {
      await stage.delete(recursive: true);
    }
  }

  Future<DirectModSyncManifest?> cached(Server server) async {
    final file = _cached(server);
    if (!await file.exists()) return null;
    if (await file.length() > 4 * 1024 * 1024) return null;
    final bytes = await file.readAsBytes();
    if (sha256.convert(bytes).toString() != _digest(server)) return null;
    return sync.parseManifest(server, bytes, null);
  }

  Future<DirectModSyncManifest> _read(Server server, File file) async {
    if (!await file.exists() || await file.length() > 4 * 1024 * 1024) {
      throw const DirectModSyncException('Missing package manifest');
    }
    return sync.parseManifest(server, await file.readAsBytes(), null);
  }

  Future<void> _ensureParent(File target) async {
    final base = await library.resolveSymbolicLinks();
    var dir = Directory(base);
    for (final part in p.split(
      p.relative(target.parent.path, from: library.path),
    )) {
      if (part == '..' || p.isAbsolute(part))
        throw const FormatException('Unsafe package path');
      dir = Directory(p.join(dir.path, part));
      await dir.create();
      if (!p.equals(await dir.resolveSymbolicLinks(), dir.path))
        throw const FormatException('Unsafe cache directory');
    }
    if (await FileSystemEntity.isLink(target.path))
      throw const FormatException('Unsafe cache file');
  }

  Future<bool> _matches(File file, DirectModSyncEntry entry) async =>
      await file.exists() &&
      await file.length() == entry.fileSize &&
      (await sha256.bind(file.openRead()).first).toString() == entry.sha256;

  Future<void> _install(File source, DirectModSyncEntry entry) async {
    final target = File(
      p.joinAll([library.path, ...p.posix.split(entry.relativePath)]),
    );
    await _ensureParent(target);
    final partial = File(_files.partialFilename(target.path));
    // A simultaneous background download owns its partial file.
    if (await partial.exists())
      throw const DirectModSyncException('Mod transfer conflict');
    await partial.create(exclusive: true);
    try {
      await source.copy(partial.path);
      if (!await _matches(partial, entry))
        throw const DirectModSyncException('Mod file hash mismatch');
      await _files.promote(partialFile: partial, finalFile: target);
    } finally {
      if (await partial.exists()) await partial.delete();
    }
  }

  Future<DirectModSyncManifest> importFolder(
    Server server,
    Directory folder, {
    required bool Function() active,
    void Function(int, int)? progress,
  }) async {
    final base = await folder.resolveSymbolicLinks();
    final manifest = await _read(server, File(p.join(base, 'manifest.json')));
    progress?.call(0, manifest.entries.length);
    await reuseLocal(manifest, active: active);
    for (final entry in manifest.entries) {
      if (!active()) throw const DirectModSyncException('Mod import cancelled');
      if (!await sync.hasFile(entry)) {
        final source = File(
          p.join(base, 'mods', '${entry.id}', entry.fileName),
        );
        if (!await source.exists() ||
            !p.isWithin(base, await source.resolveSymbolicLinks()) ||
            await source.length() != entry.fileSize) {
          throw const DirectModSyncException('Missing package file');
        }
        await _install(source, entry);
      }
      progress?.call(entry.id + 1, manifest.entries.length);
    }
    if (!active()) throw const DirectModSyncException('Mod import cancelled');
    await remember(server);
    return manifest;
  }

  // Match files by digest rather than trusting a display name or version.
  Future<void> reuseLocal(
    DirectModSyncManifest manifest, {
    required bool Function() active,
    void Function(int done, int total)? progress,
  }) async {
    final missing = <int, List<DirectModSyncEntry>>{};
    var done = 0;
    final total = manifest.entries.length;
    progress?.call(0, total);
    for (final entry in manifest.entries) {
      if (!active()) return;
      if (!await sync.hasFile(entry)) {
        (missing[entry.fileSize] ??= []).add(entry);
      } else {
        progress?.call(++done, total);
      }
    }
    if (missing.isEmpty) return;
    final base = await library.resolveSymbolicLinks();
    await for (final item in Directory(
      base,
    ).list(recursive: true, followLinks: false)) {
      if (!active() || missing.isEmpty) return;
      if (item is! File ||
          !const {
            '.fbmod',
            '.fbcollection',
          }.contains(p.extension(item.path).toLowerCase()))
        continue;
      final stat = await item.stat();
      final size = stat.size;
      final entries = missing[size];
      if (entries == null) continue;
      final digest = await sync.fileDigest(item, snapshot: stat);
      final path = p.split(p.relative(item.path, from: base)).join('/');
      for (final entry
          in entries
              .where(
                (e) =>
                    e.sha256 == digest &&
                    p.extension(e.fileName).toLowerCase() ==
                        p.extension(item.path).toLowerCase(),
              )
              .toList()) {
        if (!active()) return;
        entry.useLocalFile(path);
        progress?.call(++done, total);
        entries.remove(entry);
      }
      if (entries.isEmpty) missing.remove(size);
    }
  }

  Future<Directory> exportRoom(
    Server server,
    Directory destination, {
    required bool Function() active,
    required void Function(int, int) progress,
  }) async {
    if (!InternetAddress(server.ip).isLoopback)
      throw ArgumentError('Local room required');
    final base = await library.resolveSymbolicLinks();
    final exportPath = await destination.resolveSymbolicLinks();
    if (p.equals(base, exportPath) || p.isWithin(base, exportPath)) {
      throw const DirectModSyncException('Export inside mod library');
    }
    final manifest = await sync.fetchManifest(server);
    if (manifest == null)
      throw const DirectModSyncException('Missing package manifest');
    final dir = Directory(
      p.join(destination.path, 'KyberCN-${_digest(server).substring(0, 16)}'),
    );
    if (await dir.exists())
      throw const FileSystemException('Package already exists');
    if (!active()) throw const DirectModSyncException('Mod export cancelled');
    final tmp = await destination.createTemp('.kyber-import-');
    final client = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 30),
      ),
    );
    try {
      for (final entry in manifest.entries) {
        if (!active())
          throw const DirectModSyncException('Mod export cancelled');
        final file = File(
          p.join(tmp.path, 'mods', '${entry.id}', entry.fileName),
        );
        await file.parent.create(recursive: true);
        await client.download(
          entry.downloadUrl,
          file.path,
          options: Options(
            followRedirects: false,
            validateStatus: (code) => code == 200,
          ),
        );
        if (!await _matches(file, entry))
          throw const DirectModSyncException('Mod file hash mismatch');
        progress(entry.id + 1, manifest.entries.length);
      }
      if (!active()) throw const DirectModSyncException('Mod export cancelled');
      await File(
        p.join(tmp.path, 'manifest.json'),
      ).writeAsBytes(sync.manifestBytes, flush: true);
      if (!active()) throw const DirectModSyncException('Mod export cancelled');
      return await tmp.rename(dir.path);
    } finally {
      client.close(force: true);
      if (await tmp.exists()) await tmp.delete(recursive: true);
    }
  }
}
