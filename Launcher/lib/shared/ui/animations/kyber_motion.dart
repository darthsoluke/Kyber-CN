import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/config/colors.dart';

abstract final class KyberMotion {
  static const response = Duration(milliseconds: 145);
  static const panel = Duration(milliseconds: 220);
  static const scene = Duration(milliseconds: 340);
  static const settle = Cubic(.18, .78, .18, 1);

  static bool reduced(BuildContext context) =>
      MediaQuery.maybeOf(context)?.disableAnimations ?? false;
  static Duration time(BuildContext context, Duration duration) =>
      reduced(context) ? Duration.zero : duration;

  static Widget reveal(
    BuildContext context,
    Animation<double> animation,
    Widget child, {
    Offset offset = const Offset(0, 10),
    double scale = 1,
  }) {
    if (reduced(context)) return child;
    return AnimatedBuilder(
      animation: animation,
      child: child,
      builder: (_, child) {
        final t = settle.transform(animation.value.clamp(0.0, 1.0));
        return IgnorePointer(
          ignoring: t < .25,
          child: Opacity(
            opacity: t,
            child: Transform.translate(
              offset: offset * (1 - t),
              child: Transform.scale(
                scale: scale + (1 - scale) * t,
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Stagger parts of a scene without timers or delayed callbacks.
class KyberEntrance extends StatelessWidget {
  const KyberEntrance({
    required this.child,
    this.index = 0,
    this.offset = const Offset(0, 14),
    super.key,
  });
  final Widget child;
  final int index;
  final Offset offset;

  @override
  Widget build(BuildContext context) {
    if (KyberMotion.reduced(context)) return child;
    final delay = index * 55;
    return TweenAnimationBuilder<double>(
      duration: KyberMotion.scene + Duration(milliseconds: delay),
      tween: Tween(begin: 0.0, end: 1.0),
      curve: Interval(
        delay / (KyberMotion.scene.inMilliseconds + delay),
        1,
        curve: KyberMotion.settle,
      ),
      child: child,
      builder: (_, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(offset: offset * (1 - t), child: child),
      ),
    );
  }
}

class KyberStatusText extends StatelessWidget {
  const KyberStatusText(this.text, {this.style, super.key});
  final String text;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: AnimatedSwitcher(
      duration: KyberMotion.time(context, KyberMotion.response),
      transitionBuilder: (child, animation) => KyberMotion.reveal(
        context,
        animation,
        child,
        offset: const Offset(0, 4),
      ),
      child: Text(
        text,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        key: ValueKey(text),
        textAlign: TextAlign.center,
        style: style,
      ),
    ),
  );
}

class KyberProgressTrack extends StatelessWidget {
  const KyberProgressTrack({this.value, super.key});
  final double? value;

  @override
  Widget build(BuildContext context) {
    final fraction = value?.clamp(0.0, 1.0);
    final reduced = KyberMotion.reduced(context);
    return SizedBox(
      height: 4,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(2),
        child: fraction == null
            ? reduced
                  ? const ColoredBox(color: kWhiteColor1)
                  : ProgressBar(
                      activeColor: kActiveColor,
                      backgroundColor: decoColor,
                    )
            : TweenAnimationBuilder<double>(
                duration: KyberMotion.time(context, KyberMotion.response),
                tween: Tween(begin: 0.0, end: fraction),
                curve: KyberMotion.settle,
                builder: (_, v, _) => ColoredBox(
                  color: decoColor,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: v,
                      child: ColoredBox(
                        color: kActiveColor,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
