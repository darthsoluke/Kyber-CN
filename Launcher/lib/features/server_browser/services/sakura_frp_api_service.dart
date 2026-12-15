import 'package:dio/dio.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';

class SakuraAccount {
  const SakuraAccount(this.name, this.limit, this.level);
  final String name;
  final int limit;
  final int level;
}

class SakuraFrpApiService {
  SakuraFrpApiService({Dio? dio, String? token}) : _dio = dio, _token = token;
  final String? _token;

  final Dio? _dio;

  static bool sessionExpired(Object error) =>
      error is DioException &&
      (error.response?.statusCode == 401 ||
          (error.response?.statusCode == 403 &&
              error.requestOptions.path == '/user/info'));

  static Duration? retryAfter(Object error) {
    if (error is! DioException || error.response?.statusCode != 429) {
      return null;
    }
    final value = error.response!.headers.value('retry-after');
    final seconds = int.tryParse(value ?? '');
    return Duration(seconds: seconds == null || seconds < 1 ? 30 : seconds);
  }

  Future<SakuraAccount> account() async {
    final result = await (await _client()).get<Map<String, dynamic>>(
      '/user/info',
    );
    final user = result.data;
    if (user == null || user['id'] == null) {
      throw const SakuraFrpApiException('Invalid SakuraFRP account');
    }
    final limit = int.tryParse('${user['tunnels']}');
    final group = user['group'];
    final level = group is Map ? int.tryParse('${group['level']}') : null;
    if (limit == null || level == null || limit < 0) {
      throw const SakuraFrpApiException('Invalid SakuraFRP account quota');
    }
    return SakuraAccount(user['name'].toString(), limit, level);
  }

  Future<Map<int, SakuraFrpNode>> listNodes() async {
    final response = await (await _client()).get<Object?>('/nodes');
    final entries = _unwrapMap(response.data);
    final nodes = <int, SakuraFrpNode>{};

    for (final entry in entries.entries) {
      final id = int.tryParse(entry.key);
      final value = entry.value;
      if (id == null || value is! Map) {
        continue;
      }

      final node = SakuraFrpNode.fromJson(id, value.cast<String, dynamic>());
      if (node.host.isNotEmpty) {
        nodes[id] = node;
      }
    }

    return nodes;
  }

  Future<List<SakuraFrpTunnel>> listTunnels() async {
    final response = await (await _client()).get<Object?>('/tunnels');
    final rawTunnels = _unwrapTunnelList(response.data);

    return rawTunnels
        .whereType<Map<dynamic, dynamic>>()
        .map((item) => SakuraFrpTunnel.fromJson(item.cast<String, dynamic>()))
        .toList();
  }

  Future<int> createTunnel({
    required String name,
    required int node,
    required String type,
    required int port,
  }) async {
    final response = await (await _client()).post<Object?>(
      '/tunnels',
      data: {
        'name': name,
        'node': node,
        'type': type,
        'local_ip': '127.0.0.1',
        'local_port': port,
      },
    );
    final data = response.data;
    if (response.statusCode != 201 || data is! Map || data['id'] is! int) {
      throw const SakuraFrpApiException('Invalid SakuraFRP creation response.');
    }
    return data['id'] as int;
  }

