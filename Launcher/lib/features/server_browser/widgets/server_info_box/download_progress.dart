import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/features/server_browser/providers/server_browser_cubit.dart';

class ServerDownloadProgress extends StatelessWidget {
  const ServerDownloadProgress({super.key});
  @override
  Widget build(BuildContext context) =>
      BlocSelector<ServerBrowserCubit, ServerBrowserState, JoinProgress?>(
        selector: (state) => state.progress,
        builder: (context, p) {
          final t = context.l10n.text;
          return AnimatedSize(
            alignment: Alignment.topCenter,
            curve: KyberMotion.settle,
            duration: KyberMotion.time(context, KyberMotion.panel),
            child: p == null
                ? const SizedBox.shrink()
                : KyberEntrance(
                    offset: const Offset(0, -6),
                    child: Container(
                      color: const Color(0xee111a21),
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      margin: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                      height: 48,
                      child: Row(
                        children: [
                          Icon(FluentIcons.sync, size: 16, color: kActiveColor),
                          const SizedBox(width: 10),
                          Flexible(child: KyberStatusText(t(p.stage))),
                          const SizedBox(width: 12),
                          Expanded(
                            child: KyberProgressTrack(
                              key: ValueKey(p.stage),
                              value: p.total > 0 ? p.done / p.total : null,
                            ),
                          ),
                          const SizedBox(width: 14),
                          if (p.total > 0 || p.stage == 'motion.remaining')
                            Text(
                              p.total > 0
                                  ? '${p.done} / ${p.total}'
                                  : '${p.done}',
                              style: const TextStyle(
                                color: kWhiteColor,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          const SizedBox(width: 12),
                          HyperlinkButton(
                            onPressed: context
                                .read<ServerBrowserCubit>()
                                .cancelJoin,
                            child: Text(t('motion.cancelJoin')),
                          ),
                        ],
                      ),
                    ),
                  ),
          );
        },
      );
}
