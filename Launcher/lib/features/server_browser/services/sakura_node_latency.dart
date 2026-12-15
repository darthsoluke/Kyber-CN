import 'dart:async';
import 'dart:io';

import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';

class SakuraNodeLatency {
  // Sakura's diagnostic listener deliberately returns HTTP 503 on healthy nodes.
  static Future<int?> measure(String host) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final uri = Uri(scheme: 'http', host: host, port: 8880, path: '/');
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      final watch = Stopwatch()..start();
      final response = await request.close().timeout(
        const Duration(seconds: 4),
      );
      watch.stop();
      if (response.statusCode != HttpStatus.serviceUnavailable) return null;
      return watch.elapsedMilliseconds;
    } on Object {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> scan(
    List<SakuraFrpNode> nodes, {
    required bool Function() cancelled,
    required void Function(int, int?) report,
    Future<int?> Function(String) probe = measure,
  }) async {
    var cursor = 0;
    Future<void> worker() async {
      while (!cancelled() && cursor < nodes.length) {
        final node = nodes[cursor++];
        final ms = await probe(node.host);
        if (!cancelled()) report(node.id, ms);
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
  }
}
