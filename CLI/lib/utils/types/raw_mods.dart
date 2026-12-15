import 'package:freezed_annotation/freezed_annotation.dart';

part 'raw_mods.freezed.dart';

part 'raw_mods.g.dart';

@freezed
abstract class RawMods with _$RawMods {
  const factory RawMods({
    required String basePath,
    required List<String> rootPaths,
    required List<String> loadPaths,
  }) = _RawMods;

  factory RawMods.fromJson(Map<String, Object?> json) =>
      _$RawModsFromJson(_normalizeRawModsJson(json));
}

Map<String, Object?> _normalizeRawModsJson(Map<String, Object?> json) {
  final normalizedJson = Map<String, Object?>.of(json);
  if (!json.containsKey('rootPaths') &&
      !json.containsKey('loadPaths') &&
      json.containsKey('modPaths')) {
    normalizedJson
      ..['rootPaths'] = json['modPaths']
      ..['loadPaths'] = json['modPaths'];
  }

  return normalizedJson;
}
