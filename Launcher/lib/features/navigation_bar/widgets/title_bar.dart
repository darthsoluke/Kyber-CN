import 'package:fluent_ui/fluent_ui.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/gen/fonts.gen.dart';
import 'package:window_manager/window_manager.dart';

class TitleBar extends StatelessWidget {
  const TitleBar({super.key});

  @override
  Widget build(BuildContext context) {
    return DragToMoveArea(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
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
                fontFamily: FontFamily.battlefrontUI,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.4,
                fontSize: 18,
              ),
            ),
            const Spacer(),
          ],
        ),
      ),
    );
  }
}
