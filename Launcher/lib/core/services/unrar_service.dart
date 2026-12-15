import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:kyber_launcher/gen/generated_bindings.dart';
import 'package:path/path.dart';

void extractRar(
  String rarFilePath,
  String outputDirectory, {
  SendPort? sendPort,
}) {
  const dllPath = 'UnRAR.dll';
  final unrar = NativeLibrary(DynamicLibrary.open(dllPath));

  final totalFiles = _getTotalFiles(unrar, rarFilePath);
  final canonicalOutputDirectory = canonicalize(outputDirectory);

  final rarArchiveData = calloc<RAROpenArchiveData>();
  final nativeRarFilePath = rarFilePath.toNativeUtf8();
  Pointer<Void> rarHandle = nullptr;
  Pointer<RARHeaderData>? rarHeader;

  try {
    rarArchiveData.ref
      ..ArcName = nativeRarFilePath.cast<Char>()
      ..OpenMode = RAR_OM_EXTRACT;

    rarHandle = unrar.RAROpenArchive(rarArchiveData);
    if (rarHandle == nullptr || rarArchiveData.ref.OpenResult != 0) {
      throw Exception('Failed to open archive');
    }

    rarHeader = calloc<RARHeaderData>();

    var currentFileIndex = 0;
    while (unrar.RARReadHeader(rarHandle, rarHeader) == 0) {
      currentFileIndex++;

      sendPort?.send({
        'extracted': currentFileIndex,
        'total': totalFiles,
      });

      final fileName = _convertToString(rarHeader.ref.FileName);
      final outputPath = _validatedOutputPath(
        canonicalOutputDirectory,
        fileName,
      );
      final nativeOutputPath = outputPath.toNativeUtf8();

      try {
        final result = unrar.RARProcessFile(
          rarHandle,
          RAR_EXTRACT,
          nullptr,
          nativeOutputPath.cast<Char>(),
        );

        if (result != 0) {
          break;
        }
      } finally {
        malloc.free(nativeOutputPath);
      }
    }
  } finally {
    if (rarHandle != nullptr) {
      unrar.RARCloseArchive(rarHandle);
    }
    if (rarHeader != null) {
      calloc.free(rarHeader);
    }
    malloc.free(nativeRarFilePath);
    calloc.free(rarArchiveData);
  }
}

String _validatedOutputPath(String canonicalOutputDirectory, String fileName) {
  if (fileName.isEmpty || rootPrefix(fileName).isNotEmpty) {
    throw FormatException('Invalid archive entry path: "$fileName"');
  }

  final outputPath = canonicalize(join(canonicalOutputDirectory, fileName));
  if (!isWithin(canonicalOutputDirectory, outputPath)) {
    throw FormatException(
      'Archive entry escapes output directory: "$fileName"',
    );
  }

  return outputPath;
}

int _getTotalFiles(NativeLibrary unrar, String filePath) {
  final archiveData = calloc<RAROpenArchiveDataEx>();
  final nativeFilePath = filePath.toNativeUtf8();
  Pointer<Void> handle = nullptr;
  Pointer<RARHeaderData>? header;

  try {
    archiveData.ref.ArcName = nativeFilePath.cast<Char>();
    archiveData.ref.OpenMode = RAR_OM_EXTRACT;

    handle = unrar.RAROpenArchiveEx(archiveData);
    if (handle == nullptr || archiveData.ref.OpenResult != 0) {
      return 0;
    }

    var fileCount = 0;
    header = calloc<RARHeaderData>();

    while (unrar.RARReadHeader(handle, header) == 0) {
      fileCount++;
      unrar.RARProcessFile(handle, RAR_SKIP, nullptr, nullptr);
    }

    return fileCount;
  } finally {
    if (handle != nullptr) {
      unrar.RARCloseArchive(handle);
    }
    if (header != null) {
      calloc.free(header);
    }
    malloc.free(nativeFilePath);
    calloc.free(archiveData);
  }
}

String _convertToString(Array<Char> array) {
  final sb = StringBuffer();
  for (var i = 0; i < 260; i++) {
    final char = array[i];

    if (char == 0) break;

    sb.writeCharCode(char);
  }

  return sb.toString();
}
