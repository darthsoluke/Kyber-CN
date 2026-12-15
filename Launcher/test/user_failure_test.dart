import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grpc/grpc.dart' show GrpcError;
import 'package:kyber_launcher/core/i18n/app_localizations.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';

void main() {
  final options = RequestOptions(path: '/tunnels');
  DioException status(int code) => DioException.badResponse(
    statusCode: code,
    requestOptions: options,
    response: Response<void>(requestOptions: options, statusCode: code),
  );
  final cases = <(FailureArea, Object, String)>[
    (
      FailureArea.control,
      const GrpcError.invalidArgument('bad arguments'),
      'room.commandInvalid',
    ),
    (
      FailureArea.control,
      const GrpcError.failedPrecondition('loading'),
      'room.commandBusy',
    ),
    (FailureArea.modSync, 'Mod transfer conflict', 'pack.conflict'),
    (
      FailureArea.host,
      'EA activation failed. Check the EA error dialog.',
      'room.activation',
    ),
    (FailureArea.host, 'EA_LICENSE_NETWORK', 'room.eaNetwork'),
    (FailureArea.host, 'EA_LICENSE_HTTP_429', 'room.eaLimit'),
    (FailureArea.host, 'EA_LICENSE_HTTP_502', 'room.eaUnavailable'),
    (FailureArea.host, 'EA_LICENSE_CERTIFICATE', 'room.certificate'),
    (FailureArea.host, 'EA_LICENSE_HTTP_401', 'room.account'),
    (FailureArea.host, 'UDP 26100 already in use', 'room.portBusy'),
    (FailureArea.host, 'Game process exited before readiness', 'room.exit'),
    (
      FailureArea.host,
      'Maxima service installation timed out',
      'failure.service',
    ),
    (FailureArea.host, 'missing BFII installation', 'failure.gamePath'),
    (FailureArea.host, 'Failed to load mod', 'room.mod'),
    (
      FailureArea.host,
      'Server was not ready after 480s in dedicated_runtime',
      'failure.startTimeout',
    ),
    (FailureArea.launch, 'MissingMaximaFiles', 'failure.package'),
    (FailureArea.login, 'GameNotOwned', 'failure.ownership'),
    (FailureArea.join, const GrpcError.notFound(), 'failure.gone'),
    (FailureArea.join, 'INVALID_PASSWORD', 'join.invalidPassword'),
    (FailureArea.join, 'server is full', 'failure.full'),
    (
      FailureArea.join,
      TimeoutException(
        'Timed out waiting for BFII to enter the server. Check required mods.',
      ),
      'failure.joinTimeout',
    ),
    (FailureArea.discovery, 'No KYBER metadata response', 'failure.discovery'),
    (
      FailureArea.discovery,
      const SocketException('Failed host lookup'),
      'failure.address',
    ),
    (FailureArea.modSync, 'Mod manifest hash mismatch', 'failure.hash'),
    (FailureArea.download, status(404), 'failure.expired'),
    (
      FailureArea.importMod,
      const FileSystemException('write', '', OSError('test', 112)),
      'failure.storage',
    ),
    (
      FailureArea.uninstall,
      const FileSystemException('delete', '', OSError('test', 32)),
      'failure.inUse',
    ),
    (FailureArea.sakuraLogin, status(401), 'invite.loginFailed'),
    (FailureArea.sakuraNode, status(403), 'failure.nodeAccess'),
    (FailureArea.sakuraTunnel, status(429), 'failure.rateLimit'),
    (FailureArea.sakuraTunnel, status(503), 'failure.sakuraNetwork'),
    (FailureArea.sakuraClient, 'checksum mismatch', 'failure.clientHash'),
    (FailureArea.sakuraTunnel, 'Duplicate tunnel', 'failure.tunnelConflict'),
  ];

  for (final (area, error, expected) in cases) {
    test(
      '${area.name} reports $expected',
      () => expect(area.key(error), expected),
    );
  }

  test('display text is translated and never contains raw details', () {
    final zh = AppLocalizations.lookup(const Locale('zh', 'CN'));
    final en = AppLocalizations.lookup(const Locale('en'));
    for (final key in {
      ...cases.map((c) => c.$3),
      ...FailureArea.values.map(
        (area) => area.key('StateError: private-detail'),
      ),
    }) {
      expect(zh.text(key), matches(RegExp('[一-龥]')), reason: key);
      expect(en.text(key), isNot(key));
      expect(zh.text(key), isNot(contains('private-detail')));
    }
  });
}
