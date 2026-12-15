import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

const _frostyModMagic = (0x01005954 << 32) | 0x534F5246;
const _frostyCollectionMagic = 0x46434F4C;

File writeTestFrostyMod(
  Directory directory,
  String relativePath, {
  required String name,
  String category = 'Gameplay',
}) {
  final writer = _BinaryWriter()
    ..uint64(_frostyModMagic)
    ..uint32(1)
    ..uint64(0)
    ..uint32(0)
    ..sizedString('starwarsbattlefrontii')
    ..uint32(0)
    ..terminatedString(name)
    ..terminatedString('Kyber')
    ..terminatedString(category)
    ..terminatedString('1.0')
    ..terminatedString('Test Frosty Mod')
    ..uint32(0);

  final file = File(p.join(directory.path, relativePath));
  file.parent.createSync(recursive: true);
  return file..writeAsBytesSync(writer.takeBytes());
}

File writeTestFrostyCollection(
  Directory directory,
  String relativePath, {
  required String name,
  required List<String> mods,
  String category = 'Gameplay',
}) {
  final manifest = utf8.encode(
    jsonEncode({
      'link': '',
      'title': name,
      'author': 'Kyber',
      'version': '1.0',
      'description': 'Test Frosty Collection',
      'category': category,
      'mods': mods,
      'modVersions': List<String>.filled(mods.length, '1.0'),
    }),
  );
  const headerSize = 7 * 4;
  final writer = _BinaryWriter()
    ..uint32(_frostyCollectionMagic)
    ..uint32(1)
    ..uint32(headerSize)
    ..uint32(manifest.length)
    ..uint32(headerSize + manifest.length)
    ..uint32(0)
    ..uint32(headerSize + manifest.length)
    ..bytes(manifest);

  final file = File(p.join(directory.path, relativePath));
  file.parent.createSync(recursive: true);
  return file..writeAsBytesSync(writer.takeBytes());
}

final class _BinaryWriter {
  final BytesBuilder _bytes = BytesBuilder(copy: false);

  void byte(int value) => _bytes.add([value]);

  void bytes(List<int> values) => _bytes.add(values);

  void uint32(int value) {
    final data = ByteData(4)..setUint32(0, value, Endian.little);
    _bytes.add(data.buffer.asUint8List());
  }

  void uint64(int value) {
    final data = ByteData(8)..setUint64(0, value, Endian.little);
    _bytes.add(data.buffer.asUint8List());
  }

  void sizedString(String value) {
    final encoded = utf8.encode(value);
    if (encoded.length > 255) {
      throw ArgumentError.value(value, 'value', 'String is too long');
    }

    byte(encoded.length);
    bytes(encoded);
  }

  void terminatedString(String value) {
    bytes(utf8.encode(value));
    byte(0);
  }

  Uint8List takeBytes() => _bytes.takeBytes();
}
