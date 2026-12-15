import 'package:kyber_launcher/core/services/user_failure.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber/kyber.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/services/notification_service.dart';
import 'package:kyber_launcher/features/server_moderation/providers/moderation_cubit.dart';
import 'package:kyber_launcher/gen/assets.gen.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';

class ModerationBanDialog extends StatefulWidget {
  const ModerationBanDialog({required this.player, super.key});

  final ServerPlayer player;

  @override
  State<ModerationBanDialog> createState() => _ModerationBanDialogState();
}

class _ModerationBanDialogState extends State<ModerationBanDialog> {
  String? reason;
  bool submitting = false;
  int selectedDurationIndex = 0;
  final Map<String, Duration> _durations = {
    '1 Day': const Duration(days: 1),
    '1 Week': const Duration(days: 7),
    '2 Weeks': const Duration(days: 14),
    '1 Month': const Duration(days: 30),
    '1 Year': const Duration(days: 365),
    'Permanent': Duration.zero,
  };

  @override
  Widget build(BuildContext context) {
    final t = context.l10n.text;
    return KyberContentDialog(
      title: Text(t('moderation.ban')),
      constraints: const BoxConstraints(
        maxWidth: 800,
        maxHeight: 600,
      ),
      content: Column(
        children: [
          Text(widget.player.name),
          const SizedBox(height: 20),
          Text(t('moderation.reason')),
          const SizedBox(height: 5),
          SizedBox(
            width: 700,
            child: KyberInput(
              placeholder: t('moderation.reason'),
              onChanged: (value) => reason = value,
            ),
          ),
          const SizedBox(height: 20),
          Text(t('moderation.duration')),
          const SizedBox(height: 5),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: KyberSegmentedControl<Duration>(
              selectedIndex: selectedDurationIndex,
              items: _durations.entries
                  .map(
                    (e) => KyberSegmentedControlItem(
                      title: e.value == Duration.zero
                          ? t('moderation.forever')
                          : t(
                              'moderation.days',
                              params: {'days': e.value.inDays},
                            ),
                      value: e.value,
                    ),
                  )
                  .toList(),
              onSelected: (index) =>
                  setState(() => selectedDurationIndex = index),
            ),
          ),
        ],
      ),
      actions: [
        KyberButton(
          icon: Assets.icons.kblBan.svg(
            height: 20,
            color: kWhiteColor,
          ),
          onPressed: submitting
              ? null
              : () async {
                  final cubit = context.read<ModerationCubit>();
                  setState(() => submitting = true);
                  try {
                    await cubit.banPlayer(
                      id: widget.player.id,
                      duration: _durations.values.elementAt(
                        selectedDurationIndex,
                      ),
                      reason: reason ?? '',
                    );
                    if (!cubit.state.localControl)
                      await cubit.loadPunishments();
                  } on Object catch (error) {
                    if (mounted) {
                      setState(() => submitting = false);
                      NotificationService.error(
                        message: FailureArea.control.describe(error),
                      );
                    }
                    return;
                  }
                  if (!context.mounted) return;
                  Navigator.of(context).pop();
                  NotificationService.info(message: t('moderation.banned'));
                },
          text: t('moderation.ban'),
        ),
        KyberButton(
          onPressed: () => Navigator.of(context).pop(),
          text: t('common.cancel'),
        ),
      ],
    );
  }
}
