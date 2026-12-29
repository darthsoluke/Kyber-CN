import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:kyber_cli/utils/mod_helper.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:path/path.dart';

const int dedicatedModSyncPort = 26212;
const int dedicatedModSyncMaxFiles = 4096;
const int dedicatedModSyncMaxConcurrentRequests = 16;
const int dedicatedModSyncMaxTotalFileSize = 256 * 1024 * 1024 * 1024;

final class DedicatedServerModSyncException implements Exception {
  const DedicatedServerModSyncException(this.message);

  final String message;

  @override
  String toString() => message;
}

final class DedicatedServerModSyncService {
  DedicatedServerModSyncService({
    required Logger logger,
    this.discoveryPort = 25249,
  }) : _logger = logger;

  final Logger _logger;
  final int discoveryPort;

  HttpServer? _server;
  DedicatedServerModSyncManifest? _manifest;
  int _activeRequests = 0;

  Future<DedicatedServerModSyncManifest?> prepare({
    required List<FrostyMod> gameplayMods,
    int port = dedicatedModSyncPort,
  }) async {
    if (gameplayMods.isEmpty) {
      _logger.info('MOD_SYNC[server.skip] reason=no_gameplay_mods port=$port');
      return null;
    }

    final manifest = await DedicatedServerModSyncManifest.build(
      gameplayMods: gameplayMods,
      port: port,
    );
    if (manifest.mods.isEmpty) {
      _logger.info('MOD_SYNC[server.skip] reason=no_publishable_mods');
      return null;
    }

    return manifest;
  }

  // Open the listener only after BFII has finished spawning its activation helpers.
  Future<void> listen(DedicatedServerModSyncManifest manifest) async {
    final port = manifest.port;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    } on SocketException catch (e) {
      throw DedicatedServerModSyncException(
        'Mod sync port $port is unavailable: ${e.message}. '
        'Close the process using TCP/$port and start the server again.',
      );
    }

    _manifest = manifest;
    _server!.listen(
      (request) => unawaited(_handleRequest(request)),
      onError: (Object error, StackTrace stackTrace) {
        _logger.err('MOD_SYNC[server.socket.failed] $error\n$stackTrace');
      },
    );

    _logger
      ..info(
        'MOD_SYNC[server.start] port=$port files=${manifest.mods.length} '
        'manifestSha256=${manifest.sha256}',
      )
      ..info('Mod sync HTTP server listening on 0.0.0.0:$port');
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _manifest = null;
    if (server == null) {
      return;
    }

    await server.close(force: true);
    _logger.info('MOD_SYNC[server.stop]');
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final manifest = _manifest;
    if (manifest == null) {
      _notFound(request);
      return;
    }

    if (_activeRequests >= dedicatedModSyncMaxConcurrentRequests) {
      request.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..headers.set(HttpHeaders.retryAfterHeader, '2');
      await _safeWriteAndClose(request.response, 'Server is busy.');
      return;
    }

