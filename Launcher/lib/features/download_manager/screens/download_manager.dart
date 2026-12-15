import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:background_downloader/background_downloader.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' as mt;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/routing/app_router.dart';
import 'package:kyber_launcher/features/download_manager/models/download_state.dart';
import 'package:kyber_launcher/features/download_manager/providers/download_manager_cubit.dart';
import 'package:kyber_launcher/features/nexusmods/services/nexusmods_service.dart';
import 'package:kyber_launcher/features/settings/dialogs/chromium_download_dialog.dart';
import 'package:kyber_launcher/gen/assets.gen.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/buttons/custom_icon_button.dart';
import 'package:kyber_launcher/shared/ui/cards/kyber_container.dart';
import 'package:kyber_launcher/shared/ui/utils/background_blur.dart';
import 'package:kyber_launcher/shared/ui/utils/button_builder.dart';
import 'package:url_launcher/url_launcher_string.dart';

class DownloadManager extends StatefulWidget {
  const DownloadManager({super.key});

  @override
  State<DownloadManager> createState() => _DownloadManagerState();
}

class _DownloadManagerState extends State<DownloadManager> {
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const .all(10),
      child: Row(
        mainAxisAlignment: .center,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: 550,
              maxHeight: 900,
              maxWidth: 900,
            ),
            child: ClipRRect(
              borderRadius: .circular(kDefaultOuterBorderRadius),
              child: BackgroundBlur(
                child: Container(
                  alignment: .center,
                  decoration: BoxDecoration(
                    borderRadius: .circular(
                      kDefaultOuterBorderRadius,
                    ),
                    border: kDefaultAllBorder,
                  ),
                  child: ClipRRect(
                    borderRadius: .circular(
                      kDefaultOuterBorderRadius - 2,
                    ),
                    child: BlocBuilder<DownloadCubit, DownloadState>(
                      builder: (context, state) {
                        final tasks = state is DownloadLoaded
                            ? state.tasks
                            : <TaskRecord>[];
                        final progressUpdate = state is DownloadLoaded
                            ? state.progressUpdate
                            : null;
                        final currentDownload = state is DownloadLoaded
                            ? state.currentDownload
                            : null;

                        final activeTasks = tasks
                            .where(
                              (e) =>
                                  e.status.isNotFinalState &&
                                  e.status != .paused,
                            )
                            .toList();

                        final pausedTasks = tasks
                            .where((e) => e.status == .paused)
                            .toList();

                        return Column(
                          crossAxisAlignment: .stretch,
                          children: [
                            const _DownloadManagerHeader(),
                            const CardSection(),
                            Expanded(
                              child: Column(
                                children: [
                                  if (activeTasks.isEmpty &&
                                      pausedTasks.isEmpty)
                                    Expanded(
                                      child: Center(
                                        child: KyberEntrance(
                                          child: Column(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(
                                                FluentIcons.download,
                                                size: 28,
                                                color: kWhiteColor1,
                                              ),
                                              const SizedBox(height: 12),
                                              Text(
                                                context.l10n.text(
                                                  'motion.noDownloads',
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  if (activeTasks.isNotEmpty)
                                    _ActiveDownloadsList(
                                      tasks: activeTasks,
                                      progressUpdate: progressUpdate,
                                    ),
                                  if (pausedTasks.isNotEmpty)
                                    _PausedDownloadsSection(tasks: pausedTasks),
                                ],
                              ),
                            ),
                            if (currentDownload != null)
                              _CurrentDownloadFooter(
                                currentDownload: currentDownload,
                                progressUpdate: progressUpdate,
                                tasks: tasks,
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _DownloadManagerHeader extends StatelessWidget {
  const _DownloadManagerHeader();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.all(15),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: .start,
              children: [
                if (l10n.locale.languageCode != 'zh')
                  Text(
                    l10n.text('common.downloadManager'),
                    style: const TextStyle(
                      fontFamily: FontFamily.aurebesh,
                      fontSize: 14,
                      color: kWhiteColor1,
                      height: 1,
                    ),
                  ),
                Text(
                  l10n.text('common.downloadManager'),
                  style: const TextStyle(
                    fontFamily: FontFamily.battlefrontUI,
                    fontSize: 24,
                    height: 1,
                  ),
                ),
              ],
            ),
          ),
          KyberIconButton(
            iconData: FluentIcons.cancel,
            onPressed: router.pop,
          ),
        ],
      ),
    );
  }
}

class _ActiveDownloadsList extends StatelessWidget {
  const _ActiveDownloadsList({
    required this.tasks,
    required this.progressUpdate,
  });

  final List<TaskRecord> tasks;
  final TaskProgressUpdate? progressUpdate;

  @override
  Widget build(BuildContext context) {
    return Flexible(
      child: ListView.separated(
        separatorBuilder: (context, index) => const CardSection(),
        itemCount: tasks.length + 1,
        itemBuilder: (context, index) {
          if (index >= tasks.length) {
            return const SizedBox.shrink();
          }
          final task = tasks[index];
          return _DownloadTaskItem(
            task: task,
            progressUpdate:
                task.status == TaskStatus.running &&
                    task.taskId == progressUpdate?.task.taskId
                ? progressUpdate
                : null,
          );
        },
      ),
    );
  }
}

class _PausedDownloadsSection extends StatelessWidget {
  const _PausedDownloadsSection({required this.tasks});

  final List<TaskRecord> tasks;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: .start,
      children: [
        Padding(
          padding: .symmetric(horizontal: 15, vertical: 10),
          child: Text(
            context.l10n.text('downloadManager.pausedDownloads'),
            style: const TextStyle(
              fontFamily: FontFamily.battlefrontUI,
              fontSize: 20,
              color: kWhiteColor,
            ),
            textAlign: .left,
          ),
        ),
        const CardSection(),
        Flexible(
          child: ListView.separated(
            separatorBuilder: (context, index) => const CardSection(),
            itemCount: tasks.length + 1,
            itemBuilder: (context, index) {
              if (index >= tasks.length) {
                return const SizedBox.shrink();
              }
              final task = tasks[index];
              return _DownloadTaskItem(task: task, isPaused: true);
            },
          ),
        ),
      ],
    );
  }
}

class _DownloadTaskItem extends StatelessWidget {
  const _DownloadTaskItem({
    required this.task,
    this.progressUpdate,
    this.isPaused = false,
  });

  final TaskRecord task;
  final TaskProgressUpdate? progressUpdate;
  final bool isPaused;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 45,
      child: ButtonBuilder(
        builder: (context, hovered) {
          return Row(
            children: [
              _buildLeadingIcon(),
              const VCardSection(),
              Expanded(child: _buildTaskInfo()),
              if (task.status.isNotFinalState) ...[
                const VCardSection(),
                _buildCancelButton(),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildLeadingIcon() {
    if (isPaused || task.status == .paused) {
      return SizedBox(
        width: 50,
        height: 45,
        child: CustomIconButton(
          iconData: FluentIcons.play,
          padding: const EdgeInsets.all(13),
          onPressed: () async {
            await FileDownloader().resume(task.task as DownloadTask);
          },
        ),
      );
    }

    if (task.status == .running) {
      return SizedBox(
        width: 50,
        height: 45,
        child: Icon(
          FluentIcons.download,
          color: kActiveColor,
          size: 25,
        ),
      );
    }

    return const SizedBox(
      width: 50,
      height: 45,
      child: Icon(
        mt.Icons.timelapse,
        color: kWhiteColor,
        size: 25,
      ),
    );
  }

  Widget _buildTaskInfo() {
    return Stack(
      children: [
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.only(left: 15),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  task.task.displayName,
                  style: const TextStyle(
                    fontFamily: FontFamily.battlefrontUI,
                    fontSize: 18,
                    height: 1,
                    color: kWhiteColor,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (task.status == TaskStatus.running && progressUpdate != null)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: KyberProgressTrack(
              value: progressUpdate!.progress < 0
                  ? null
                  : progressUpdate!.progress,
            ),
          ),
      ],
    );
  }

  Widget _buildCancelButton() {
    return SizedBox(
      width: 50,
      height: 45,
      child: CustomIconButton(
        iconData: FluentIcons.cancel,
        onPressed: () async {
          await FileDownloader().cancelTaskWithId(task.taskId);
        },
      ),
    );
  }
}

class _CurrentDownloadFooter extends StatelessWidget {
  const _CurrentDownloadFooter({
    required this.currentDownload,
    required this.progressUpdate,
    required this.tasks,
  });

  final TaskRecord? currentDownload;
  final TaskProgressUpdate? progressUpdate;
  final List<TaskRecord> tasks;

  bool get _shouldShowPremiumBanner {
    if (currentDownload == null) return false;

    final isNexusDownload =
        currentDownload!.task.url.contains('nexusmods') ||
        currentDownload!.task.url.contains('nexus-cdn');
    if (!isNexusDownload) return false;

    final isPremium = sl.get<NexusModsService>().nexusUser?.isPremium ?? true;

    return isNexusDownload && !isPremium;
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        if (_shouldShowPremiumBanner) const _NexusPremiumBanner(),
        const CardSection(),
        _buildProgressSection(),
      ],
    );
  }

  Widget _buildProgressSection() {
    return Container(
      alignment: Alignment.center,
      height: 85,
      child: Padding(
        padding: const EdgeInsets.all(15),
        child: Row(
          children: [
            _PauseResumeButton(
              currentDownload: currentDownload,
              tasks: tasks,
            ),
            const SizedBox(width: 15),
            Expanded(
              child: _DownloadProgressIndicator(
                currentDownload: currentDownload,
                progressUpdate: progressUpdate,
                tasks: tasks,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NexusPremiumBanner extends StatelessWidget {
  const _NexusPremiumBanner();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        padding: const EdgeInsets.all(15),
        child: RichText(
          text: TextSpan(
            children: [
              TextSpan(
                text: context.l10n.text(
                  'downloadManager.premiumBannerPrefix',
                ),
                style: const TextStyle(
                  color: kGrayColor,
                  fontFamily: FontFamily.battlefrontUI,
                  fontSize: 16,
                ),
              ),
              TextSpan(
                text: 'NEXUS MODS PREMIUM',
                style: TextStyle(
                  color: kActiveColor,
                  fontFamily: FontFamily.battlefrontUI,
                  fontSize: 16,
                ),
                recognizer: TapGestureRecognizer()
                  ..onTap = () => launchUrlString(
                    'https://users.nexusmods.com/account/billing/premium',
                  ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PauseResumeButton extends StatelessWidget {
  const _PauseResumeButton({
    required this.currentDownload,
    required this.tasks,
  });

  final TaskRecord? currentDownload;
  final List<TaskRecord> tasks;

  Future<void> _onPressed() async {
    if (currentDownload != null) {
      await FileDownloader().pause(currentDownload!.task as DownloadTask);
    } else {
      final pausedTask = tasks.firstWhere(
        (e) => e.status == TaskStatus.paused,
      );
      await FileDownloader().resume(pausedTask.task as DownloadTask);
    }
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 55,
      child: ClipRRect(
        borderRadius: .circular(100),
        child: ButtonBuilder(
          onClick: _onPressed,
          builder: (context, hovered) {
            return Stack(
              children: [
                Positioned.fill(
                  child: Assets.icons.kblPauseCircle.svg(),
                ),
                Positioned.fill(
                  child: Container(
                    margin: const .all(10),
                    decoration: BoxDecoration(
                      borderRadius: .circular(100),
                      border: .all(
                        color: hovered ? kActiveColor : kWhiteColor,
                        width: 2,
                      ),
                    ),
                    child: Center(
                      child: Icon(
                        currentDownload != null
                            ? mt.Icons.pause
                            : mt.Icons.play_arrow,
                        size: 18,
                        color: hovered ? kActiveColor : kWhiteColor,
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _DownloadProgressIndicator extends StatelessWidget {
  const _DownloadProgressIndicator({
    required this.currentDownload,
    required this.progressUpdate,
    required this.tasks,
  });

  final TaskRecord? currentDownload;
  final TaskProgressUpdate? progressUpdate;
  final List<TaskRecord> tasks;

  @override
  Widget build(BuildContext context) {
    final download =
        currentDownload ??
        tasks.firstWhere(
          (e) =>
              e.status == TaskStatus.paused || e.status == TaskStatus.enqueued,
        );
    final update = progressUpdate?.task.taskId == download.taskId
        ? progressUpdate
        : null;
    final size = update?.expectedFileSize ?? download.expectedFileSize;
    final raw = update?.progress ?? download.progress;
    final fraction = raw.isFinite && raw >= 0 ? raw.clamp(0.0, 1.0) : null;
    final speed = update?.networkSpeed ?? 0;
    return Row(
      children: [
        const Icon(FluentIcons.download, size: 17),
        const SizedBox(width: 12),
        Expanded(flex: 3, child: KyberProgressTrack(value: fraction)),
        const SizedBox(width: 14),
        Flexible(
          flex: 2,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              [
                if (size > 0 && fraction != null)
                  '${formatBytes((size * fraction).round(), 1)} / ${formatBytes(size, 1)}',
                if (speed.isFinite && speed > 0)
                  '${formatBytes((speed * 1000000).round(), 1)}/s',
                if (fraction != null) '${(100 * fraction).floor()}%',
              ].join('   '),
              style: TextStyle(
                color: kActiveColor,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
