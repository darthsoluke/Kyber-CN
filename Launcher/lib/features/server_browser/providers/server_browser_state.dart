part of 'server_browser_cubit.dart';

const _notProvided = Object();

class ServerBrowserState {
  const ServerBrowserState({
    this.selectedServer,
    this.joiningServer,
  });

  final Object? selectedServer;
  final Server? joiningServer;

  ServerBrowserState copyWith({
    Object? selectedServer = _notProvided,
    Object? joiningServer = _notProvided,
  }) {
    return ServerBrowserState(
      selectedServer: identical(selectedServer, _notProvided)
          ? this.selectedServer
          : selectedServer,
      joiningServer: identical(joiningServer, _notProvided)
          ? this.joiningServer
          : joiningServer as Server?,
    );
  }
}