    _activeRequests++;
    try {
      if (request.method != 'GET' && request.method != 'HEAD') {
        request.response
          ..statusCode = HttpStatus.methodNotAllowed
          ..headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
        await _safeWriteAndClose(request.response, 'Method not allowed.');
        return;
      }

      final path = request.uri.path;
      if (path == '/room.json') {
        await _serveRoom(request, manifest);
        return;
      }
      if (path == '/manifest.json') {
        await _serveManifest(request, manifest);
        return;
      }

      final segments = request.uri.pathSegments;
      if (segments.length != 3 || segments.first != 'mods') {
        _notFound(request);
        return;
      }

      final index = int.tryParse(segments[1]);
      if (index == null || index < 0 || index >= manifest.mods.length) {
        _notFound(request);
        return;
      }

      final entry = manifest.mods[index];
      if (segments[2] != basename(entry.path)) {
        _notFound(request);
        return;
      }

      await _serveMod(request, entry);
    } on Object catch (e, s) {
      _logger.err('MOD_SYNC[server.request.failed] $e\n$s');
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await _safeWriteAndClose(request.response, 'Mod sync request failed.');
      } on Object {
        // The peer may have disconnected while downloading. There is no
        // response channel left to report the error on in that case.
      }
    } finally {
      _activeRequests--;
    }
  }

  // The public download tunnel also serves a live snapshot of the local room.
  Future<void> _serveRoom(
    HttpRequest request,
    DedicatedServerModSyncManifest manifest,
  ) async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    try {
      final random = Random.secure();
      final nonce = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      final receive = socket
          .where((event) => event == RawSocketEvent.read)
          .map((_) => socket.receive())
          .where(
            (d) => d != null && d.port == discoveryPort && d.address.isLoopback,
          )
          .first
          .timeout(const Duration(seconds: 2));
      socket.send(
        utf8.encode('KYBER_LAN_DISCOVERY_V1:$nonce'),
        InternetAddress.loopbackIPv4,
        discoveryPort,
      );
      final packet = await receive;
      final data =
          jsonDecode(utf8.decode(packet!.data)) as Map<String, dynamic>;
      if (data['protocol'] != 'kyber_lan_v1' ||
          data['probeNonce'] != nonce ||
          data['dedicated'] != true ||
          data['onlineMode'] != false ||
          data['modSync']?['manifestSha256'] != manifest.sha256) {
        throw const FormatException('Mismatched local room');
      }
      data.remove('creator');
      data.remove('address');
      data.remove('probeNonce');
      data['modSync'] = {'enabled': true, 'manifestSha256': manifest.sha256};
      final body = utf8.encode(jsonEncode(data));
      request.response
        ..headers.contentType = ContentType.json
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
        ..contentLength = body.length;
      if (request.method == 'GET') request.response.add(body);
      await request.response.close();
    } on Object {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await _safeWriteAndClose(request.response, 'Room unavailable');
    } finally {
      socket.close();
    }
  }

  Future<void> _serveManifest(
    HttpRequest request,
    DedicatedServerModSyncManifest manifest,
  ) async {
    final bytes = utf8.encode(jsonEncode(manifest.toJson()));
    request.response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.json
      ..headers.contentLength = bytes.length
      ..headers.add('Cache-Control', 'no-store');

    if (request.method != 'HEAD') {
      request.response.add(bytes);
    }
    await request.response.close();
  }

  Future<void> _serveMod(
    HttpRequest request,
    DedicatedServerModSyncEntry entry,
  ) async {
    final file = File(entry.path);
    if (!file.existsSync()) {
      _notFound(request);
      return;
    }
    final stat = file.statSync();
    if (stat.size != entry.fileSize || stat.modified != entry.sourceModified) {
      _logger.err(
        'MOD_SYNC[server.source_changed] path=${entry.path} '
        'expectedSize=${entry.fileSize} actualSize=${stat.size} '
        'expectedModified=${entry.sourceModified.toIso8601String()} '
        'actualModified=${stat.modified.toIso8601String()}',
      );
      request.response
        ..statusCode = HttpStatus.conflict
        ..headers.add('Cache-Control', 'no-store');
      await _safeWriteAndClose(
        request.response,
        'Published Mod changed after server startup. Restart the server.',
      );
      return;
    }

    final range = _parseRange(
      request.headers.value(HttpHeaders.rangeHeader),
      entry.fileSize,
    );
    if (range?.isInvalid ?? false) {
      request.response
        ..statusCode = HttpStatus.requestedRangeNotSatisfiable
        ..headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes */${entry.fileSize}',
        );
      await _safeWriteAndClose(request.response, 'Invalid byte range.');
      return;
    }

    final start = range?.start ?? 0;
    final end = range?.end ?? entry.fileSize - 1;
    final contentLength = end - start + 1;
    request.response
      ..statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent
      ..headers.contentType = ContentType.binary
      ..headers.contentLength = contentLength
      ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..headers.set(HttpHeaders.etagHeader, '"${entry.sha256}"')
      ..headers.add(
        'Content-Disposition',
        "attachment; filename*=UTF-8''${Uri.encodeComponent(basename(entry.path)).replaceAll("'", '%27').replaceAll('*', '%2A').replaceAll('(', '%28').replaceAll(')', '%29')}",
      )
      ..headers.add('X-Kyber-Mod-Sha256', entry.sha256);
    if (range != null) {
      request.response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${entry.fileSize}',
      );
    }

    if (request.method != 'HEAD') {
      await file.openRead(start, end + 1).pipe(request.response);
      return;
    }

    await request.response.close();
  }

  void _notFound(HttpRequest request) {
    request.response.statusCode = HttpStatus.notFound;
    unawaited(_safeWriteAndClose(request.response, 'Not found.'));
  }

  Future<void> _safeWriteAndClose(HttpResponse response, String body) async {
    try {
      response.write(body);
      await response.close();
    } on Object {
      try {
        await response.close();
      } on Object {
        // Ignore a second close failure after the peer disconnected.
      }
    }
  }
}

