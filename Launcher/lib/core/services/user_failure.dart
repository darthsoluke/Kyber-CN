import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:grpc/grpc.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';

enum FailureArea {
  host('room.retry'),
  folder('failure.folder'),
  update('failure.update'),
  manage('failure.manage'),
  control('failure.control'),
  stop('failure.stop'),
  login('failure.login'),
  launch('failure.launch'),
  join('failure.join'),
  discovery('failure.discovery'),
  importMod('failure.import'),
  uninstall('failure.uninstall'),
  download('failure.download'),
  modSync('failure.modSync'),
  sakuraLogin('invite.loginFailed'),
  sakuraNode('failure.node'),
  sakuraTunnel('invite.quota'),
  sakuraClient('invite.client')
  ;

  const FailureArea(this.defaultKey);
  final String defaultKey;

  String describe(Object? error) => Localization.current.text(key(error));

  String key(Object? error) {
    final reason = error.toString().toLowerCase();
    bool has(String fragment) => reason.contains(fragment);
    bool any(List<String> phrases) => phrases.any(has);
    final status = error is DioException ? error.response?.statusCode : null;
    final osCode = error is FileSystemException
        ? error.osError?.errorCode
        : null;
    final grpc = error is GrpcError ? error.code : null;
    final network =
        error is SocketException ||
        error is TimeoutException ||
        grpc == StatusCode.unavailable ||
        grpc == StatusCode.deadlineExceeded ||
        (error is DioException && error.response == null) ||
        any([
          'tls handshake',
          'connection reset',
          'timed out',
          'dns error',
          'failed host lookup',
          'connection refused',
          'socketexception',
        ]);

    if (error is WebSocketException && error.httpStatusCode == 404)
      return 'failure.gone';
    if (this == control && grpc == StatusCode.notFound) return 'failure.gone';
    if ((this == join || this == discovery) &&
        (has('timed out waiting for bfii to enter') ||
            has('server did not reply'))) {
      return 'failure.joinTimeout';
    }
    if (this == join && has('invalid_password')) return 'join.invalidPassword';
    if (has('checksum mismatch') && this == sakuraClient)
      return 'failure.clientHash';
    if (osCode == 112 ||
        osCode == 28 ||
        any(['disk full', 'no space left', 'not enough space'])) {
      return 'failure.storage';
    }
    if (has('host_session_write') ||
        has('无法删除要被替换的文件') ||
        has('unable to remove the file to be replaced'))
      return 'room.sessionWrite';
    if (has('no available udp host port') || has('no available tcp host port'))
      return 'room.autoPortFailed';
    if (osCode == 32 || has('being used by another process'))
      return 'failure.inUse';
    if (osCode == 5 ||
        any([
          'access denied',
          'permission denied',
          'access is denied',
          'os error 5)',
          'errno = 5',
          'not writable',
          '拒绝访问',
        ])) {
      return 'failure.permission';
    }
    if (this == sakuraLogin ||
        this == sakuraNode ||
        this == sakuraTunnel ||
        this == sakuraClient) {
      if (status == 401 || has('missing account')) return 'invite.loginFailed';
      if (status == 403) return 'failure.nodeAccess';
      if (status == 429) return 'failure.rateLimit';
      if (network || (status != null && status >= 500))
        return 'failure.sakuraNetwork';
      if (any(['tunnel name in use', 'duplicate tunnel']))
        return 'failure.tunnelConflict';
      if (has('tunnel is unavailable')) return 'failure.node';
      return defaultKey;
    }

    if (has('ea_license_certificate') ||
        has('unknownissuer') ||
        has('invalid peer certificate')) {
      return 'room.certificate';
    }
    if (has('ea_license_network') || (this == host && has('tls handshake eof')))
      return 'room.eaNetwork';
    if (this == control && grpc == StatusCode.invalidArgument)
      return 'room.commandInvalid';
    if (this == control && grpc == StatusCode.failedPrecondition)
      return 'room.commandBusy';
    if (has('ea activation failed')) return 'room.activation';
    if (has('ea_license_http_429')) return 'room.eaLimit';
    if (has('ea_license_http_5')) return 'room.eaUnavailable';
    if (any([
      'ea_license_http_401',
      'ea_license_http_403',
      'invalid license',
      'invalid cipher',
      'invalid_grant',
      'login failed',
      'lsx challengeresponse',
      'invalid redirect',
      'failed to find auth code',
      'invalid_password',
      'invalidpassword',
    ])) {
      return 'room.account';
    }
    if (has('ea_license_http_')) return 'failure.eaRejected';
    if (any([
      'game not installed',
      'missing bfii installation',
      'game-path points',
      'game not found',
      'battlefront ii executable',
      'battlefront ii not found',
    ]))
      return 'failure.gamePath';
    if (any(['game not owned', 'gamenotowned', 'does not own']))
      return 'failure.ownership';
    if (any([
      'bundled kyber module',
      'module-path',
      'incomplete bundled dedicated_runtime',
      'missingmaximafiles',
      'dedicated runtime package',
      'missing required runtime',
    ]))
      return 'failure.package';
    if (any([
      'maximabackgroundservice',
      'maximafailedbackgroundservice',
      'maxima service',
      'failed to start maxima',
    ]))
      return 'failure.service';
    if (has('downloadurl') || has('compatibility build'))
      return 'room.download';
    if (any([
      'dedicated cleanup required',
      'failed to stop the external',
      'server may still be running',
    ]))
      return 'failure.stop';
    if (has('already in use') ||
        has('reserved for lan') ||
        has('failed to bind'))
      return 'room.portBusy';
    if (has('room mod loadout changed')) return 'room.modsChanged';
    if (has('running game mod mismatch')) return 'failure.gameModsChanged';
    if (has('disconnected before joining')) return 'failure.joinLost';
    if (has('already running') || has('close the running bfii'))
      return 'room.closeGame';
    if (has('kyber unloaded') || has('game process exited before readiness'))
      return 'room.exit';
    if (has('module interface') || has('failed to inject kyber'))
      return 'failure.module';
    if (has('did not become ready') ||
        has('was not ready') ||
        has('startup stalled'))
      return 'failure.startTimeout';
    if (any([
      'hash mismatch',
      'checksum mismatch',
      'size does not match',
      'unexpected file size',
      'verified mod changed',
      'file identity does not match',
      'sha-256 mismatch',
    ]))
      return 'failure.hash';
    if (has('mod transfer conflict')) return 'pack.conflict';
    if (has('missing package')) return 'pack.incomplete';
    if (has('package already exists')) return 'pack.exists';
    if (has('export inside mod library')) return 'pack.outsideLibrary';
    if (has('manifest') && (this == join || this == modSync))
      return 'failure.modSync';
    if (any([
      'missing files',
      'dependency is missing',
      'missing mod',
      'required mod',
      'mod loading',
      'failed to load mod',
      'collection dependency',
      'cannot be parsed',
      'mod file is missing',
    ]))
      return 'room.mod';
    if (has('already installed')) return 'failure.installed';
    if (has('nexus') || has('missingnexusauth')) return 'failure.nexus';
    if (has('link expired')) return 'failure.expired';
    if (this == join || this == discovery) {
      if (grpc == StatusCode.notFound || has('server not found'))
        return 'failure.gone';
      if (has('invalid password') ||
          has('incorrect password') ||
          has('wrong password'))
        return 'join.invalidPassword';
      if (has('server is full') || has('server full')) return 'failure.full';
      if (has('no proxy available')) return 'failure.proxy';
      if (has('not registered')) return 'failure.unregistered';
      if (has('no ipv4') || has('failed host lookup')) return 'failure.address';
      if (has('metadata response')) return 'failure.discovery';
      if (has('did not reply') || network) return 'failure.joinTimeout';
    }
    if (this == download && status == 404) return 'failure.expired';
    if (network && (this == login || this == launch || this == host)) {
      return this == host ? 'room.eaNetwork' : 'failure.network';
    }
    return defaultKey;
  }
}
