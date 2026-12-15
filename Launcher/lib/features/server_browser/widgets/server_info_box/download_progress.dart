import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/features/download_manager/models/download_state.dart';
import 'package:kyber_launcher/features/download_manager/providers/download_manager_cubit.dart';
import 'package:kyber_launcher/features/settings/dialogs/chromium_download_dialog.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:kyber_launcher/shared/ui/ui.dart';

class ServerDownloadProgress extends StatefulWidget {
  const ServerDownloadProgress({super.key});

  @override
  State<ServerDownloadProgress> createState() => _ServerDownloadProgressState();
}

class _ServerDownloadProgressState extends State<ServerDownloadProgress> {
  @override
  void dispose() {
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<DownloadCubit, DownloadState>(
      builder: (context, state) {
        final progressUpdate = state is DownloadLoaded
            ? state.progressUpdate
            : null;
        final progress = ((progressUpdate?.progress ?? 0) * 100).toInt();

        return RepaintBoundary(
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: ShaderMask(
                  shaderCallback: (Rect bounds) {
                    return LinearGradient(
                      colors: <Color>[
                        kActiveColor,
                        Colors.transparent,
                      ],
                      stops: <double>[
                        progress / 100,
                        progress / 100,
                      ],
                    ).createShader(bounds);
                  },
                  blendMode: BlendMode.srcIn,
                  child: BackgroundBlur(
                    child: Container(
                      color: Colors.black,
                      height: 30,
                    ),
                  ),
                ),
              ),
              Positioned(
                child: ShaderMask(
                  shaderCallback: (Rect bounds) {
                    return LinearGradient(
                      colors: <Color>[
                        Colors.black,
                        kActiveColor,
                      ],
                      stops: <double>[
                        progress / 100,
                        progress / 100,
                      ],
                    ).createShader(bounds);
                  },
                  blendMode: BlendMode.srcIn,
                  child: Container(
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    alignment: Alignment.center,
                    child: Text(
                      context.l10n
                          .text(
                            'serverBrowser.downloadingServerMods',
                            params: {
                              'speed': formatBytes(
                                ((progressUpdate?.networkSpeed ?? 0) *
                                        1024 *
                                        1024)
                                    .toInt(),
                                1,
                              ),
                              'progress': progress.toString(),
                            },
                          )
                          .toUpperCase(),
                      style: const TextStyle(
                        fontFamily: FontFamily.battlefrontUI,
                        color: Colors.white,
                        fontSize: 15,
                        height: 1,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