final class DedicatedServerModSyncManifest {
  const DedicatedServerModSyncManifest({
    required this.port,
    required this.mods,
    required this.sha256,
  });

  static Future<DedicatedServerModSyncManifest> build({
    required List<FrostyMod> gameplayMods,
    required int port,
  }) async {
    final entries = <DedicatedServerModSyncEntry>[];
    final rootKeys = <String>{};
    var totalFileSize = 0;
    for (final rootMod in gameplayMods) {
      final rootKey =
          '${rootMod.details.name.trim().toLowerCase()}\u0000'
          '${rootMod.details.version.trim().toLowerCase()}';
      if (!rootKeys.add(rootKey)) {
        throw DedicatedServerModSyncException(
          'Selected gameplay Mods contain a duplicate identity: '
          '${rootMod.details.name} ${rootMod.details.version}.',
        );
      }
      final rootFile = File(rootMod.filename);
      if (!rootFile.existsSync()) {
        throw DedicatedServerModSyncException(
          'Selected Mod is missing and cannot be published: '
          '${rootFile.path}',
        );
      }

      final sourcePaths = <String>[
        rootFile.path,
        if (rootMod.isCollection) ...ModHelper.getCollectionMods(rootMod),
      ];
      final seen = <String>{};
      final preparedFiles = <_PreparedModSyncFile>[];
      for (var fileIndex = 0; fileIndex < sourcePaths.length; fileIndex++) {
        final sourcePath = normalize(sourcePaths[fileIndex]);
        final key = posix
            .normalize(sourcePath.replaceAll(r'\', '/'))
            .toLowerCase();
        if (!seen.add(key)) {
          throw DedicatedServerModSyncException(
            'Collection ${rootFile.path} declares a duplicate dependency: '
            '$sourcePath',
          );
        }

        if (fileIndex > 0 &&
            extension(sourcePath).toLowerCase() == '.fbcollection') {
          throw const DedicatedServerModSyncException(
            'Nested Frosty collections are not supported. Expand the inner '
            'collection into direct .fbmod dependencies before hosting.',
          );
        }

        final file = File(sourcePath);
        if (!file.existsSync()) {
          throw DedicatedServerModSyncException(
            'Selected collection references a missing Mod file: $sourcePath',
          );
        }
        final stat = file.statSync();
        final fileSize = stat.size;
        if (fileSize <= 0) {
          throw DedicatedServerModSyncException(
            'Selected Mod file is empty and cannot be published: $sourcePath',
          );
        }
        totalFileSize += fileSize;
        if (totalFileSize > dedicatedModSyncMaxTotalFileSize) {
          throw const DedicatedServerModSyncException(
            'Selected Mods exceed the 256 GiB publication limit.',
          );
        }
        if (entries.length + preparedFiles.length >= dedicatedModSyncMaxFiles) {
          throw const DedicatedServerModSyncException(
            'Selected Mods exceed the $dedicatedModSyncMaxFiles file limit.',
          );
        }

        final relativeWithinGroup = fileIndex == 0
            ? basename(sourcePath)
            : _collectionRelativePath(rootFile.path, sourcePath);
        final digest = await _sha256(file);
        preparedFiles.add(
          _PreparedModSyncFile(
            path: file.path,
            relativeWithinGroup: relativeWithinGroup.replaceAll(r'\', '/'),
            fileRole: fileIndex == 0 ? 'root' : 'dependency',
            fileSize: fileSize,
            sha256: digest,
            sourceModified: stat.modified,
          ),
        );
      }

      final groupDigest = _groupDigest(rootMod, preparedFiles);
      final installNamespace = 'mod-${groupDigest.substring(0, 32)}';
      for (final prepared in preparedFiles) {
        entries.add(
          DedicatedServerModSyncEntry(
            id: entries.length,
            rootName: rootMod.details.name,
            rootVersion: rootMod.details.version,
            fileRole: prepared.fileRole,
            path: prepared.path,
            relativePath: posix.join(
              '.kyber_server_mods',
              installNamespace,
              prepared.relativeWithinGroup,
            ),
            fileSize: prepared.fileSize,
            sha256: prepared.sha256,
            sourceModified: prepared.sourceModified,
          ),
        );
      }
    }

    final json = {
      'schema': 'kyber_mod_sync_v2',
      'mods': entries.map((entry) => entry.toJson()).toList(),
    };

    return DedicatedServerModSyncManifest(
      port: port,
      mods: entries,
      sha256: crypto.sha256.convert(utf8.encode(jsonEncode(json))).toString(),
    );
  }

  final int port;
  final List<DedicatedServerModSyncEntry> mods;
  final String sha256;

  Map<String, Object?> toJson() {
    return {
      'schema': 'kyber_mod_sync_v2',
      'mods': mods.map((entry) => entry.toJson()).toList(),
    };
  }

  static String _collectionRelativePath(String rootPath, String childPath) {
    final relativePath = normalize(
      relative(childPath, from: dirname(rootPath)),
    );
    if (isAbsolute(relativePath) ||
        relativePath == '..' ||
        relativePath.startsWith('..$separator')) {
      throw DedicatedServerModSyncException(
        'Collection dependency must stay inside the collection directory: '
        '$childPath',
      );
    }
    return relativePath;
  }

  static Future<String> _sha256(File file) async {
    final sink = AccumulatorSink<crypto.Digest>();
    final input = crypto.sha256.startChunkedConversion(sink);
    await for (final chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return sink.events.single.toString();
  }

  static String _groupDigest(
    FrostyMod rootMod,
    List<_PreparedModSyncFile> files,
  ) {
    final canonicalGroup = {
      'rootName': rootMod.details.name.trim().toLowerCase(),
      'rootVersion': rootMod.details.version.trim().toLowerCase(),
      'files': [
        for (final file in files)
          {
            'fileRole': file.fileRole,
            'relativePath': file.relativeWithinGroup.toLowerCase(),
            'fileSize': file.fileSize,
            'sha256': file.sha256,
          },
      ],
    };
    return crypto.sha256
        .convert(utf8.encode(jsonEncode(canonicalGroup)))
        .toString();
  }
}

final class _PreparedModSyncFile {
  const _PreparedModSyncFile({
    required this.path,
    required this.relativeWithinGroup,
    required this.fileRole,
    required this.fileSize,
    required this.sha256,
    required this.sourceModified,
  });

  final String path;
  final String relativeWithinGroup;
  final String fileRole;
  final int fileSize;
  final String sha256;
  final DateTime sourceModified;
}

final class DedicatedServerModSyncEntry {
  const DedicatedServerModSyncEntry({
    required this.id,
    required this.rootName,
    required this.rootVersion,
    required this.fileRole,
    required this.path,
    required this.relativePath,
    required this.fileSize,
    required this.sha256,
    required this.sourceModified,
  });

  final int id;
  final String rootName;
  final String rootVersion;
  final String fileRole;
  final String path;
  final String relativePath;
  final int fileSize;
  final String sha256;
  final DateTime sourceModified;

  Map<String, Object?> toJson() {
    return {
      'id': id,
      'rootName': rootName,
      'rootVersion': rootVersion,
      'fileRole': fileRole,
      'fileName': basename(path),
      'relativePath': relativePath,
      'fileSize': fileSize,
      'sha256': sha256,
      'serverHostedPath': '/mods/$id/${Uri.encodeComponent(basename(path))}',
    };
  }
}

final class _ByteRange {
  const _ByteRange(this.start, this.end);

  static const invalid = _ByteRange(-1, -1);

  final int start;
  final int end;

  bool get isInvalid => start < 0 || end < 0;
}

_ByteRange? _parseRange(String? header, int fileSize) {
  if (header == null || header.isEmpty) {
    return null;
  }
  if (fileSize <= 0 || !header.startsWith('bytes=')) {
    return _ByteRange.invalid;
  }

  final spec = header.substring('bytes='.length).trim();
  if (spec.isEmpty || spec.contains(',')) {
    return _ByteRange.invalid;
  }

  final separatorIndex = spec.indexOf('-');
  if (separatorIndex < 0) {
    return _ByteRange.invalid;
  }

  final startText = spec.substring(0, separatorIndex).trim();
  final endText = spec.substring(separatorIndex + 1).trim();
  if (startText.isEmpty) {
    final suffixLength = int.tryParse(endText);
    if (suffixLength == null || suffixLength <= 0) {
      return _ByteRange.invalid;
    }
    final start = suffixLength >= fileSize ? 0 : fileSize - suffixLength;
    return _ByteRange(start, fileSize - 1);
  }

  final start = int.tryParse(startText);
  final requestedEnd = endText.isEmpty ? fileSize - 1 : int.tryParse(endText);
  if (start == null ||
      requestedEnd == null ||
      start < 0 ||
      start >= fileSize ||
      requestedEnd < start) {
    return _ByteRange.invalid;
  }

  final end = requestedEnd >= fileSize ? fileSize - 1 : requestedEnd;
  return _ByteRange(start, end);
}
