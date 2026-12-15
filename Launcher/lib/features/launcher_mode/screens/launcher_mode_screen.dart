import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/features/launcher_mode/providers/launcher_mode_cubit.dart';
import 'package:kyber_launcher/gen/assets.gen.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';

class LauncherModeScreen extends StatelessWidget {
  const LauncherModeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final maps = Assets.images.maps;
    final actions = [
      (
        title: 'start.join',
        icon: Icons.radar,
        route: '/home',
        image: maps.levelsMPHoth01Hoth01,
      ),
      (
        title: 'start.host',
        icon: Icons.dns_outlined,
        route: '/server_host?mode=dedicated',
        image: maps.s51LevelsMPGeonosis01Geonosis01,
      ),
      (
        title: 'nav.mods',
        icon: Icons.layers_outlined,
        route: '/mods',
        image: maps.levelsMPKashyyyk01Kashyyyk01,
      ),
    ];
    return SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1040),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text.rich(
                      TextSpan(
                        text: 'KYBER',
                        children: [
                          TextSpan(
                            text: 'CN',
                            style: TextStyle(color: kActiveColor),
                          ),
                        ],
                      ),
                      style: const TextStyle(
                        fontSize: 42,
                        fontFamily: FontFamily.battlefrontUI,
                        letterSpacing: 2,
                      ),
                    ),
                    const Spacer(),
                    HyperlinkButton(
                      onPressed: () {
                        context.read<LauncherModeCubit>().selectOnline();
                        context.go('/home');
                      },
                      child: Text(l10n.text('start.online')),
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final compact = constraints.maxWidth < 680;
                    final width = compact
                        ? constraints.maxWidth
                        : (constraints.maxWidth - 32) / 3;
                    return Wrap(
                      spacing: 16,
                      runSpacing: 12,
                      children: [
                        for (final action in actions)
                          SizedBox(
                            width: width,
                            height: compact ? 124 : 296,
                            child: _Destination(
                              title: l10n.text(action.title),
                              icon: action.icon,
                              image: action.image.path,
                              onPressed: () {
                                context
                                    .read<LauncherModeCubit>()
                                    .selectDedicated();
                                context.go(action.route);
                              },
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Destination extends StatelessWidget {
  const _Destination({
    required this.title,
    required this.image,
    required this.icon,
    required this.onPressed,
  });
  final String title;
  final String image;
  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => HoverButton(
    onPressed: onPressed,
    builder: (context, states) {
      final active = states.isHovered || states.isFocused;
      return AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active ? kActiveColor : const Color(0xff597078),
            width: 2,
          ),
        ),
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedScale(
              scale: active ? 1.055 : 1,
              duration: const Duration(milliseconds: 260),
              child: Image.asset(image, fit: BoxFit.cover),
            ),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x11030810),
                    Color(0x55030810),
                    Color(0xfc05090e),
                  ],
                ),
              ),
            ),
            Align(
              alignment: Alignment.bottomLeft,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Row(
                  children: [
                    Icon(
                      icon,
                      size: 25,
                      color: active ? kActiveColor : Colors.white,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        title,
                        style: TextStyle(
                          fontFamily: FontFamily.battlefrontUI,
                          fontSize: 24,
                          color: active ? kActiveColor : Colors.white,
                        ),
                      ),
                    ),
                    const Icon(Icons.arrow_forward, size: 18),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}
