import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:kyber_launcher/shared/ui/navigation_bar/navigation_bar_list.dart';

class NavigationBarItem extends StatelessWidget {
  const NavigationBarItem({
    required this.item,
    required this.onTap,
    required this.active,
    this.child,
    super.key,
  });
  final NavigationBarEntry item;
  final VoidCallback onTap;
  final bool active;
  final Widget? child;
  @override
  Widget build(BuildContext context) => Semantics(
    selected: active,
    child: HoverButton(
      onPressed: onTap,
      builder: (context, states) {
        final hot = states.isHovered || states.isFocused;
        final speed = KyberMotion.time(context, KyberMotion.response);
        return AnimatedContainer(
          duration: speed,
          curve: KyberMotion.settle,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: states.isPressed
                ? kActiveColor.withValues(alpha: .2)
                : active
                ? kWhiteBackgroundColor.withValues(alpha: .68)
                : hot
                ? const Color(0x553d4b54)
                : const Color(0x77080d10),
            border: const Border(left: BorderSide(color: decoColor)),
          ),
          child: AnimatedDefaultTextStyle(
            duration: speed,
            style: TextStyle(
              fontWeight: FontWeight.w600,
              fontFamily: FontFamily.battlefrontUI,
              fontSize: 19,
              color: hot
                  ? kActiveColor
                  : active
                  ? Colors.white
                  : kInactiveColor,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ?child,
                Flexible(
                  child: Text(
                    item.title.toUpperCase(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}
