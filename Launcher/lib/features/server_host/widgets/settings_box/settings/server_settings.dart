import 'dart:io';
import 'package:kyber_launcher/features/server_browser/dialogs/join_server_dialog.dart';
import 'package:kyber_launcher/features/kyber/services/server_join_collection_service.dart';
import 'package:file_selector/file_selector.dart' show getDirectoryPath;
import 'package:kyber_launcher/features/server_browser/services/mod_package_service.dart';
import 'package:kyber_launcher/features/kyber/helper/kyber_server_helper.dart';
import 'package:kyber_launcher/features/server_browser/services/lan_server_discovery_service.dart';
import 'package:kyber_launcher/features/server_browser/services/direct_mod_sync_service.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:form_builder_validators/form_builder_validators.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/maxima/models/maxima_game_instance.dart';
import 'package:kyber_launcher/features/maxima/services/maxima_instance_service.dart';
import 'package:kyber_launcher/features/server_browser/dialogs/sakura_frp_setup_dialog.dart';
import 'package:kyber_launcher/features/server_host/dialogs/dedicated_host_setup_dialog.dart';
import 'package:kyber_launcher/features/server_host/services/dedicated_server_network_service.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/features/server_moderation/providers/moderation_cubit.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

class ServerSettings extends StatelessWidget {
  const ServerSettings({super.key, this.lanOnly = false});

