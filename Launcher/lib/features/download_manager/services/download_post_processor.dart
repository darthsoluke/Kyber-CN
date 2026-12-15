import 'dart:isolate';

import 'package:background_downloader/background_downloader.dart';
import 'package:kyber_launcher/features/download_manager/services/archive_extractor.dart';
import 'package:kyber_launcher/features/download_manager/services/platform/download_platform_integration.dart';

class DownloadPostProcessor {
  DownloadPostProcessor({
    DownloadPlatformIntegration? platformIntegration,
  }) : _platformIntegration = platformIntegration;

  final DownloadPlatformIntegration? _platformIntegration;

  Future<void> processCompletedDownload(
    TaskStatusUpdate update, {
    ProgressCallback? onProgress,
  }) async {
    if (update.status != TaskStatus.complete) {
      return;
    }

    final extractor = ArchiveExtractor(basePath: update.task.directory);
    final filename = update.task.filename;
    final progress = ReceivePort();
    final port = progress.sendPort;
    progress.listen((message) {
      final (count, total) = message as (int, int);
      onProgress?.call(count, total);
    });
    try {
      await _platformIntegration?.setIndeterminate();
      final result = await Isolate.run(
        () => extractor.extract(
          filename,
          onProgress: (count, total) => port.send((count, total)),
        ),
      );
      if (!result.success)
        throw StateError(result.error ?? 'Extraction failed');
    } finally {
      progress.close();
      await _platformIntegration?.clear();
    }
  }
}
