part of 'server_browser_cubit.dart';

const _notProvided = Object();

typedef JoinProgress = ({String stage, int done, int total});

class ServerBrowserState {
  const ServerBrowserState({
    this.selectedServer,
    this.joiningServer,
    this.progress,
  });

  final Object? selectedServer;
  final Server? joiningServer;
  final JoinProgress? progress;

  ServerBrowserState copyWith({
    Object? selectedServer = _notProvided,
    Object? joiningServer = _notProvided,
    Object? progress = _notProvided,
  }) {
    return ServerBrowserState(
      progress: joiningServer == null
          ? null
          : identical(progress, _notProvided)
          ? this.progress
          : progress as JoinProgress?,
      selectedServer: identical(selectedServer, _notProvided)
          ? this.selectedServer
          : selectedServer,
      joiningServer: identical(joiningServer, _notProvided)
          ? this.joiningServer
          : joiningServer as Server?,
    );
  }
}
