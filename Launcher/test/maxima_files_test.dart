import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/maxima/helper/maxima_files.dart';
import 'package:path/path.dart' as p;

void main() {
  test('packaged Maxima requires both binaries in the native service directory', () {
    final root = Directory.systemTemp.createTempSync('maxima_files_');
    addTearDown(() => root.deleteSync(recursive: true));
    File(p.join(root.path, 'maxima-bootstrap.exe')).createSync();
    File(p.join(root.path, 'maxima-service.exe')).createSync();
    expect(MaximaFiles(root.path).available, isTrue);

    final bin = p.join(root.path, 'dedicated_runtime', 'cli_bundle', 'bundle', 'bin');
    Directory(bin).createSync(recursive: true);
    final packaged = MaximaFiles(root.path);
    expect(packaged.directory, bin);
    expect(packaged.available, isFalse);
    File(p.join(bin, 'maxima-bootstrap.exe')).createSync();
    expect(packaged.available, isFalse);
    File(p.join(bin, 'maxima-service.exe')).createSync();
    expect(packaged.available, isTrue);
  });
}
