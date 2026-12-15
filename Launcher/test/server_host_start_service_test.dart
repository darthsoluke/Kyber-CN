import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/server_host/services/server_host_start_service.dart';

void main() {
  group('HostStartDraft', () {
    test('snapshots server-hosted mod sync from the submitted form', () {
      final values = _formValues(onlineMode: false, modSyncEnabled: true);

      final draft = HostStartDraft.fromForm(
        values,
        collection: ModCollectionMetaData.noMods(),
        mapEntries: const [],
      );
      values['serverHostedModSync'] = false;

      expect(draft.onlineMode, isFalse);
      expect(draft.modSyncEnabled, isTrue);
    });

    test('keeps official mode independent from the mod-sync setting', () {
      final draft = HostStartDraft.fromForm(
        _formValues(onlineMode: true, modSyncEnabled: false),
        collection: ModCollectionMetaData.noMods(),
        mapEntries: const [],
      );

      expect(draft.onlineMode, isTrue);
      expect(draft.modSyncEnabled, isFalse);
    });
  });
}

Map<String, Object?> _formValues({
  required bool onlineMode,
  required bool modSyncEnabled,
}) {
  return {
    'serverName': 'Audit test server',
    'serverPort': '25200',
    'onlineMode': onlineMode,
    'serverHostedModSync': modSyncEnabled,
  };
}
