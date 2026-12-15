import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/features/server_host/models/host_start_progress_event.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:kyber_launcher/shared/ui/dialog/kyber_dialog.dart';

class HostStartProgressDialog extends StatefulWidget {
  const HostStartProgressDialog({
    required this.titleKey,
    required this.onStart,
    this.onConfigure,
    this.onCleanup,
    this.needsCleanup,
    this.onCancel,
    super.key,
  });

  final String titleKey;
  final Future<void> Function(HostStartProgressSink progress) onStart;
  final Future<bool> Function()? onConfigure;
  final Future<void> Function(HostStartProgressSink progress)? onCleanup;
  final Future<void> Function()? onCancel;
  final bool Function()? needsCleanup;

  @override
  State<HostStartProgressDialog> createState() =>
      _HostStartProgressDialogState();
}

class _HostStartProgressDialogState extends State<HostStartProgressDialog> {
  final List<HostStartProgressEvent> _events = [];
  final ScrollController _scrollController = ScrollController();
  bool _details = false;
  bool _running = true;
  bool _configuring = false;
  bool _cleaning = false;
  bool _cancelling = false;
  bool _cleaned = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _run({bool retry = false}) async {
    setState(() {
      _running = true;
      if (retry) {
        _details = false;
        _cleaned = false;
        _events.clear();
      }
    });

    _add(
      HostStartProgressEvent(
        messageKey: retry
            ? 'host.progress.retrying'
            : 'host.progress.dialogOpened',
      ),
    );

    try {
      await widget.onStart(_add);
      if (!_cancelling && !_hasTerminalEvent) {
        _add(
          HostStartProgressEvent(
            messageKey: 'host.progress.completed',
            status: HostStartProgressStatus.success,
          ),
        );
      }
    } on Object catch (e) {
      if (!_cancelling && !_hasTerminalEvent) {
        _add(
          HostStartProgressEvent(
            messageKey: 'host.progress.failedWithMessage',
            params: {'message': e},
            status: HostStartProgressStatus.error,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _running = false);
      }
    }
  }

  bool get _hasTerminalEvent => _events.any(
    (event) =>
        event.status == HostStartProgressStatus.success ||
        event.status == HostStartProgressStatus.error,
  );

  void _add(HostStartProgressEvent event) {
    if (!mounted || _cancelling) {
      return;
    }

    final shouldFollow =
        !_scrollController.hasClients ||
        _scrollController.position.maxScrollExtent -
                _scrollController.position.pixels <
            48;
    setState(() {
      _events.add(event);
      if (_events.length > 180) _events.removeAt(0);
    });
    if (shouldFollow) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollController.hasClients) {
          return;
        }
        unawaited(
          _scrollController.animateTo(
            _scrollController.position.maxScrollExtent,
            duration: const Duration(milliseconds: 120),
            curve: Curves.easeOut,
          ),
        );
      });
    }
  }

  Future<void> _changeConfiguration() async {
    final onConfigure = widget.onConfigure;
    if (onConfigure == null || _running || _configuring) {
      return;
    }

    setState(() => _configuring = true);
    try {
      final changed = await onConfigure();
      _add(
        HostStartProgressEvent(
          messageKey: changed
              ? 'host.progress.configurationUpdated'
              : 'host.progress.configurationCancelled',
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _configuring = false);
      }
    }
  }

  Future<void> _cleanupOrphans() async {
    final onCleanup = widget.onCleanup;
    if (onCleanup == null || _running || _cleaning) {
      return;
    }

    setState(() => _cleaning = true);
    _add(
      HostStartProgressEvent(
        messageKey: 'host.progress.cleanupStarted',
      ),
    );
    try {
      await onCleanup(_add);
      _cleaned = true;
      _add(
        HostStartProgressEvent(
          messageKey: 'host.progress.cleanupCompleted',
          status: HostStartProgressStatus.success,
        ),
      );
    } on Object catch (e) {
      _add(
        HostStartProgressEvent(
          messageKey: 'host.progress.cleanupFailedWithMessage',
          params: {'message': e},
          status: HostStartProgressStatus.error,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _cleaning = false);
      }
    }
  }

  Future<void> _cancel() async {
    final onCancel = widget.onCancel;
    if (onCancel == null || !_running || _cancelling) {
      return;
    }

    setState(() => _cancelling = true);
    try {
      await onCancel();
      if (mounted) Navigator.of(context).pop();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _cancelling = false);
      _add(
        HostStartProgressEvent(
          messageKey: 'host.progress.cleanupFailedWithMessage',
          params: {'message': error},
          status: HostStartProgressStatus.error,
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _cancelling = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final failed = _events.any(
      (event) => event.status == HostStartProgressStatus.error,
    );
    final completed =
        !failed &&
        _events.any(
          (event) => event.status == HostStartProgressStatus.success,
        );

    final problems = _events
        .where((e) => e.status == HostStartProgressStatus.error)
        .map((e) => e.resolve(context))
        .join('\n')
        .toLowerCase();
    final hint = widget.needsCleanup?.call() == true
        ? 'failure.stop'
        : hostFailureHint(problems);
    return KyberContentDialog(
      decorativeTitle: false,
      title: KyberStatusText(
        l10n.text(
          failed
              ? 'room.failed'
              : completed
              ? 'room.ready'
              : widget.titleKey,
        ),
      ),
      constraints: BoxConstraints(
        maxWidth: 600,
        maxHeight: _details ? 510 : 305,
      ),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (failed)
            Text(l10n.text(_cleaned ? 'host.progress.cleanupCompleted' : hint))
          else if (completed)
            Text(l10n.text('room.next'))
          else ...[
            Text(
              l10n.text(_cancelling ? 'host.progress.cancelling' : 'room.wait'),
            ),
            const SizedBox(height: 14),
            const KyberProgressTrack(),
          ],
          const SizedBox(height: 12),
          HyperlinkButton(
            onPressed: () => setState(() => _details = !_details),
            child: Text(l10n.text(_details ? 'room.hide' : 'room.details')),
          ),
          if (_details)
            Expanded(
              child: KyberEntrance(
                offset: const Offset(0, -8),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: .34),
                    border: Border.all(
                      color: Colors.white.withValues(alpha: .14),
                    ),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: ListView.builder(
                    controller: _scrollController,
                    itemCount: _events.length,
                    itemBuilder: (context, index) {
                      return _ProgressEventRow(event: _events[index]);
                    },
                  ),
                ),
              ),
            ),
        ],
      ),
      actions: _buildActions(
        context,
        completed: completed,
        failed: failed,
        hint: hint,
      ),
    );
  }

  List<Widget> _buildActions(
    BuildContext context, {
    required bool completed,
    required bool failed,
    required String hint,
  }) {
    final l10n = context.l10n;
    if (_running && widget.onCancel != null) {
      return [
        KyberButton(
          text: _cancelling
              ? l10n.text('host.progress.cancelling')
              : l10n.text('common.cancel'),
          onPressed: _cancelling ? null : _cancel,
        ),
      ];
    }

    if (failed && !_running) {
      return [
        if (widget.onConfigure != null &&
            const {
              'failure.gamePath',
              'failure.permission',
              'room.account',
            }.contains(hint))
          KyberButton(
            text: l10n.text('host.progress.changeDedicatedConfig'),
            onPressed: _configuring || _cleaning ? null : _changeConfiguration,
          ),
        if (widget.onCleanup != null && widget.needsCleanup?.call() == true)
          KyberButton(
            text: l10n.text('host.progress.cleanupOrphans'),
            onPressed: _configuring || _cleaning ? null : _cleanupOrphans,
          ),
        if (widget.needsCleanup?.call() != true)
          KyberButton(
            tone: KyberButtonTone.primary,
            text: l10n.text('host.progress.retry'),
            onPressed: _configuring || _cleaning
                ? null
                : () => _run(retry: true),
          ),
        KyberButton(
          text: l10n.text('common.close'),
          onPressed: _configuring || _cleaning
              ? null
              : () => Navigator.of(context).pop(),
        ),
      ];
    }

    return [
      KyberButton(
        text: l10n.text(_actionTextKey(completed: completed)),
        onPressed: _running ? null : () => Navigator.of(context).pop(),
      ),
    ];
  }

  String _actionTextKey({required bool completed}) {
    if (_running) {
      return 'host.progress.running';
    }

    if (completed) {
      return 'host.progress.viewControlPanel';
    }

    return 'common.close';
  }
}

class _ProgressEventRow extends StatelessWidget {
  const _ProgressEventRow({required this.event});

  final HostStartProgressEvent event;

  @override
  Widget build(BuildContext context) {
    final color = switch (event.status) {
      HostStartProgressStatus.running => Colors.white.withValues(alpha: .82),
      HostStartProgressStatus.success => Colors.green,
      HostStartProgressStatus.error => Colors.red,
    };

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 70,
            child: Text(
              _formatTime(event.timestamp),
              style: FluentTheme.of(context).typography.caption?.copyWith(
                color: Colors.white.withValues(alpha: .48),
              ),
            ),
          ),
          Expanded(
            child: Text(
              event.resolve(context),
              style: FluentTheme.of(context).typography.body?.copyWith(
                color: color,
                height: 1.24,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _formatTime(DateTime value) {
    return [
      value.hour,
      value.minute,
      value.second,
    ].map((part) => part.toString().padLeft(2, '0')).join(':');
  }
}
