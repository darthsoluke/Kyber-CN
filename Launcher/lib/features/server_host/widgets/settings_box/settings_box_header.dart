import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber/diagnostics.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:form_builder_validators/form_builder_validators.dart';
import 'package:grpc/grpc.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/map_rotation/providers/map_rotation_cubit.dart';
import 'package:kyber_launcher/features/server_host/dialogs/dedicated_host_setup_dialog.dart';
import 'package:kyber_launcher/features/server_host/dialogs/host_start_progress_dialog.dart';
import 'package:kyber_launcher/features/server_host/models/host_start_progress_event.dart';
import 'package:kyber_launcher/features/server_host/providers/host_collection_cubit.dart';
import 'package:kyber_launcher/features/server_host/services/dedicated_host_user_config_service.dart';
import 'package:kyber_launcher/features/server_host/services/external_dedicated_host_service.dart';
import 'package:kyber_launcher/features/server_host/services/server_host_start_service.dart';
import 'package:kyber_launcher/features/server_host/services/server_map_image_upload_service.dart';
import 'package:kyber_launcher/features/server_host/widgets/settings_box/server_settings_box.dart';
import 'package:kyber_launcher/features/server_moderation/providers/moderation_cubit.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';
import 'package:logging/logging.dart';

class SettingsBoxHeader extends StatefulWidget {
  const SettingsBoxHeader({
    required this.onPageChanged,
    required this.selectedPage,
    this.onServerStarted,
    this.lanOnly = false,
    super.key,
  });

  static final _logger = Logger('server_host_settings');

  final void Function(int page) onPageChanged;
  final int selectedPage;
  final VoidCallback? onServerStarted;
  final bool lanOnly;

  @override
  State<SettingsBoxHeader> createState() => _SettingsBoxHeaderState();
}

class _SettingsBoxHeaderState extends State<SettingsBoxHeader> {
  late final ExternalDedicatedHostService _dedicatedHostService;
  bool _starting = false;

