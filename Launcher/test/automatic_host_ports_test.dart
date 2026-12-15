import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:kyber_launcher/features/server_browser/models/lan_server_metadata.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_frp_api_service.dart';
import 'package:kyber_launcher/features/server_browser/services/sakura_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';

void main() {
  test('new and recovered room use assigned ports for both tunnel modes', () {
    const node = SakuraFrpNode(
      id: 1,
      name: 'Test',
      host: 'test.invalid',
      flags: 36,
    );
    for (final label in ['Dedicated session created', 'Dedicated session']) {
      final report = DedicatedHostReport([
        '$label: 101-456',
        'Server UDP port: 26101',
        'Interface port: 19105',
        'Discovery UDP port: 25248',
        'Mod sync: enabled',
        'Mod sync TCP port: 26213',
      ]);
      expect(report.interfacePort, 19105);
      expect(report.modSyncEnabled, isTrue);
      for (final share in [true, false]) {
        final plan = SakuraHostPlan(
          node: node,
          gamePort: report.gamePort,
          discoveryPort: report.discoveryPort,
          modSyncPort: report.modSyncPort,
          mods: share,
        );
        expect(plan.tunnels, [
          (type: 'udp', port: 26101),
          if (share) (type: 'tcp', port: 26213) else (type: 'udp', port: 25248),
        ]);
        expect(plan.fits(2, []), isTrue);
      }
    }
  });

  test('direct discovery accepts the assigned metadata port', () async {
    final socket = await RawDatagramSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(socket.close);
    int probes = 0;
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final packet = socket.receive();
      if (packet == null) return;
      final message = utf8.decode(packet.data);
      if (!message.contains(':') || ++probes == 1) return;
      socket.send(
        utf8.encode(
          jsonEncode({
            'protocol': 'kyber_lan_v1',
            'probeNonce': message.split(':').last,
            'port': 26101,
            'authMode': 'offline',
            'dedicated': true,
            'mods': [
              {'name': 'room', 'version': '1'},
            ],
            'modSync': {
              'enabled': true,
              'port': 26213,
              'manifestSha256': 'a' * 64,
            },
          }),
        ),
        packet.address,
        packet.port,
      );
    });
    final room = await LanServerDiscoveryService().discoverEndpoint(
      host: '127.0.0.1',
      expectedGamePort: 26101,
      metadataPort: socket.port,
      timeout: const Duration(milliseconds: 500),
    );
    final invite = SakuraFrpDiscoveryService.parseInvite(
      '127.0.0.1:${socket.port}->31111#mods=https://cdn.example/files/',
    )!;
    final external = await LanServerDiscoveryService().discoverSakuraEndpoint(
      invite,
    );
    expect(external.port, 31111);
    expect(external.meta[LanServerMetadata.modSyncEnabledKey], '0');
    expect(external.meta[LanServerMetadata.modSyncManifestUrlKey], isEmpty);
    expect(external.meta[LanServerMetadata.modPackageKey], '1');
    expect(
      external.meta[LanServerMetadata.modMirrorKey],
      'https://cdn.example/files/manifest.json',
    );
    expect(external.meta[LanServerMetadata.modSyncManifestSha256Key], 'a' * 64);
    expect(probes, greaterThanOrEqualTo(3));
    expect(room.port, 26101);
    expect(room.meta.values, contains('http://127.0.0.1:26213/manifest.json'));
  });

  test(
    'Windows host registration survives a reader and selects free ports',
    () async {
      final root = await Directory.systemTemp.createTemp('kyber_marker_');
      addTearDown(() => root.delete(recursive: true));
      final result = await Process.run(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'''
$ErrorActionPreference='Stop'
$PidFile=Join-Path $env:TEST_ROOT 'dedicated_host.pid'
$ast=[Management.Automation.Language.Parser]::ParseFile($env:HOST_SCRIPT,[ref]$null,[ref]$null)
$ast.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Select-HostPort','Write-DedicatedPidMarker','Get-DedicatedRecord','Get-SessionId','Read-SessionFile','Get-GameMarkerPath','Remove-DedicatedRecord')},$true) | ForEach-Object {. ([ScriptBlock]::Create($_.Extent.Text))}
$record=[ordered]@{schema='kyber_dedicated_pid_v2';port=26100;cli=@{Id=123;StartTimeUtc='2026-01-01T12:00:00Z'};game=$null}
Write-DedicatedPidMarker $record
$reader=[IO.File]::Open($PidFile,'Open','Read','ReadWrite')
try {
 $record.game=@{Id=456}
 Write-DedicatedPidMarker $record
 if ((Get-DedicatedRecord).game.Id -ne 456) {throw 'game not recorded'}
} finally { $reader.Dispose() }
Remove-DedicatedRecord $record
if (Get-DedicatedRecord) {throw 'stale session'}
$u=[Net.Sockets.UdpClient]::new(0)
$t=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$t.Start()
try {
 $udp=$u.Client.LocalEndPoint.Port
 $tcp=$t.LocalEndpoint.Port
 if ((Select-HostPort -Preferred $udp -Udp) -eq $udp) {throw 'busy UDP port'}
 if ((Select-HostPort -Preferred $tcp) -eq $tcp) {throw 'busy TCP port'}
} finally {
 $u.Dispose()
 $t.Stop()
}
''',
        ],
        environment: {
          'TEST_ROOT': root.path,
          'HOST_SCRIPT': File('../scripts/run-dedicated.ps1').absolute.path,
        },
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(root.listSync(), isEmpty);
    },
    skip: !Platform.isWindows,
  );
}
