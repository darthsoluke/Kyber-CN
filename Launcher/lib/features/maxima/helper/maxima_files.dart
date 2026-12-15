import 'dart:io';

import 'package:path/path.dart' as p;

class MaximaFiles {
  MaximaFiles(this.root);

  factory MaximaFiles.current() =>
      MaximaFiles(p.dirname(Platform.resolvedExecutable));

  final String root;

  // Match bootstrap_path in Maxima's Windows registry.rs.
  late final runtime = Directory(p.join(root, 'dedicated_runtime'));
  late final bundled = runtime.existsSync();
  late final directory = bundled
      ? p.join(runtime.path, 'cli_bundle', 'bundle', 'bin')
      : root;

  bool get available =>
      File(p.join(directory, 'maxima-bootstrap.exe')).existsSync() &&
      File(p.join(directory, 'maxima-service.exe')).existsSync();
}
