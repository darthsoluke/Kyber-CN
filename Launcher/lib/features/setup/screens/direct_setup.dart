import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:fluent_ui/fluent_ui.dart' hide TitleBar;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/services/app_settings.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/navigation_bar/providers/status_cubit.dart';
import 'package:kyber_launcher/features/navigation_bar/widgets/title_bar.dart';
import 'package:kyber_launcher/features/navigation_bar/widgets/window_buttons.dart';
import 'package:kyber_launcher/features/server_host/services/dedicated_host_user_config_service.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
import 'package:path/path.dart' as p;

class DirectSetup extends StatefulWidget {
  const DirectSetup({super.key});
  @override
  State<DirectSetup> createState() => _DirectSetupState();
}

class _DirectSetupState extends State<DirectSetup> {
  final config = sl.get<DedicatedHostUserConfigService>();
  late String game = config.detectGamePath() ?? '';
  String mods = Preferences.general.modsPath.isEmpty
      ? FileHelper.getModsDirectory().path
      : Preferences.general.modsPath;
  bool saving = false;
  bool failed = false;

  Future<void> _start() async {
    setState(() {
      saving = true;
      failed = false;
    });
    try {
      await Directory(mods).create(recursive: true);
      await sl.isReady<ModService>();
      if (!mounted) return;
      config.gamePath = game;
      await ModService.setBasePath(mods);
      if (!mounted) return;
      Preferences.general.setup = true;
      context.read<StatusCubit>().setInitialized(true);
    } on Object {
      if (mounted)
        setState(() {
          saving = false;
          failed = true;
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.l10n.text;
    final gameReady =
        p.basename(game).toLowerCase() == 'starwarsbattlefrontii.exe' &&
        File(game).existsSync();
    final modsReady = mods.isNotEmpty && mods.codeUnits.every((c) => c < 128);
    Widget location(
      String label,
      String value,
      bool ready,
      VoidCallback pick,
    ) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Row(
        children: [
          Icon(
            ready ? FluentIcons.check_mark : FluentIcons.folder_open,
            size: 20,
            color: ready ? const Color(0xff7cdec5) : kActiveColor,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 5),
                Text(value, style: const TextStyle(color: kInactiveColor)),
              ],
            ),
          ),
          const SizedBox(width: 12),
          KyberButton(
            text: t('common.select'),
            onPressed: saving ? null : pick,
          ),
        ],
      ),
    );
    return Column(
      children: [
        const SizedBox(
          height: 34,
          child: Row(
            children: [
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: 16),
                  child: TitleBar(),
                ),
              ),
              WindowButtons(),
            ],
          ),
        ),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 650),
                child: KyberEntrance(
                  child: Container(
                    padding: const EdgeInsets.all(30),
                    decoration: BoxDecoration(
                      color: const Color(0xe60a1119),
                      border: kDefaultAllBorder,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          t('motion.setup'),
                          style: const TextStyle(
                            fontSize: 27,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 14),
                        location(
                          'STAR WARS Battlefront II',
                          gameReady ? game : t('motion.exe'),
                          gameReady,
                          () async {
                            final selection = await openFile(
                              acceptedTypeGroups: const [
                                XTypeGroup(
                                  label: 'Battlefront II',
                                  extensions: ['exe'],
                                ),
                              ],
                            );
                            if (mounted && selection != null)
                              setState(() => game = selection.path);
                          },
                        ),
                        const Divider(),
                        location(
                          t('motion.directory'),
                          modsReady ? mods : t('motion.ascii'),
                          modsReady,
                          () async {
                            final path = await getDirectoryPath();
                            if (mounted && path != null)
                              setState(() => mods = path);
                          },
                        ),
                        const SizedBox(height: 18),
                        if (saving) const KyberProgressTrack(),
                        if (failed) Text(t('motion.dirError')),
                        const SizedBox(height: 12),
                        KyberButton.highlight(
                          text: t('common.continue'),
                          onPressed: saving || !modsReady || !gameReady
                              ? null
                              : _start,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
