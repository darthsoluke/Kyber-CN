import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:kyber/kyber.dart';
import 'package:path/path.dart' as p;

class DirectModSyncManifest {
  DirectModSyncManifest._({required this.entries});

  factory DirectModSyncManifest.fromJson(
    Map<String, dynamic> json, {
    required Uri? manifestUri,
  }) {
    if (json['schema'] != 'kyber_mod_sync_v2') {
      throw FormatException(
        'Unsupported Mod sync manifest schema: ${json['schema']}',
      );
    }

    final rawEntries = json['mods'];
    if (rawEntries is! List || rawEntries.isEmpty) {
      throw const FormatException('Mod sync manifest has no files.');
    }
    if (rawEntries.length > maxEntries) {
      throw FormatException(
        'Mod sync manifest exceeds the $maxEntries file limit.',
      );
    }

    final entries = rawEntries.indexed
        .map((indexed) {
          final (index, value) = indexed;
          if (value is! Map) {
            throw FormatException('Mod sync entry $index is not an object.');
          }
          final entry = DirectModSyncEntry.fromJson(
            value.cast<String, dynamic>(),
            manifestUri: manifestUri,
          );
          if (entry.id != index) {
            throw FormatException(
              'Mod sync entry ids must be contiguous and ordered. '
              'Expected $index, received ${entry.id}.',
            );
          }
          return entry;
        })
        .toList(growable: false);

    final ids = <int>{};
    final relativePaths = <String>{};
    final rootCounts = <String, int>{};
    final groupNamespaces = <String, String>{};
    final namespaceGroups = <String, String>{};
    final groups = <String, List<DirectModSyncEntry>>{};
    var totalFileSize = 0;
    for (final entry in entries) {
      if (!ids.add(entry.id)) {
        throw FormatException('Duplicate Mod sync entry id: ${entry.id}.');
      }
      if (!relativePaths.add(entry.relativePath.toLowerCase())) {
        throw FormatException(
          'Duplicate Mod sync install path: ${entry.relativePath}.',
        );
      }
      totalFileSize += entry.fileSize;
      if (totalFileSize > maxTotalFileSize) {
        throw const FormatException(
          'Mod sync manifest exceeds the total file size limit.',
        );
      }

      final existingNamespace = groupNamespaces.putIfAbsent(
        entry.groupKey,
        () => entry.installNamespace,
      );
      if (existingNamespace != entry.installNamespace) {
        throw FormatException(
          'Mod sync group ${entry.groupKey} spans multiple install roots.',
        );
      }
      final existingGroup = namespaceGroups.putIfAbsent(
        entry.installNamespace,
        () => entry.groupKey,
      );
      if (existingGroup != entry.groupKey) {
        throw FormatException(
          'Mod sync install root ${entry.installNamespace} is reused.',
        );
      }
      if (entry.fileRole == DirectModSyncFileRole.root) {
        rootCounts.update(
          entry.groupKey,
          (count) => count + 1,
          ifAbsent: () => 1,
        );
      } else {
        rootCounts.putIfAbsent(entry.groupKey, () => 0);
      }
      groups.putIfAbsent(entry.groupKey, () => []).add(entry);
    }

    for (final group in rootCounts.entries) {
      if (group.value != 1) {
        throw FormatException(
          'Mod sync group ${group.key} must contain exactly one root file.',
        );
      }
    }

    for (final group in groups.entries) {
      final groupEntries = [...group.value]
        ..sort((left, right) => left.id.compareTo(right.id));
      if (groupEntries.first.fileRole != DirectModSyncFileRole.root) {
        throw FormatException(
          'Mod sync group ${group.key} must start with its root file.',
        );
      }
      if (groupEntries
          .skip(1)
          .any(
            (entry) =>
                p.posix.extension(entry.fileName).toLowerCase() ==
                '.fbcollection',
          )) {
        throw FormatException(
          'Mod sync group ${group.key} contains a nested Frosty collection.',
        );
      }

      final namespace = p.posix.basename(groupEntries.first.installNamespace);
      final expectedNamespace = _contentAddressedNamespace(groupEntries);
      if (namespace != expectedNamespace) {
        throw FormatException(
          'Mod sync group ${group.key} has an invalid content namespace.',
        );
      }
    }

    return DirectModSyncManifest._(entries: entries);
  }

  static const int maxEntries = 4096;
  static const int maxTotalFileSize = 256 * 1024 * 1024 * 1024;

  final List<DirectModSyncEntry> entries;

  List<DirectModSyncEntry> entriesFor(ServerMod mod) {
    final key = DirectModSyncEntry.groupKeyFor(mod.name, mod.version);
    return entries
        .where((entry) => entry.groupKey == key)
        .toList(growable: false);
  }

  DirectModSyncEntry rootEntryFor(ServerMod mod) {
    return entriesFor(mod).singleWhere(
      (entry) => entry.fileRole == DirectModSyncFileRole.root,
    );
  }

  static String _contentAddressedNamespace(
    List<DirectModSyncEntry> entries,
  ) {
    final root = entries.first;
    final canonicalGroup = {
      'rootName': root.rootName.trim().toLowerCase(),
      'rootVersion': root.rootVersion.trim().toLowerCase(),
      'files': [
        for (final entry in entries)
          {
            'fileRole': entry.fileRole.name,
            'relativePath': p.posix
                .joinAll(p.posix.split(entry.relativePath).skip(2))
                .toLowerCase(),
            'fileSize': entry.fileSize,
            'sha256': entry.sha256,
          },
      ],
    };
    final digest = crypto.sha256
        .convert(utf8.encode(jsonEncode(canonicalGroup)))
        .toString();
    return 'mod-${digest.substring(0, 32)}';
  }
}

