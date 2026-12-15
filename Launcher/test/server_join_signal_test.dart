import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/kyber/providers/kyber_status_cubit.dart';

void main() {
  test('early disconnect fails even before the first client state poll', () {
    final signal = ServerJoinSignal()..onLeft();
    expect(signal.checkConnection, throwsStateError);
    expect(ServerJoinSignal().checkConnection, returnsNormally);
  });

  test('leaving the previous room does not fail a live switch', () {
    final signal = ServerJoinSignal(switching: true)..onLeft();
    expect(signal.confirmed(targetId: 'new', clientId: null), isFalse);
    signal.onJoined();
    expect(signal.confirmed(targetId: 'new', clientId: 'old'), isFalse);
    expect(signal.confirmed(targetId: 'new', clientId: 'new'), isTrue);
  });

  test('a second disconnect during a switch is terminal', () {
    final signal = ServerJoinSignal(switching: true)
      ..onLeft()
      ..onLeft();
    expect(signal.checkConnection, throwsStateError);
  });

  test('seeing the target ends the old-room exception before OnServerJoined', () {
    final signal = ServerJoinSignal(switching: true);
    expect(signal.confirmed(targetId: 'new', clientId: 'new'), isFalse);
    signal.onLeft();
    expect(
      () => signal.confirmed(targetId: 'new', clientId: null),
      throwsStateError,
    );
  });
}
