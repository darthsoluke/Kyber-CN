import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:window_manager/window_manager.dart';
import 'package:kyber_launcher/features/navigation_bar/widgets/window_buttons.dart';
import 'package:kyber_launcher/shared/ui/buttons/button.dart';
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
      child: Column(
        children: [
          const SizedBox(
            height: 34,
            child: Row(
              children: [
                Expanded(child: DragToMoveArea(child: SizedBox.expand())),
                WindowButtons(),
              ],
            ),
          ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(32),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1040),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      KyberEntrance(
                        offset: const Offset(-14, 0),
                        child: Row(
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
                                context
                                    .read<LauncherModeCubit>()
                                    .selectOnline();
                                context.go('/home');
                              },
                              child: Text(
                                l10n.text('start.online'),
                                style: const TextStyle(
                                  fontFamily: FontFamily.battlefrontUI,
                                  fontFamilyFallback: [
                                    'Microsoft YaHei UI',
                                    'Microsoft YaHei',
                                  ],
                                  color: kWhiteColor,
                                  fontSize: 16,
                                ),
                              ),
                            ),
                          ],
                        ),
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
                              for (final (index, action) in actions.indexed)
                                SizedBox(
                                  width: width,
                                  height: compact ? 124 : 296,
                                  child: KyberEntrance(
                                    index: index + 1,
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
          ),
        ],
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
      final active = states.isHovered || states.isFocused || states.isPressed;
      final duration = KyberMotion.time(context, KyberMotion.panel);
      return AnimatedScale(
        scale: states.isPressed ? 0.982 : 1,
        duration: KyberMotion.time(context, KyberMotion.response),
        child: TweenAnimationBuilder<double>(
          tween: Tween(end: active ? 1.0 : 0.0),
          duration: duration,
          curve: KyberMotion.settle,
          child: RepaintBoundary(child: Image.asset(image, fit: BoxFit.cover)),
          builder: (_, t, photo) {
            final tint = Color.lerp(kWhiteColor, kActiveColor, t)!;
            return Transform.translate(
              offset: Offset(0, -4 * t),
              child: ClipPath(
                clipper: CurveClipper(),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Transform.scale(scale: 1.20 + .055 * t, child: photo),
                    const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0x11030810),
                            Color(0x44030810),
                            Color(0xfc05090e),
                          ],
                          stops: [0, .4, 1],
                        ),
                      ),
                    ),
                    Align(
                      alignment: Alignment.bottomLeft,
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(20, 0, 20, 20 + 6 * t),
                        child: Row(
                          children: [
                            Icon(icon, size: 23, color: tint),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: FontFamily.battlefrontUI,
                                  fontFamilyFallback: const [
                                    'Microsoft YaHei UI',
                                    'Microsoft YaHei',
                                  ],
                                  fontWeight: FontWeight.w600,
                                  fontSize: 23,
                                  color: tint,
                                ),
                              ),
                            ),
                            Transform.translate(
                              offset: Offset(5 * t, 0),
                              child: Icon(
                                Icons.arrow_forward,
                                size: 20,
                                color: tint,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      height: 3,
                      child: FractionallySizedBox(
                        alignment: Alignment.centerLeft,
                        widthFactor: .15 + .85 * t,
                        child: ColoredBox(color: kActiveColor),
                      ),
                    ),
                    CustomPaint(painter: _Frame(t)),
                  ],
                ),
              ),
            );
          },
        ),
      );
    },
  );
}

class _Frame extends CustomPainter {
  const _Frame(this.t);
  final double t;
  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
    CurveClipper().getClip(size),
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..color = Color.lerp(const Color(0xff53626c), kActiveColor, t)!,
  );
  @override
  bool shouldRepaint(_Frame old) => old.t != t;
}
