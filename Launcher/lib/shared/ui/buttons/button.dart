import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';

enum KyberButtonTone { secondary, primary, danger }

class KyberButton extends StatelessWidget {
  const KyberButton({
    required String this.text,
    required this.onPressed,
    super.key,
    this.icon,
    this.tone = KyberButtonTone.secondary,
    this.fontSize,
  }) : child = null,
       padding = null;

  const KyberButton._({
    this.text,
    this.fontSize,
    this.onPressed,
    this.child,
    this.tone = KyberButtonTone.secondary,
    this.padding,
    super.key,
  }) : icon = null;

  factory KyberButton.highlight({
    required void Function()? onPressed,
    Key? key,
    String? text,
    int? fontSize,
  }) {
    return KyberButton._(
      key: key,
      text: text,
      onPressed: onPressed,
      fontSize: fontSize,
      tone: KyberButtonTone.primary,
    );
  }

  factory KyberButton.withChild({
    required void Function()? onPressed,
    required Widget child,
    int? fontSize,
    Key? key,
    String? text,
    EdgeInsets? padding,
  }) {
    return KyberButton._(
      key: key,
      text: text,
      onPressed: onPressed,
      fontSize: fontSize,
      padding: padding,
      child: child,
    );
  }

  final String? text;
  final int? fontSize;
  final Widget? icon;
  final void Function()? onPressed;
  final EdgeInsets? padding;
  final Widget? child;
  final KyberButtonTone tone;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final primary = tone == KyberButtonTone.primary;
    final danger = tone == KyberButtonTone.danger;
    final accent = danger ? const Color(0xffff6965) : kActiveColor;
    return SelectionContainer.disabled(
      child: HoverButton(
        onPressed: onPressed,
        builder: (context, states) {
          final hot =
              enabled &&
              (states.isHovered || states.isFocused || states.isPressed);
          final pressed = enabled && states.isPressed;
          final fg = !enabled
              ? kGrayColor
              : primary
              ? const Color(0xff131a21)
              : hot || danger
              ? accent
              : kWhiteColor;
          final edge = !enabled
              ? decoColor
              : hot || primary
              ? accent
              : danger
              ? accent.withValues(alpha: .7)
              : kButtonBorder;
          final bg = primary && enabled
              ? Color.lerp(accent, Colors.white, hot ? 0.21 : 0)!
              : hot
              ? accent.withValues(alpha: .15)
              : danger && enabled
              ? accent.withValues(alpha: .06)
              : const Color(0x7804080c);
          final duration = KyberMotion.time(
            context,
            pressed ? const Duration(milliseconds: 65) : KyberMotion.response,
          );
          return AnimatedScale(
            scale: pressed ? 0.975 : 1,
            duration: duration,
            curve: KyberMotion.settle,
            child: ClipPath(
              clipper: CurveClipper(),
              child: TweenAnimationBuilder<Color?>(
                duration: duration,
                tween: ColorTween(end: edge),
                builder: (_, color, child) => CustomPaint(
                  foregroundPainter: _EdgePainter(color ?? edge, icon != null),
                  child: child,
                ),
                child: AnimatedContainer(
                  duration: duration,
                  curve: KyberMotion.settle,
                  color: bg,
                  child: IconTheme.merge(
                    data: IconThemeData(color: fg),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (icon != null)
                          SizedBox(width: 35, child: Center(child: icon)),
                        Flexible(
                          child: Padding(
                            padding:
                                padding ??
                                EdgeInsets.fromLTRB(
                                  icon == null ? 20 : 14,
                                  7,
                                  22,
                                  7,
                                ),
                            child: AnimatedDefaultTextStyle(
                              duration: duration,
                              curve: KyberMotion.settle,
                              style: TextStyle(
                                color: fg,
                                fontSize: fontSize?.toDouble() ?? 16,
                                fontWeight: FontWeight.w700,
                                fontFamily: FontFamily.battlefrontUI,
                              ),
                              child:
                                  child ??
                                  Text(
                                    text?.toUpperCase() ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                  ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class CurveClipper extends CustomClipper<Path> {
  @override
  Path getClip(Size size) {
    final path_0 = Path();
    path_0.moveTo(5, 0);
    path_0.lineTo(size.width - 12.5, 0);
    path_0.lineTo(size.width, 12.5);
    path_0.lineTo(size.width, size.height - 5);
    path_0.quadraticBezierTo(
      size.width,
      size.height,
      size.width - 5,
      size.height,
    );
    path_0.lineTo(5, size.height);
    path_0.quadraticBezierTo(0, size.height, 0, size.height - 5);
    path_0.lineTo(0, 5);
    path_0.quadraticBezierTo(0, 0, 5, 0);
    path_0.close();
    return path_0;
  }

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) {
    return false;
  }
}

class _EdgePainter extends CustomPainter {
  const _EdgePainter(this.color, this.divider);
  final Color color;
  final bool divider;
  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;
    canvas.drawPath(CurveClipper().getClip(size), stroke);
    if (divider)
      canvas.drawLine(
        const Offset(35, 0),
        Offset(35, size.height),
        stroke..strokeWidth = 1.5,
      );
  }

  @override
  bool shouldRepaint(_EdgePainter old) =>
      color != old.color || divider != old.divider;
}
