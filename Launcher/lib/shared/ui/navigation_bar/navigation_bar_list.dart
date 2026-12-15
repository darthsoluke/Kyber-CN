import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:kyber_launcher/core/config/colors.dart';
import 'package:kyber_launcher/core/i18n/localization.dart';
import 'package:kyber_launcher/core/routing/app_router.dart';
import 'package:kyber_launcher/features/launcher_mode/providers/launcher_mode_cubit.dart';
import 'package:kyber_launcher/shared/ui/navigation_bar/widgets/navigation_bar_item.dart';
import 'package:kyber_launcher/shared/ui/navigation_bar/widgets/navigation_bar_sub_item.dart';
import 'package:kyber_launcher/shared/ui/utils/background_blur.dart';

class NavigationBarEntry {
  const NavigationBarEntry(this.title, this.route);
  final String title;
  final String route;
}

class NavigationBarList extends StatelessWidget {
  const NavigationBarList({super.key, required this.route});
  final String route;

  @override
  Widget build(BuildContext context) {
    final direct = context.watch<LauncherModeCubit>().state.isDedicatedOnly;
    final t = context.l10n.text;
    final items = [
      NavigationBarEntry(t(direct ? 'nav.lanJoin' : 'nav.home'), 'home'),
      NavigationBarEntry(t('nav.host'), 'server_host'),
      if (!direct) NavigationBarEntry(t('nav.stats'), 'stats'),
      NavigationBarEntry(t('nav.mods'), 'mods'),
      NavigationBarEntry(t('nav.settings'), 'settings'),
    ];
    final routes = Uri.parse(route).pathSegments;
    final selected = items.indexWhere(
      (item) => item.route == routes.firstOrNull,
    );
    return SizedBox(
      height: 50,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
        child: Align(
          alignment: Alignment.centerLeft,
          child: routes.length > 1 && routes.first != 'downloads'
              ? BackgroundBlur(
                  key: const ValueKey('subNavBarList'),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        height: 41,
                        width: 1.5,
                        color: kWhiteColor,
                      ),
                      ListView.separated(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        scrollDirection: Axis.horizontal,
                        separatorBuilder: (context, index) => Transform.rotate(
                          angle: 18 * 3.14 / 180,
                          child: UnconstrainedBox(
                            child: Container(
                              height: 20,
                              width: 2,
                              color: kGrayColor,
                            ),
                          ),
                        ),
                        itemBuilder: (context, index) => NavigationBarSubItem(
                          isLast: index == routes.length - 1,
                          route: routes.elementAt(index),
                          index: index,
                          fullRoute: "/${routes.take(index + 1).join("/")}",
                        ),
                        itemCount: routes.length,
                      ),
                      Container(
                        height: 41,
                        width: 1.5,
                        color: kWhiteColor,
                      ),
                    ],
                  ),
                )
              : ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: items.length * 160.0),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final width = constraints.maxWidth / items.length;
                      return Stack(
                        children: [
                          Positioned.fill(
                            child: Row(
                              children: [
                                for (final (index, item) in items.indexed)
                                  Expanded(
                                    child: NavigationBarItem(
                                      item: item,
                                      active: selected == index,
                                      onTap: () {
                                        if (selected != index ||
                                            routes.length > 1)
                                          router.go('/${item.route}');
                                      },
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (selected >= 0)
                            AnimatedPositioned(
                              duration: KyberMotion.time(
                                context,
                                KyberMotion.panel,
                              ),
                              curve: KyberMotion.settle,
                              left: selected * width + 6,
                              bottom: 0,
                              width: width - 12,
                              height: 3,
                              child: IgnorePointer(
                                child: ColoredBox(color: kActiveColor),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
        ),
      ),
    );
  }
}
