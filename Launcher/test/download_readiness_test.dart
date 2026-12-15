import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/download_manager/services/download_orchestrator.dart';
import 'package:kyber_launcher/features/kyber/services/server_join_dispatch_service.dart';

void main() {
  test(
    'a completed transfer stays active until verification and promotion finish',
    () {
      final task = DownloadTask(url: 'https://example.invalid/mod.fbmod');
      final pending = PendingDownloads()..track(task);
      final stored = TaskRecord(task, TaskStatus.complete, 1, 32);
      expect(pending.merge([]).single.taskId, task.taskId);
      expect(
        pending
            .merge([TaskRecord(task, TaskStatus.paused, 0.8, 32)])
            .single
            .status,
        TaskStatus.paused,
      );
      expect(pending.merge([stored]).single.status, TaskStatus.running);
      pending.finish(task);
      expect(pending.merge([stored]), isEmpty);
    },
  );

  test('live joins require the exact same mod files and order', () {
    FrostyMod mod(String path) => FrostyMod(
      version: 1,
      gameVersion: 0,
      filename: path,
      details: FrostyModDetails('A', 'Test', 'Gameplay', '1.0', 'test'),
    );
    final a = mod('a.fbmod');
    final b = mod('b.fbmod');
    const compare = ServerJoinDispatchService.sameLoadOrder;
    expect(compare([], [a]), isFalse);
    expect(compare([a], [b]), isFalse);
    expect(compare([a, b], [b, a]), isFalse);
    expect(compare([a, b], [mod('A.fbmod'), b]), isTrue);
  });
}