  Future<Dio> _client() async {
    final configured = _dio;
    if (configured != null) {
      return configured;
    }

    final token = _token ?? (await Preferences.sakuraFrp.readToken()).trim();
    if (token.isEmpty) {
      throw const SakuraFrpApiException(
        'SakuraFRP API token is not configured.',
      );
    }

    return Dio(
      BaseOptions(
        baseUrl: 'https://api.natfrp.com/v4',
        followRedirects: false,
        headers: {'Authorization': 'Bearer $token'},
        connectTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 8),
        validateStatus: (status) =>
            status != null && status >= 200 && status < 300,
      ),
    );
  }

  static Map<String, Object?> _unwrapMap(Object? data) {
    if (data is Map) {
      final map = data.cast<String, Object?>();
      final nested = map['nodes'];
      if (nested is Map) {
        return nested.cast<String, Object?>();
      }
      final dataNested = map['data'];
      if (dataNested is Map) {
        return dataNested.cast<String, Object?>();
      }
      return map;
    }

    throw const SakuraFrpApiException(
      'SakuraFRP API returned an unexpected payload.',
    );
  }

  static Iterable<Object?> _unwrapTunnelList(Object? data) {
    if (data is List) {
      return data;
    }

    if (data is Map) {
      final map = data.cast<String, Object?>();
      final tunnels = map['tunnels'];
      if (tunnels is List) {
        return tunnels;
      }

      final nested = map['data'];
      if (nested is List) {
        return nested;
      }
      if (nested is Map) {
        return nested.values;
      }

      return map.values;
    }

    return const <Object?>[];
  }
}

class SakuraFrpNode {
  const SakuraFrpNode({
    required this.id,
    required this.name,
    required this.host,
    this.flags = 0,
    this.vip = 0,
  });

  factory SakuraFrpNode.fromJson(int id, Map<String, dynamic> json) {
    return SakuraFrpNode(
      id: id,
      name: json['name'] as String? ?? '',
      host: json['host'] as String? ?? '',
      flags: json['flag'] as int? ?? 0,
      vip: json['vip'] as int? ?? 0,
    );
  }

  final int id;
  final String name;
  final String host;
  final int flags;
  final int vip;
  bool get supportsHosting => (flags & 0x320) == 0x20;
  bool get acceptsNew => (flags & 4) != 0;
  bool get mainland => (flags & 8) != 0;
  bool usableBy(SakuraAccount account) =>
      supportsHosting && vip <= account.level;
}

class SakuraFrpTunnel {
  const SakuraFrpTunnel({
    required this.id,
    required this.name,
    required this.type,
    required this.node,
    required this.online,
    required this.status,
    required this.remote,
    required this.localPort,
    this.localIp = '',
  });

  factory SakuraFrpTunnel.fromJson(Map<String, dynamic> json) {
    return SakuraFrpTunnel(
      id: _parseInt(json['id']) ?? 0,
      name: json['name'] as String? ?? '',
      type: (json['type'] as String? ?? '').toLowerCase(),
      node: _parseInt(json['node']) ?? 0,
      online: _parseBool(json['online']),
      status: _parseInt(json['status']) ?? -1,
      remote: json['remote'],
      localIp: json['local_ip'] as String? ?? '',
      localPort:
          _parseInt(json['local_port']) ?? _parseInt(json['localPort']) ?? 0,
    );
  }

  final int id;
  final String name;
  final String type;
  final int node;
  final bool online;
  final int status;
  final Object? remote;
  final int localPort;
  final String localIp;

  int? get remotePort {
    final raw = remote;
    if (raw is num) {
      return raw.toInt();
    }
    if (raw is String) {
      final text = raw.trim();
      if (text.contains(':')) {
        return int.tryParse(text.substring(text.lastIndexOf(':') + 1));
      }
      return int.tryParse(text);
    }
    return null;
  }

  bool get isUdp => type == 'udp' || type == 'eudp';

  bool get isTcp => type == 'tcp';

  bool get isUsableUdp => online && status == 0 && isUdp && remotePort != null;

  bool get isUsableTcp => online && status == 0 && isTcp && remotePort != null;

  static bool _parseBool(Object? value) {
    if (value is bool) {
      return value;
    }
    if (value is String) {
      return value.trim().toLowerCase() == 'true';
    }
    if (value is num) {
      return value != 0;
    }
    return false;
  }

  static int? _parseInt(Object? value) {
    if (value is num) {
      return value.toInt();
    }
    if (value is String) {
      return int.tryParse(value.trim());
    }
    return null;
  }
}

class SakuraFrpApiException implements Exception {
  const SakuraFrpApiException(this.message);

  final String message;

  @override
  String toString() => message;
}