  @override
  void initState() {
    super.initState();
    _dedicatedHostService = sl.get<ExternalDedicatedHostService>();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return AnimatedBuilder(
      animation: _dedicatedHostService,
      builder: (context, _) => Padding(
        padding: const EdgeInsets.all(
          10,
        ).copyWith(left: 10, top: 20, right: 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BlocBuilder<ModerationCubit, ModerationServerState>(
              builder: (context, state) {
                return FractionallySizedBox(
                  widthFactor: 0.8,
                  child: KyberFormInputField(
                    name: 'serverName',
                    initialValue: state.selected ? state.server?.name : null,
                    disabled: state.localControl,
                    validator: FormBuilderValidators.compose([
                      FormBuilderValidators.required(),
                      FormBuilderValidators.minLength(3),
                      FormBuilderValidators.maxLength(25),
                    ]),
                    placeholder: l10n.text('host.serverNamePlaceholder'),
                  ),
                );
              },
            ),
            const SizedBox(height: 10),
            if (widget.lanOnly) ...[
              Text(
                l10n.text('host.lanDedicatedHint'),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: FluentTheme.of(context).typography.caption?.copyWith(
                  color: Colors.white.withValues(alpha: .78),
                  height: 1.22,
                ),
              ),
              const SizedBox(height: 12),
            ] else
              const SizedBox(height: 30),
            BlocBuilder<ModerationCubit, ModerationServerState>(
              builder: (context, state) => LayoutBuilder(
                builder: (context, constraints) {
                  final primary = _buildPrimaryAction(context, state);
                  final secondary = _buildSecondaryAction(context, state);
                  if (widget.lanOnly) return primary;
                  if (constraints.maxWidth < 380) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Align(
                          alignment: Alignment.centerLeft,
                          child: primary,
                        ),
                        const SizedBox(height: 8),
                        SizedBox(height: 35, child: secondary),
                      ],
                    );
                  }

                  return Row(
                    children: [
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: primary,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      secondary,
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPrimaryAction(
    BuildContext context,
    ModerationServerState state,
  ) {
    final l10n = context.l10n;
    final status = _dedicatedHostService.state.status;
    if (_dedicatedHostService.needsCleanup) {
      return KyberButton(
        text: l10n.text('host.progress.cleanupOrphans'),
        onPressed: () async {
          try {
            await _dedicatedHostService.cleanupOrphans();
            NotificationService.info(
              message: l10n.text('host.progress.cleanupCompleted'),
            );
          } on Object catch (error) {
            NotificationService.error(
              message: FailureArea.stop.describe(error),
            );
          }
        },
      );
    }
    if (state.localControl) {
      return _LocalControlStatusChip(
        text: l10n.text('host.localControl.connected'),
      );
    }
    if (status == ExternalDedicatedHostStatus.running) {
      return _LocalControlStatusChip(
        text: l10n.text('host.localControl.connecting'),
        color: Colors.orange,
      );
    }
    if (status == ExternalDedicatedHostStatus.stopping) {
      return _LocalControlStatusChip(
        text: l10n.text('host.stoppingServer'),
        color: Colors.orange,
      );
    }

    return KyberButton(
      tone: KyberButtonTone.primary,
      text: _buttonText(context, state, status),
      onPressed: _starting || status == ExternalDedicatedHostStatus.starting
          ? null
          : () => _openStartDialog(context, state),
    );
  }

  Widget _buildSecondaryAction(
    BuildContext context,
    ModerationServerState state,
  ) {
    final l10n = context.l10n;
    if (state.localControl) {
      return _ControlPanelLabel(
        text: l10n.text('host.dedicatedControl.controlPanel'),
      );
    }

    return SizedBox(
      height: 35,
      width: widget.lanOnly ? 180 : 220,
      child: KyberTabBar(
        tabs: [
          Text(l10n.text('common.settings')),
          Text(l10n.text('common.info')),
        ],
        onChanged: widget.onPageChanged,
        selectedIndex: widget.selectedPage,
      ),
    );
  }

  String _buttonText(
    BuildContext context,
    ModerationServerState state,
    ExternalDedicatedHostStatus externalStatus,
  ) {
    final l10n = context.l10n;
    if (_starting || externalStatus == ExternalDedicatedHostStatus.starting) {
      return l10n.text('host.startingServer');
    }

    if (state.localControl) {
      return l10n.text('host.localControl.connected');
    }

    if (state.selected) {
      return l10n.text('host.updateServer');
    }

    if (widget.lanOnly &&
        externalStatus == ExternalDedicatedHostStatus.failed) {
      return l10n.text('host.retryDedicatedServer');
    }

    if (widget.lanOnly) {
      return l10n.text('host.startDedicatedServerShort');
    }

    return l10n.text('host.startServer');
  }

  Future<void> _openStartDialog(
    BuildContext context,
    ModerationServerState state,
  ) async {
    final externalStatus = _dedicatedHostService.state.status;
    final externalDedicatedLaunch = _usesExternalDedicatedLaunch();
    if (_starting ||
        externalStatus == ExternalDedicatedHostStatus.starting ||
        externalStatus == ExternalDedicatedHostStatus.stopping) {
      NotificationService.info(
        message: context.l10n.text('host.progress.alreadyRunning'),
      );
      return;
    }

    if (externalStatus == ExternalDedicatedHostStatus.running) {
      NotificationService.info(
        message: context.l10n.text('host.localControl.connecting'),
      );
      return;
    }

    if (state.localControl) {
      NotificationService.info(
        message: context.l10n.text('host.localControl.noUpdate'),
      );
      return;
    }

    setState(() => _starting = true);
    try {
      if (externalDedicatedLaunch) {
        final form = hostingForm.currentState;
        if (form == null || !form.saveAndValidate()) return;
        if (context.read<MapRotationCubit>().state.maps.isEmpty) {
          NotificationService.error(
            message: context.l10n.text('host.mapRotationRequired'),
          );
          return;
        }
      }
      if (externalDedicatedLaunch &&
          !await _ensureDedicatedHostConfigured(context)) {
        return;
      }
      if (!mounted || !context.mounted) {
        return;
      }

      await showKyberDialog<void>(
        context: context,
        barrierDismissible: false,
        dismissWithEsc: false,
        builder: (_) => HostStartProgressDialog(
          titleKey: externalDedicatedLaunch
              ? 'host.progress.dedicatedTitle'
              : 'host.progress.title',
          onStart: (progress) => _executeStart(context, state, progress),
          onConfigure: externalDedicatedLaunch
              ? () => _openDedicatedHostSetup(context)
              : null,
          needsCleanup: () => _dedicatedHostService.needsCleanup,
          onCleanup: externalDedicatedLaunch
              ? (progress) => sl
                    .get<ExternalDedicatedHostService>()
                    .cleanupOrphans(onProgress: progress)
              : null,
          onCancel: externalDedicatedLaunch
              ? _dedicatedHostService.cancelStart
              : null,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _starting = false);
      }
    }
  }

  bool _usesExternalDedicatedLaunch() {
    final form = hostingForm.currentState;
    final onlineMode = form?.instantValue['onlineMode'];
    if (onlineMode is bool) {
      return !onlineMode;
    }

    final initialOnlineMode = form?.initialValue['onlineMode'];
    return initialOnlineMode is bool && !initialOnlineMode;
  }

  Future<bool> _ensureDedicatedHostConfigured(BuildContext context) async {
    final service = sl.get<DedicatedHostUserConfigService>();
    if (await service.isLaunchConfigured()) {
      return true;
    }
    if (!context.mounted) {
      return false;
    }

    final detected = service.detectGamePath();
    if (detected != null) {
      service.gamePath = detected;
      if (await service.isLaunchConfigured()) return true;
      if (!context.mounted) return false;
    }
    final configured = await _openDedicatedHostSetup(context);
    if (configured) {
      return service.isLaunchConfigured();
    }

    if (context.mounted) {
      NotificationService.info(
        message: context.l10n.text('settings.dedicatedHost.required'),
      );
    }
    return false;
  }

  Future<bool> _openDedicatedHostSetup(BuildContext context) async {
    if (!context.mounted) {
      return false;
    }

    final configured = await showKyberDialog<bool>(
      context: context,
      builder: (_) => const DedicatedHostSetupDialog(),
    );
    if (configured != true) {
      return false;
    }

    return sl.get<DedicatedHostUserConfigService>().isLaunchConfigured();
  }

  Future<void> _executeStart(
    BuildContext context,
    ModerationServerState state,
    HostStartProgressSink progress,
  ) async {
    final l10n = context.l10n;
    final startService = ServerHostStartService();

    try {
      progress(
        HostStartProgressEvent(messageKey: 'host.progress.validateForm'),
      );
      final form = hostingForm.currentState;
      if (form == null) {
        _progressError(
          progress,
          message: l10n.text('host.progress.formUnavailable'),
        );
        NotificationService.error(
          message: l10n.text('host.progress.formUnavailable'),
        );
        return;
      }

      if (!form.saveAndValidate()) {
        final firstError = form.errors.entries.firstOrNull;
        final field = firstError?.key ?? 'form';
        final message =
            firstError?.value ?? l10n.text('host.progress.formInvalid');
        SettingsBoxHeader._logger.warning(
          'LAN_STAGE[host.ui.validate.failed] '
          'field=$field error=$message',
        );
        _progressError(
          progress,
          message: l10n.text(
            'host.progress.formInvalidWithField',
            params: {'field': field, 'message': message},
          ),
        );
        NotificationService.showNotification(
          title: field,
          message: message,
          severity: InfoBarSeverity.error,
        );
        return;
      }

      progress(
        HostStartProgressEvent(messageKey: 'host.progress.formValidated'),
      );

      final collection = context
          .read<HostCollectionCubit>()
          .state
          .selectedModCollection;
      final mapEntries = List.of(context.read<MapRotationCubit>().state.maps);
      progress(
        HostStartProgressEvent(
          messageKey: 'host.progress.rotationCollected',
          params: {'count': mapEntries.length},
        ),
      );

      final draft = HostStartDraft.fromForm(
        <String, Object?>{...form.initialValue, ...form.value},
        collection: collection,
        mapEntries: mapEntries,
      );

      if (state.selected) {
        await startService.updateExistingServer(
          serverId: state.id,
          draft: draft,
          onProgress: progress,
        );
        NotificationService.showNotification(
          message: l10n.text('host.serverUpdated'),
        );
        return;
      }

      startService.validateDraft(draft, onProgress: progress);
      if (draft.onlineMode) {
        progress(
          HostStartProgressEvent(messageKey: 'host.progress.uploadHashes'),
        );
        await ServerMapImageUploadService().uploadMissingHashes(
          context,
          collection: collection,
          entries: mapEntries,
        );
        progress(
          HostStartProgressEvent(messageKey: 'host.progress.uploadHashesDone'),
        );
        if (!mounted || !context.mounted) {
          return;
        }
      }

      await startService.startNewServer(
        context,
        draft,
        onProgress: progress,
        validate: false,
      );
      if (widget.lanOnly) {
        widget.onServerStarted?.call();
      }
    } on ExternalDedicatedHostCancelledException {
      SettingsBoxHeader._logger.info(
        'LAN_STAGE[host.ui.start.cancelled] action=return_to_idle',
      );
    } on HostStartRejectedException catch (e) {
      final message = e.messageKey == null
          ? FailureArea.host.describe(e)
          : l10n.text(e.messageKey!, params: e.params);
      _progressError(progress, message: message);
      NotificationService.error(message: message);
    } on GrpcError catch (e) {
      final message = FailureArea.host.describe(e);
      SettingsBoxHeader._logger.severe(
        'LAN_STAGE[host.ui.start.error.grpc] message=${e.message}',
      );
      _progressError(progress, message: message);
      NotificationService.error(message: message);
    } on Object catch (e, stack) {
      final reason = safeDiagnostic(e);
      SettingsBoxHeader._logger.severe(
        'LAN_STAGE[host.ui.start.error] error=$reason',
        null,
        stack,
      );
      final message = l10n.text(
        'host.failedToStartServer',
        params: {'message': reason},
      );
      _progressError(progress, message: message);
    }
  }

  void _progressError(
    HostStartProgressSink progress, {
    required String message,
  }) {
    progress(
      HostStartProgressEvent(
        message: message,
        status: HostStartProgressStatus.error,
      ),
    );
  }
}

class _LocalControlStatusChip extends StatelessWidget {
  const _LocalControlStatusChip({
    required this.text,
    this.color,
  });

  final String text;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final statusColor = color ?? Colors.green;
    return Container(
      height: 35,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: .32),
        border: Border.all(
          color: statusColor.withValues(alpha: .48),
          width: 2,
        ),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: statusColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            text,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: FluentTheme.of(context).typography.bodyStrong?.copyWith(
              color: statusColor,
            ),
          ),
        ],
      ),
    );
  }
}

class _ControlPanelLabel extends StatelessWidget {
  const _ControlPanelLabel({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 35,
      width: 220,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        border: Border.all(
          color: Colors.white.withValues(alpha: .42),
          width: 2,
        ),
        color: Colors.black.withValues(alpha: .28),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: FluentTheme.of(context).typography.bodyStrong,
      ),
    );
  }
}

extension _FirstOrNullEntry<K, V> on Iterable<MapEntry<K, V>> {
  MapEntry<K, V>? get firstOrNull {
    final iterator = this.iterator;
    if (!iterator.moveNext()) {
      return null;
    }

    return iterator.current;
  }
}
