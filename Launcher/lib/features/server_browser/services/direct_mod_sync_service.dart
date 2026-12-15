import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dio/dio.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/features/mods/helper/mod_helper.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/server_browser/models/direct_mod_sync_manifest.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

class DirectModSyncException implements Exception {
  const DirectModSyncException(this.message);

  final String message;

  @override
  String toString() => message;
}

class DirectModSyncService {
  DirectModSyncService({Dio? dio, Logger? logger})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 30),
              sendTimeout: const Duration(seconds: 10),
            ),
          ),
      _logger = logger ?? Logger('direct_mod_sync');

  final Dio _dio;
  final Logger _logger;
  final Map<String, _FileDigestCacheEntry> _digestCache = {};

  static const int _maxManifestBytes = 4 * 1024 * 1024;

  Future<DirectModSyncManifest?> fetchManifest(Server server) async {
    if (server.meta[LanServerMetadata.modSyncEnabledKey] != '1') {
      _logger.info('MOD_SYNC[client.skip] reason=disabled server=${server.id}');
      return null;
    }

    final manifestUrl =
        server.meta[LanServerMetadata.modSyncManifestUrlKey]?.trim() ?? '';
    if (manifestUrl.isEmpty) {
      throw const DirectModSyncException(
        'Server enabled Mod sync but did not advertise a manifest URL.',
      );
    }

    final uri = Uri.tryParse(manifestUrl);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw DirectModSyncException(
        'Server advertised an invalid Mod sync manifest URL: $manifestUrl',
      );
    }
    if (_normalizeHost(uri.host) != _normalizeHost(server.ip)) {
      throw DirectModSyncException(
        'Server Mod sync host does not match the selected server: '
        '${uri.host} != ${server.ip}',
      );
    }

    final expectedHash =
        server.meta[LanServerMetadata.modSyncManifestSha256Key]?.trim() ?? '';
    if (!RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(expectedHash)) {
      throw const DirectModSyncException(
        'Server enabled Mod sync without a valid manifest SHA-256.',
      );
    }

    try {
      _logger.info('MOD_SYNC[client.manifest.fetch] url=$manifestUrl');
      final response = await _dio.get<ResponseBody>(
        manifestUrl,
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (status) => status == HttpStatus.ok,
        ),
      );
      final responseBody = response.data;
      if (responseBody == null) {
        throw DirectModSyncException(
          'Server Mod sync manifest is empty: $manifestUrl',
        );
      }
      final bytes = <int>[];
      await for (final chunk in responseBody.stream) {
        if (bytes.length + chunk.length > _maxManifestBytes) {
          throw const DirectModSyncException(
            'Server Mod sync manifest exceeds the 4 MiB limit.',
          );
        }
        bytes.addAll(chunk);
      }
      if (bytes.isEmpty) {
        throw DirectModSyncException(
          'Server Mod sync manifest is empty: $manifestUrl',
        );
      }
      final actualHash = crypto.sha256.convert(bytes).toString();
      if (actualHash.toLowerCase() != expectedHash.toLowerCase()) {
        throw DirectModSyncException(
          'Server Mod sync manifest hash mismatch. Expected $expectedHash, '
          'got $actualHash.',
        );
      }
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic>) {
        throw const DirectModSyncException(
          'Server Mod sync manifest is not a JSON object.',
        );
      }

      final manifest = DirectModSyncManifest.fromJson(json, manifestUri: uri);
      for (final serverMod in server.mods) {
        if (manifest.entriesFor(serverMod).isEmpty) {
          throw DirectModSyncException(
            'Server Mod sync manifest is incomplete: '
            '${serverMod.name} ${serverMod.version} has no files.',
          );
        }
      }

      _logger.info(
        'MOD_SYNC[client.manifest.ready] url=$manifestUrl '
        'files=${manifest.entries.length}',
      );
      return manifest;
    } on DirectModSyncException {
      rethrow;
    } on DioException catch (error) {
      throw DirectModSyncException(
        'Could not read the server Mod manifest: ${error.message}',
      );
    } on FormatException catch (error) {
      throw DirectModSyncException(
        'Server Mod manifest is invalid: ${error.message}',
      );
    } on Object catch (error) {
      throw DirectModSyncException(
        'Could not process the server Mod manifest: $error',
      );
    }
  }

  Future<bool> isInstalled(
    ServerMod mod,
    DirectModSyncManifest? manifest, {
    bool forceRehash = false,
  }) async {
    if (manifest == null) {
      return ModHelper.isInstalled(mod.name, mod.version);
    }

    final entries = manifest.entriesFor(mod);
    if (entries.isEmpty) {
      return false;
    }
    if (!sl.isReadySync<ModService>()) {
      return false;
    }

    final basePath = ModService.getBasePath();
    for (final entry in entries) {
      final exactFile = File(
        p.joinAll([basePath, ...p.posix.split(entry.relativePath)]),
      );
      if (await _matchesHash(
        exactFile,
        entry.sha256,
        entry.fileSize,
        forceRehash: forceRehash,
      )) {
        continue;
      }
      _logger.info(
        'MOD_SYNC[client.mod.missing_or_mismatch] '
        'name=${mod.name} version=${mod.version} file=${entry.fileName}',
      );
      return false;
    }

    return true;
  }

  Future<bool> _matchesHash(
    File file,
    String expectedHash,
    int expectedSize, {
    required bool forceRehash,
  }) async {
    if (!file.existsSync()) {
      return false;
    }

    final stat = await file.stat();
    if (stat.size != expectedSize) {
      return false;
    }
    final cacheKey = p.normalize(file.path).toLowerCase();
    final cached = _digestCache[cacheKey];
    late final String digest;
    if (!forceRehash &&
        cached != null &&
        cached.length == stat.size &&
        cached.modified == stat.modified) {
      digest = cached.sha256;
    } else {
      digest = (await crypto.sha256.bind(file.openRead()).first).toString();
      _digestCache[cacheKey] = _FileDigestCacheEntry(
        length: stat.size,
        modified: stat.modified,
        sha256: digest,
      );
    }
    return digest.toLowerCase() == expectedHash.toLowerCase();
  }

  static String _normalizeHost(String value) {
    final host = value.trim().toLowerCase();
    if (host.startsWith('[') && host.endsWith(']')) {
      return host.substring(1, host.length - 1);
    }
    return host;
  }
}

class _FileDigestCacheEntry {
  const _FileDigestCacheEntry({
    required this.length,
    required this.modified,
    required this.sha256,
  });

  final int length;
  final DateTime modified;
  final String sha256;
}