enum DirectModSyncFileRole { root, dependency }

class DirectModSyncEntry {
  DirectModSyncEntry({
    required this.id,
    required this.rootName,
    required this.rootVersion,
    required this.fileRole,
    required this.fileName,
    required this.relativePath,
    required this.fileSize,
    required this.sha256,
    required this.downloadUrl,
    required this.publicLink,
  });

  factory DirectModSyncEntry.fromJson(
    Map<String, dynamic> json, {
    required Uri? manifestUri,
  }) {
    final id = json['id'];
    final rootName = _requiredString(json, 'rootName');
    final rootVersion = _requiredString(json, 'rootVersion');
    final roleValue = _requiredString(json, 'fileRole');
    final fileName = _requiredString(json, 'fileName');
    final relativePath = _requiredString(
      json,
      'relativePath',
    ).replaceAll(r'\', '/');
    final fileSize = json['fileSize'];
    final sha256 = _requiredString(json, 'sha256').toLowerCase();
    final hostedPath = _requiredString(json, 'serverHostedPath');

    if (id is! int || id < 0) {
      throw const FormatException('Mod sync entry has an invalid id.');
    }
    final fileRole = switch (roleValue) {
      'root' => DirectModSyncFileRole.root,
      'dependency' => DirectModSyncFileRole.dependency,
      _ => throw FormatException('Invalid Mod sync file role: $roleValue.'),
    };
    if (fileSize is! int || fileSize <= 0) {
      throw FormatException('Invalid file size for $fileName.');
    }
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256)) {
      throw FormatException('Invalid SHA-256 for $fileName.');
    }
    _validateInstallPath(relativePath, fileName);

    final path = 'mods/$id/${Uri.encodeComponent(fileName)}';
    if (hostedPath != '/$path' ||
        (manifestUri != null && !_isHttpUri(manifestUri))) {
      throw FormatException(
        'Mod sync download must use its canonical manifest endpoint: '
        '$hostedPath.',
      );
    }

    return DirectModSyncEntry(
      id: id,
      rootName: rootName,
      rootVersion: rootVersion,
      fileRole: fileRole,
      fileName: fileName,
      relativePath: relativePath,
      fileSize: fileSize,
      sha256: sha256,
      downloadUrl: manifestUri?.resolve(path).toString() ?? '',
      publicLink: (json['publicLink'] as String? ?? '').trim(),
    );
  }

  final int id;
  final String rootName;
  final String rootVersion;
  final DirectModSyncFileRole fileRole;
  final String fileName;
  final String relativePath;

  // A verified local file can supply the bytes without altering the wire manifest.
  String? _localPath;
  String get loadPath => _localPath ?? relativePath;

  void useLocalFile(String path) {
    if (p.posix.isAbsolute(path) ||
        p.windows.isAbsolute(path) ||
        path
            .split('/')
            .any(
              (s) => s.isEmpty || s == '..' || s == '.' || s.contains(r'\'),
            ) ||
        p.posix.extension(path).toLowerCase() !=
            p.posix.extension(fileName).toLowerCase()) {
      throw const FormatException('Invalid local Mod path');
    }
    _localPath = path;
  }

  final int fileSize;
  final String sha256;
  final String downloadUrl;
  final String publicLink;

  String get groupKey => groupKeyFor(rootName, rootVersion);

  String get installNamespace => p.posix.joinAll(
    p.posix.split(relativePath).take(2),
  );

  static String groupKeyFor(String name, String version) {
    return '${name.trim().toLowerCase()}\u0000${version.trim().toLowerCase()}';
  }

  static String _requiredString(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is! String || value.trim().isEmpty) {
      throw FormatException('Mod sync entry is missing $key.');
    }
    return value.trim();
  }

  static void _validateInstallPath(String relativePath, String fileName) {
    if (p.posix.isAbsolute(relativePath) ||
        p.windows.isAbsolute(relativePath) ||
        relativePath.contains('\u0000')) {
      throw FormatException('Invalid Mod sync install path: $relativePath.');
    }

    final normalized = p.posix.normalize(relativePath);
    if (normalized == '.' ||
        normalized == '..' ||
        normalized.startsWith('../') ||
        normalized != relativePath ||
        p.posix.basename(normalized) != fileName) {
      throw FormatException('Unsafe Mod sync install path: $relativePath.');
    }

    final segments = p.posix.split(normalized);
    if (segments.length < 3 ||
        segments.any(
          (segment) =>
              segment.contains(RegExp(r'[<>:"|?*\x00-\x1f]')) ||
              segment.endsWith('.') ||
              segment.endsWith(' ') ||
              RegExp(
                r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
                caseSensitive: false,
              ).hasMatch(segment),
        ) ||
        segments.first != '.kyber_server_mods' ||
        !RegExp(r'^mod-[0-9a-f]{32}$').hasMatch(segments[1])) {
      throw FormatException(
        'Mod sync files must use a dedicated install namespace: '
        '$relativePath.',
      );
    }

    final extension = p.posix.extension(fileName).toLowerCase();
    if (extension != '.fbmod' && extension != '.fbcollection') {
      throw FormatException('Unsupported server-hosted Mod file: $fileName.');
    }
  }

  static bool _isHttpUri(Uri uri) {
    return (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty;
  }
}
