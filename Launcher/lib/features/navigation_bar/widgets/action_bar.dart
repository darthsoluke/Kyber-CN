import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_browser_cubit.dart';
import 'package:kyber_launcher/features/launcher_mode/providers/launcher_mode_cubit.dart';
import 'package:kyber_launcher/features/download_manager/models/download_state.dart';
import 'package:kyber_launcher/features/download_manager/providers/download_manager_cubit.dart';
import 'package:kyber_launcher/features/kyber/providers/kyber_status_cubit.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:go_router/go_router.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/features/maxima/widgets/maxima_navigation_bar_widget.dart';
import 'package:kyber_launcher/features/navigation_bar/widgets/window_buttons.dart';

class ActionBar extends StatelessWidget {
  const ActionBar({super.key});

  @override
  Widget build(BuildContext context) {
    final direct = context.watch<LauncherModeCubit>().state.isDedicatedOnly;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _Action(
          icon: FluentIcons.switch_widget,
          label: context.l10n.text('mode.switch'),
          onTap: () {
            context.read<ServerBrowserCubit>().cancelJoin();
            context.go('/mode');
          },
        ),
        if (direct) ...[
          if (context.select(
            (KyberStatusCubit c) => c.state is KyberStatusPlaying,
          ))
            _Action(
              icon: FluentIcons.game,
              label: context.l10n.text('maxima.ingamePanel'),
              onTap: () {
                if (GoRouterState.of(context).uri.path != '/ingame')
                  context.push('/ingame');
              },
            ),
          BlocSelector<DownloadCubit, DownloadState, int>(
            selector: (s) => s is DownloadLoaded
                ? s.activeTasks.length + s.pausedTasks.length
                : 0,
            builder: (context, count) => _Action(
              icon: FluentIcons.download,
              label: context.l10n.text('common.downloadManager'),
              count: count,
              onTap: () {
                if (GoRouterState.of(context).uri.path != '/downloads/overview')
                  context.push('/downloads/overview');
              },
            ),
          ),
        ] else
          const RepaintBoundary(child: MaximaNavigationBarWidget()),
        const WindowButtons(),
      ],
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({
    required this.label,
    required this.icon,
    required this.onTap,
    this.count = 0,
  });
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final int count;
  @override
  Widget build(BuildContext context) => Tooltip(
    message: label,
    child: HoverButton(
      onPressed: onTap,
      builder: (_, state) {
        final active = state.isHovered || state.isFocused;
        return AnimatedContainer(
          duration: KyberMotion.time(context, KyberMotion.response),
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          color: active
              ? kActiveColor.withValues(alpha: .14)
              : Colors.transparent,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: active ? kActiveColor : kWhiteColor),
              if (MediaQuery.sizeOf(context).width >= 900) ...[
                const SizedBox(width: 7),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13,
                    color: active ? kActiveColor : kWhiteColor,
                  ),
                ),
              ],
              AnimatedSwitcher(
                duration: KyberMotion.time(context, KyberMotion.response),
                child: count == 0
                    ? const SizedBox.shrink()
                    : Padding(
                        key: ValueKey(count),
                        padding: const EdgeInsets.only(left: 7),
                        child: Text(
                          '$count',
                          style: TextStyle(
                            color: kActiveColor,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    ),
  );
}