  final bool lanOnly;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return SuperListView(
      children: [
        if (lanOnly) const BfiiHostControlPanel(),
        FormBuilderField<bool>(
          name: 'onlineMode',
          initialValue: lanOnly ? false : null,
          builder: (onlineModeField) {
            final onlineMode = onlineModeField.value ?? !lanOnly;
            return KyberTable(
              itemStyle: const TextStyle(fontSize: 17),
              items: [
                if (!lanOnly)
                  KyberTableItem.custom(
                    title: l10n.text('host.authMode'),
                    builder: (hovered) {
                      return KyberTableSwitch(
                        hover: hovered,
                        value: onlineMode,
                        disabledText: l10n.text('host.offline'),
                        enabledText: l10n.text('host.online'),
                        onChanged: onlineModeField.didChange,
                      );
                    },
                  ),
                KyberTableItem.custom(
                  title: l10n.text('host.maxPlayers'),
                  builder: (hovered) {
                    return FormBuilderField<int>(
                      name: 'maxPlayers',
                      builder: (field) {
                        return KyberTableSlider(
                          hover: hovered,
                          min: 2,
                          max: 64,
                          value: field.value!,
                          onChanged: field.didChange,
                        );
                      },
                    );
                  },
                ),
                KyberTableItem.custom(
                  title: l10n.text('host.password'),
                  builder: (hovered) {
                    return KyberFormInputField(
                      name: 'password',
                      isSensitive: true,
                      placeholder: l10n.text('host.passwordPlaceholder'),
                      validator: FormBuilderValidators.compose(
                        [
                          FormBuilderValidators.maxLength(
                            25,
                            checkNullOrEmpty: false,
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            );
          },
        ),
        KyberSectionDropdown(
          title: l10n.text('tunnel.advanced'),
          child: KyberTable(
            itemStyle: const TextStyle(fontSize: 17),
            items: [
              KyberTableItem.custom(
                title: l10n.text('host.port'),
                builder: (hovered) {
                  return SizedBox(
                    width: 140,
                    child: KyberFormInputField(
                      name: 'serverPort',
                      placeholder: l10n.text('host.portPlaceholder'),
                      validator: (value) {
                        final port = int.tryParse((value ?? '').toString());
                        if (port == null ||
                            port <= 0 ||
                            port > 65535 ||
                            port == 25249) {
                          return l10n.text('host.invalidPort');
                        }

                        return null;
                      },
                    ),
                  );
                },
              ),
              if (lanOnly)
                KyberTableItem.custom(
                  title: l10n.text('host.serverHostedModSync'),
                  builder: (hovered) {
                    return FormBuilderField<bool>(
                      name: 'serverHostedModSync',
                      builder: (field) {
                        final value = field.value ?? true;
                        return KyberTableSwitch(
                          hover: hovered,
                          value: value,
                          disabledText: l10n.text('common.disabled'),
                          enabledText: l10n.text('common.enabled'),
                          onChanged: field.didChange,
                        );
                      },
                    );
                  },
                ),
              KyberTableItem.button(
                title: l10n.text('settings.dedicatedHost.gamePath'),
                text: l10n.text('common.change'),
                onClick: () => showKyberDialog(
                  context: context,
                  builder: (_) => const DedicatedHostSetupDialog(),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class BfiiHostControlPanel extends StatelessWidget {
  const BfiiHostControlPanel({
    this.showOpenPanelButton = true,
    super.key,
  });

  final bool showOpenPanelButton;

  @override
  Widget build(BuildContext context) {
    final instanceService = sl.get<MaximaInstanceService>();
    final externalService = sl.get<ExternalDedicatedHostService>();

    return ListenableBuilder(
      listenable: externalService,
      builder: (context, _) {
        final externalState = externalService.state;
        if (externalState.isRunning ||
            externalState.status == ExternalDedicatedHostStatus.stopping) {
          return _ExternalBfiiHostControlPanel(
            service: externalService,
            state: externalState,
            showOpenPanelButton: showOpenPanelButton,
          );
        }

        return ListenableBuilder(
          listenable: instanceService,
          builder: (context, _) {
            final l10n = context.l10n;
            final server = instanceService.bfiiHostInstance;
            if (server == null) {
              return const SizedBox.shrink();
            }

            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: .28),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: .14),
                  ),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.text('host.dedicatedControl.title'),
                      style: FluentTheme.of(context).typography.bodyStrong,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      l10n.text(
                        'host.dedicatedControl.status',
                        params: {
                          'pid': server.pid,
                          'mods': server.gameplayMods.length,
                        },
                      ),
                      style: FluentTheme.of(context).typography.caption,
                    ),
                    const SizedBox(height: 8),
                    _DedicatedServerMetadata(server: server),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        if (showOpenPanelButton) ...[
                          KyberButton(
                            text: l10n.text('host.dedicatedControl.openPanel'),
                            onPressed: () async {
                              try {
                                await context
                                    .read<ModerationCubit>()
                                    .selectServer();
                              } on Object catch (e) {
                                NotificationService.error(
                                  message: FailureArea.control.describe(e),
                                );
                              }
                            },
                          ),
                          const SizedBox(width: 8),
                        ],
                        KyberButton(
                          tone: KyberButtonTone.danger,
                          text: l10n.text('host.dedicatedControl.stop'),
                          onPressed: () async {
                            try {
                              await instanceService.stopBfiiHostServer();
                              if (context.mounted) {
                                context.read<ModerationCubit>().unloadServer();
                              }
                              NotificationService.info(
                                message: l10n.text(
                                  'host.dedicatedControl.stopped',
                                ),
                              );
                            } on Object catch (e) {
                              NotificationService.error(
                                message: FailureArea.control.describe(e),
                              );
                            }
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class _ExternalBfiiHostControlPanel extends StatelessWidget {
  const _ExternalBfiiHostControlPanel({
    required this.service,
    required this.state,
    required this.showOpenPanelButton,
  });

  final ExternalDedicatedHostService service;
  final ExternalDedicatedHostState state;
  final bool showOpenPanelButton;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final canStop =
        state.status != ExternalDedicatedHostStatus.starting &&
        state.status != ExternalDedicatedHostStatus.stopping;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .28),
          border: Border.all(
            color: _statusColor().withValues(alpha: .38),
          ),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              state.serverName ?? '',
              style: FluentTheme.of(context).typography.bodyStrong,
            ),
            const SizedBox(height: 8),
            Text(
              _statusText(context),
              style: FluentTheme.of(context).typography.caption?.copyWith(
                color: _statusColor(),
              ),
            ),
            const SizedBox(height: 8),
            _ExternalDedicatedServerMetadata(state: state),
            const SizedBox(height: 10),
            KyberSectionDropdown(
              title: l10n.text('host.dedicatedControl.logs'),
              child: _ExternalHostLogs(logs: state.logs),
            ),
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (showOpenPanelButton &&
                    state.status == ExternalDedicatedHostStatus.running) ...[
                  KyberButton(
                    text: l10n.text('host.dedicatedControl.openPanel'),
                    onPressed: () async {
                      try {
                        await context.read<ModerationCubit>().selectServer();
                      } on Object catch (e) {
                        NotificationService.error(
                          message: FailureArea.control.describe(e),
                        );
                      }
                    },
                  ),
                  const SizedBox(width: 8),
                ],
                KyberButton(
                  text: l10n.text('host.dedicatedControl.stop'),
                  onPressed: canStop
                      ? () async {
                          try {
                            final session = service.state.startedAt;
                            final confirm = await showKyberDialog<bool>(
                              context: context,
                              builder: (dialog) => KyberContentDialog(
                                title: Text(l10n.text('motion.stopTitle')),
                                constraints: const BoxConstraints(
                                  maxWidth: 530,
                                  maxHeight: 285,
                                ),
                                content: Text(l10n.text('motion.stopBody')),
                                actions: [
                                  KyberButton(
                                    text: l10n.text('common.cancel'),
                                    onPressed: () =>
                                        Navigator.pop(dialog, false),
                                  ),
                                  KyberButton(
                                    tone: KyberButtonTone.danger,
                                    text: l10n.text(
                                      'host.dedicatedControl.stop',
                                    ),
                                    onPressed: () =>
                                        Navigator.pop(dialog, true),
                                  ),
                                ],
                              ),
                            );
                            if (confirm != true ||
                                !context.mounted ||
                                service.state.startedAt != session)
                              return;
                            await service.stop();
                            if (context.mounted) {
                              context.read<ModerationCubit>().unloadServer();
                            }
                            NotificationService.info(
                              message: l10n.text(
                                'host.dedicatedControl.stopped',
                              ),
                            );
                          } on Object catch (e) {
                            NotificationService.error(
                              message: FailureArea.stop.describe(e),
                            );
                          }
                        }
                      : null,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Color _statusColor() {
    return switch (state.status) {
      ExternalDedicatedHostStatus.running => Colors.green,
      ExternalDedicatedHostStatus.failed => Colors.red,
      ExternalDedicatedHostStatus.stopping => Colors.orange,
      ExternalDedicatedHostStatus.starting => Colors.yellow,
      ExternalDedicatedHostStatus.idle => Colors.white,
    };
  }

  String _statusText(BuildContext context) {
    final l10n = context.l10n;
    final status = l10n.text(
      switch (state.status) {
        ExternalDedicatedHostStatus.running => 'host.dedicatedControl.running',
        ExternalDedicatedHostStatus.failed => 'host.dedicatedControl.failed',
        ExternalDedicatedHostStatus.stopping =>
          'host.dedicatedControl.stopping',
        ExternalDedicatedHostStatus.starting =>
          'host.dedicatedControl.starting',
        ExternalDedicatedHostStatus.idle => 'host.dedicatedControl.idle',
      },
    );

    return status;
  }
}

class _ExternalDedicatedServerMetadata extends StatefulWidget {
  const _ExternalDedicatedServerMetadata({required this.state});

  final ExternalDedicatedHostState state;
  @override
  State<_ExternalDedicatedServerMetadata> createState() => _RoomAddresses();
}

class _RoomAddresses extends State<_ExternalDedicatedServerMetadata> {
  bool joining = false;
  bool exporting = false;
  int exported = 0;
  int totalFiles = 0;

  Future<void> _exportMods() async {
    final state = widget.state;
    if (exporting || !state.isRunning) return;
    bool active() =>
        mounted &&
        widget.state.isRunning &&
        widget.state.startedAt == state.startedAt;
    setState(() {
      exporting = true;
      exported = totalFiles = 0;
    });
    try {
      final path = await getDirectoryPath();
      if (path == null || !active()) return;
      final room = await LanServerDiscoveryService().discoverEndpoint(
        host: '127.0.0.1',
        expectedGamePort: state.port!,
        metadataPort: state.discoveryPort,
        timeout: const Duration(milliseconds: 900),
      );
      if (!active()) return;
      final output =
          await ModPackageService(
            DirectModSyncService(),
            ModService.getBasePathAsDir(),
          ).exportRoom(
            room,
            Directory(path),
            active: active,
            progress: (count, total) {
              if (active())
                setState(() {
                  exported = count;
                  totalFiles = total;
                });
            },
          );
      if (active())
        NotificationService.success(
          message: context.l10n.text(
            'pack.exported',
            params: {'path': output.path},
          ),
        );
    } on Object catch (error) {
      if (active())
        NotificationService.error(message: FailureArea.modSync.describe(error));
    } finally {
      if (mounted) setState(() => exporting = false);
    }
  }

  Future<void> _joinOwnRoom({required bool public}) async {
    if (joining || !widget.state.isRunning) return;
    final session = widget.state.startedAt;
    setState(() => joining = true);
    try {
      final host = sl.get<ExternalDedicatedHostService>();
      final sharing = host.sharing;
      final endpoint = public ? sharing.endpoint : null;
      if (public && endpoint == null) return;
      final discovery = LanServerDiscoveryService();
      final room = endpoint == null
          ? await discovery.discoverEndpoint(
              host: '127.0.0.1',
              expectedGamePort: widget.state.port!,
              metadataPort: widget.state.discoveryPort,
              timeout: const Duration(milliseconds: 900),
            )
          : await discovery.discoverExternalEndpoint(
              host: endpoint.host,
              metadataPort: endpoint.metadataPort,
              gamePort: endpoint.gamePort,
              source: endpoint.httpMetadata ? 'invite_http' : 'invite',
              publicModSyncBaseUrl: endpoint.modSyncBaseUrl,
            );
      bool current() =>
          mounted &&
          widget.state.isRunning &&
          widget.state.startedAt == session &&
          (!public ||
              sharing.endpoint?.toEndpointLine() == endpoint?.toEndpointLine());
      await sl.isReady<ModService>();
      if (!mounted) return;
      if (!current()) {
        NotificationService.error(message: context.l10n.text('room.changed'));
        return;
      }
      final selection = await showKyberDialog<JoinDialogResult>(
        context: context,
        builder: (_) => CosmeticModsDialog(
          server: room,
          skipPasswordCheck: true,
          ownRoom: true,
        ),
      );
      if (selection == null || !mounted) return;
      if (!current()) {
        NotificationService.error(message: context.l10n.text('room.changed'));
        return;
      }
      final loadout = ServerJoinCollectionService().ownLoadout(
        server: room,
        host: widget.state.hostCollection,
        personal: selection.collection,
      );
      await KyberServerHelper.joinServer(
        room,
        selectedCollection: loadout,
        spectator: selection.spectator,
        password: room.requiresPassword ? host.roomPassword : null,
      );
    } on Object catch (error) {
      if (mounted)
        NotificationService.error(message: FailureArea.join.describe(error));
    } finally {
      if (mounted) setState(() => joining = false);
    }
  }

  late final addressesFuture = const DedicatedServerNetworkService()
      .getJoinAddresses(port: widget.state.port!);

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final state = widget.state;
    final sharing = sl.get<ExternalDedicatedHostService>().sharing;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListenableBuilder(
          listenable: sharing,
          builder: (context, _) {
            final enabled = state.isRunning && !joining;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (sharing.endpoint != null) ...[
                  KyberButton(
                    tone: KyberButtonTone.primary,
                    text: l10n.text('room.joinPublic'),
                    onPressed: enabled
                        ? () => _joinOwnRoom(public: true)
                        : null,
                  ),
                  const SizedBox(height: 8),
                ],
                KyberButton(
                  tone: sharing.endpoint == null
                      ? KyberButtonTone.primary
                      : KyberButtonTone.secondary,
                  text: l10n.text(
                    joining
                        ? 'room.joining'
                        : sharing.endpoint == null
                        ? 'room.joinSelf'
                        : 'room.joinLocal',
                  ),
                  onPressed: enabled ? () => _joinOwnRoom(public: false) : null,
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 8),
        ListenableBuilder(
          listenable: sharing,
          builder: (context, _) {
            return KyberButton(
              text: l10n.text(
                sharing.endpoint != null ? 'invite.online' : 'invite.open',
              ),
              onPressed: state.isRunning
                  ? () => showKyberDialog<bool>(
                      context: context,
                      builder: (_) => const SakuraFrpSetupDialog(),
                    )
                  : null,
            );
          },
        ),
        const SizedBox(height: 8),
        if (state.modSyncEnabled) ...[
          KyberButton(
            text: exporting
                ? l10n.text(
                    'pack.exporting',
                    params: {'done': exported, 'total': totalFiles},
                  )
                : l10n.text('pack.export'),
            onPressed: !state.isRunning || exporting ? null : _exportMods,
          ),
          if (exporting)
            ProgressBar(
              value: totalFiles == 0 ? null : 100 * exported / totalFiles,
            ),
          const SizedBox(height: 8),
        ],
        Text(
          l10n.text('host.dedicatedControl.joinAddresses'),
          style: FluentTheme.of(context).typography.bodyStrong,
        ),
        if (sl.get<ExternalDedicatedHostService>().lanRuleUnconfirmed)
          Text(
            l10n.text('room.lanPermission'),
            style: FluentTheme.of(context).typography.caption,
          ),
        const SizedBox(height: 6),
        FutureBuilder<List<DedicatedServerJoinAddress>>(
          future: addressesFuture,
          builder: (context, snapshot) {
            final addresses = snapshot.data ?? const [];
            if (snapshot.connectionState != ConnectionState.done) {
              return const SizedBox(
                height: 18,
                width: 18,
                child: ProgressRing(strokeWidth: 2),
              );
            }

            if (addresses.isEmpty) {
              return Text(
                l10n.text('host.dedicatedControl.noJoinAddress'),
                style: FluentTheme.of(context).typography.caption,
              );
            }

            return Column(
              children: [
                _JoinAddressRow(address: addresses.first),
                if (addresses.length > 1)
                  KyberSectionDropdown(
                    title: l10n.text('room.otherAddresses'),
                    child: Column(
                      children: [
                        for (final address in addresses.skip(1))
                          _JoinAddressRow(address: address),
                      ],
                    ),
                  ),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _ExternalHostLogs extends StatelessWidget {
  const _ExternalHostLogs({required this.logs});

  final List<String> logs;

  @override
  Widget build(BuildContext context) {
    return SelectableText(
      logs.join('\n'),
      style: FluentTheme.of(context).typography.caption,
    );
  }
}

class _DedicatedServerMetadata extends StatelessWidget {
  const _DedicatedServerMetadata({required this.server});

  final BfiiHostInstance server;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final metadata = server.serverMetadata;
    final port = metadata?.port ?? 25200;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (metadata != null) ...[
          Text(
            l10n.text(
              'host.dedicatedControl.server',
              params: {
                'name': metadata.name,
                'port': metadata.port,
              },
            ),
            style: FluentTheme.of(context).typography.caption,
          ),
          if (metadata.map != null && metadata.mode != null)
            Text(
              '${metadata.map} / ${metadata.mode}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: FluentTheme.of(context).typography.caption?.copyWith(
                color: Colors.white.withValues(alpha: .62),
              ),
            ),
          const SizedBox(height: 8),
        ],
        Text(
          l10n.text('host.dedicatedControl.joinAddresses'),
          style: FluentTheme.of(context).typography.bodyStrong,
        ),
        const SizedBox(height: 6),
        FutureBuilder<List<DedicatedServerJoinAddress>>(
          future: const DedicatedServerNetworkService().getJoinAddresses(
            port: port,
          ),
          builder: (context, snapshot) {
            final addresses = snapshot.data ?? const [];
            if (snapshot.connectionState != ConnectionState.done) {
              return const SizedBox(
                height: 18,
                width: 18,
                child: ProgressRing(strokeWidth: 2),
              );
            }

            if (addresses.isEmpty) {
              return Text(
                l10n.text('host.dedicatedControl.noJoinAddress'),
                style: FluentTheme.of(context).typography.caption,
              );
            }

            return Column(
              children: [
                for (final address in addresses.take(4))
                  _JoinAddressRow(address: address),
              ],
            );
          },
        ),
      ],
    );
  }
}

class _JoinAddressRow extends StatelessWidget {
  const _JoinAddressRow({required this.address});

  final DedicatedServerJoinAddress address;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Padding(
      padding: const EdgeInsets.only(bottom: 5),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '${address.endpoint} (${address.interfaceName})',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: FluentTheme.of(context).typography.caption,
            ),
          ),
          const SizedBox(width: 8),
          KyberButton(
            text: l10n.text('common.copy'),
            onPressed: () async {
              await Clipboard.setData(
                ClipboardData(text: address.endpoint),
              );
              NotificationService.info(
                message: l10n.text('common.copiedToClipboard'),
              );
            },
          ),
        ],
      ),
    );
  }
}
