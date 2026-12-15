import 'package:kyber_launcher/shared/ui/animations/kyber_motion.dart';
import 'package:fluent_ui/fluent_ui.dart' hide Feedback;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:kyber_collection/kyber_collection.dart';
import 'package:kyber_launcher/features/download_manager/screens/download_manager.dart';
import 'package:kyber_launcher/features/frosty/screens/create_frosty_collection.dart';
import 'package:kyber_launcher/features/kyber/widgets/debug_server_launcher.dart';
import 'package:kyber_launcher/features/launcher_mode/providers/launcher_mode_cubit.dart';
import 'package:kyber_launcher/features/launcher_mode/screens/launcher_mode_screen.dart';
import 'package:kyber_launcher/features/maxima/providers/maxima_cubit.dart';
import 'package:kyber_launcher/features/mod_browser/providers/mod_cubit.dart';
import 'package:kyber_launcher/features/mod_browser/providers/mod_search_cubit.dart';
import 'package:kyber_launcher/features/mod_browser/screens/mod_details.dart';
import 'package:kyber_launcher/features/mod_browser/screens/nexus_profile.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_cubit.dart';
import 'package:kyber_launcher/features/mod_collections/providers/mod_collection_editor_cubit.dart';
import 'package:kyber_launcher/features/mod_collections/screens/collection_import.dart';
import 'package:kyber_launcher/features/mods/providers/collection_editor_cubit.dart';
import 'package:kyber_launcher/features/mods/screens/mods.dart';
import 'package:kyber_launcher/features/mods/services/mod_service.dart';
import 'package:kyber_launcher/features/navigation_bar/screens/navigation_bar.dart';
import 'package:kyber_launcher/features/reports/providers/report_list_cubit.dart';
import 'package:kyber_launcher/features/reports/screens/report_view.dart';
import 'package:kyber_launcher/features/reports/screens/reports.dart';
import 'package:kyber_launcher/features/server_browser/screens/ingame_view.dart';
import 'package:kyber_launcher/features/server_browser/screens/server_browser.dart';
import 'package:kyber_launcher/features/server_host/providers/host_collection_cubit.dart';
import 'package:kyber_launcher/features/server_host/providers/host_search_cubit.dart';
import 'package:kyber_launcher/features/server_host/screens/server_host.dart';
import 'package:kyber_launcher/features/settings/screens/background_selector.dart';
import 'package:kyber_launcher/features/settings/screens/settings_list.dart';
import 'package:kyber_launcher/features/social/screens/social_home.dart';
import 'package:kyber_launcher/features/stats/providers/stats_cubit.dart';
import 'package:kyber_launcher/features/stats/screens/personal/stats_overview.dart';
import 'package:kyber_launcher/features/stats/screens/stats.dart';
import 'package:kyber_launcher/injection_container.dart';
import 'package:kyber_launcher/main.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:uuid/uuid.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();
final shellNavigatorKey = GlobalKey<NavigatorState>();
List<Uri> _previousUris = [];

void onUriChanged(Uri uri) {
  if (_previousUris.isEmpty) {
    _previousUris.add(uri);
    return;
  }

  if (_previousUris.last == uri) {
    return;
  }

  _previousUris.add(uri);
  if (_previousUris.length > 2) {
    _previousUris.removeAt(0);
  }
}

int _getRouterIndex(Uri? uri) {
  switch (uri?.path) {
    case '/home':
      return 0;
    case '/server_host':
      return 1;
    case '/stats':
      return 2;
    case '/mods':
      return 3;
    case '/settings':
      return 4;
    default:
      return 0;
  }
}

bool _isLanRoute(String path) {
  return path == '/settings' ||
      path.startsWith('/settings/') ||
      path == '/home' ||
      path == '/server_host' ||
      path == '/ingame' ||
      path == '/mods' ||
      path.startsWith('/mods/') ||
      path == '/downloads' ||
      path.startsWith('/downloads/');
}

Page<void> buildCustomSubPage({
  required LocalKey pageKey,
  required Widget child,
  required GoRouterState state,
}) => _page(state, child, pageKey, detail: true);

Page<void> buildCustomPage({
  required Widget child,
  required GoRouterState state,
}) => _page(state, child, state.pageKey);

Page<void> _page(
  GoRouterState state,
  Widget child,
  LocalKey key, {
  bool detail = false,
}) {
  final direction =
      _getRouterIndex(_previousUris.firstOrNull) > _getRouterIndex(state.uri)
      ? -1.0
      : 1.0;
  return CustomTransitionPage<void>(
    key: key,
    name: state.name,
    transitionDuration: KyberMotion.panel,
    reverseTransitionDuration: KyberMotion.response,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: child,
    ),
    transitionsBuilder: (context, animation, secondary, content) {
      return Offstage(
        offstage: secondary.isCompleted,
        child: IgnorePointer(
          ignoring: !secondary.isDismissed,
          child: Opacity(
            opacity: KyberMotion.reduced(context)
                ? (secondary.isDismissed ? 1 : 0)
                : 1 - secondary.value,
            child: KyberMotion.reveal(
              context,
              animation,
              content,
              offset: detail ? const Offset(0, 12) : Offset(direction * 22, 0),
            ),
          ),
        ),
      );
    },
  );
}

final router = GoRouter(
  navigatorKey: navigatorKey,
  initialLocation: '/mode',
  observers: [SentryNavigatorObserver()],
  redirect: (context, state) {
    final modeState = context.read<LauncherModeCubit>().state;
    final path = state.uri.path;
    if (!modeState.hasSelection) {
      return path == '/mode' ? null : '/mode';
    }

    if (path == '/mode') {
      return null;
    }

    if (modeState.isDedicatedOnly && !_isLanRoute(path)) {
      return '/server_host?mode=dedicated';
    }

    return null;
  },
  errorBuilder: (context, state) {
    return SafeArea(
      child: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            const Text(
              'Page Not Found',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 16),
            Text(state.error?.toString() ?? 'page not found'),
            const SizedBox(height: 16),
            Button(
              onPressed: () => context.go('/'),
              child: const Text(
                'Go to home page',
              ),
            ),
          ],
        ),
      ),
    );
  },
  routes: [
    ShellRoute(
      navigatorKey: shellNavigatorKey,
      builder: (context, state, child) {
        return NavigationBar(
          shellContext: shellNavigatorKey.currentContext,
          state: state,
          child: child,
        );
      },
      routes: [
        GoRoute(
          path: '/mode',
          name: 'mode',
          pageBuilder: (_, state) => NoTransitionPage<void>(
            key: state.pageKey,
            child: const LauncherModeScreen(),
          ),
        ),
        GoRoute(
          path: '/',
          redirect: (context, state) => '/home',
        ),
        GoRoute(
          path: '/staff',
          name: 'staff',
          redirect: (context, state) {
            final user = context.read<MaximaCubit>().state;
            if (!user.isEntitled(UserEntitlement.staff)) {
              return '/home';
            }

            if (state.fullPath == '/staff') {
              return '/staff/reports';
            }

            return null;
          },
          routes: [
            GoRoute(
              path: '/reports',
              name: 'reports',
              pageBuilder: (context, state) => buildCustomSubPage(
                state: state,
                pageKey: state.pageKey,
                child: BlocProvider(
                  create: (_) => ReportsCubit(),
                  child: const Reports(),
                ),
              ),
              routes: [
                GoRoute(
                  path: ':id',
                  name: 'report',
                  pageBuilder: (context, state) => buildCustomSubPage(
                    state: state,
                    pageKey: state.pageKey,
                    child: ReportView(playerId: state.pathParameters['id']!),
                  ),
                ),
              ],
            ),
          ],
        ),
        GoRoute(
          path: '/social',
          pageBuilder: (_, state) =>
              buildCustomPage(child: const SocialHome(), state: state),
        ),
        GoRoute(
          path: '/home',
          name: 'home',
          pageBuilder: (context, state) {
            return buildCustomPage(
              state: state,
              child: ServerBrowser(
                lanOnly: context
                    .read<LauncherModeCubit>()
                    .state
                    .isDedicatedOnly,
              ),
            );
          },
          routes: [
            GoRoute(
              parentNavigatorKey: shellNavigatorKey,
              path: 'debug-launch',
              name: 'debug-launch',
              pageBuilder: (context, state) => buildCustomSubPage(
                state: state,
                pageKey: state.pageKey,
                child: const DebugServerLauncher(),
              ),
            ),
          ],
        ),
        GoRoute(
          path: '/server_host',
          name: 'server_host',
          redirect: (context, state) async {
            // temp fix
            await sl.isReady<ModService>();
            return null;
          },
          pageBuilder: (context, state) {
            return buildCustomPage(
              state: state,
              child: MultiBlocProvider(
                providers: [
                  BlocProvider(create: (_) => HostCollectionCubit()),
                  BlocProvider(create: (_) => HostSearchCubit()),
                ],
                child: ServerHost(
                  lanOnly:
                      context.read<LauncherModeCubit>().state.isDedicatedOnly ||
                      state.uri.queryParameters['mode'] == 'dedicated',
                  initialPage: state.uri.queryParameters['page'] != null
                      ? int.tryParse(state.uri.queryParameters['page']!)
                      : null,
                ),
              ),
            );
          },
        ),
        GoRoute(
          path: '/stats',
          name: 'stats',
          pageBuilder: (context, state) => buildCustomPage(
            state: state,
            child: const StatsView(),
          ),
          routes: [
            GoRoute(
              parentNavigatorKey: shellNavigatorKey,
              path: ':id',
              name: 'user-stats',
              pageBuilder: (context, state) => buildCustomSubPage(
                pageKey: state.pageKey,
                state: state,
                child: BlocProvider(
                  create: (_) => StatsCubit(
                    username: state.pathParameters['id'],
                  ),
                  child: const UserStats(),
                ),
              ),
            ),
          ],
        ),
        GoRoute(
          path: '/downloads',
          name: 'downloads',
          parentNavigatorKey: shellNavigatorKey,
          redirect: (context, state) =>
              state.fullPath == '/downloads' ? '/downloads/overview' : null,
          routes: [
            GoRoute(
              path: 'overview',
              name: 'overview',
              parentNavigatorKey: shellNavigatorKey,
              pageBuilder: (context, state) => buildCustomSubPage(
                state: state,
                pageKey: state.pageKey,
                child: const DownloadManager(),
              ),
            ),
          ],
        ),
        GoRoute(
          path: '/mods',
          name: 'mods',
          onExit: (_, state) {
            final page = modsPageKey.currentContext;
            if (page == null) return true;
            return confirmCollectionExit(page);
          },
          pageBuilder: (_, state) {
            return buildCustomPage(
              state: state,
              child: MultiBlocProvider(
                providers: [
                  BlocProvider(
                    create: (_) => ModCollectionCreatorCubit(),
                  ),
                  BlocProvider(
                    create: (_) => ModCollectionCubit(),
                  ),
                  BlocProvider(
                    create: (_) => ModSearchCubit(),
                  ),
                  BlocProvider(
                    create: (_) {
                      ModCollectionMetaData? collection;
                      final collectionQuery =
                          state.uri.queryParameters['collection'];
                      if (collectionQuery != null) {
                        if (collectionQuery == 'new') {
                          collection = ModCollectionMetaData(
                            localId: const Uuid().v4(),
                            title: 'New Collection',
                            mods: [],
                          );
                        } else {
                          collection = collectionBox.get(collectionQuery);
                        }
                      }

                      return CollectionEditorCubit(
                        initialCollection: collection,
                        editing: collectionQuery == 'new',
                      );
                    },
                  ),
                ],
                child: ModsPage(key: modsPageKey),
              ),
            );
          },
          routes: [
            GoRoute(
              path: 'create_collection',
              name: 'create_collection',
              parentNavigatorKey: shellNavigatorKey,
              pageBuilder: (context, state) => buildCustomSubPage(
                state: state,
                pageKey: state.pageKey,
                child: const CreateFrostyCollection(),
              ),
            ),
            GoRoute(
              redirect: (context, state) =>
                  state.fullPath == '/mods/mod_browser' ? '/mods' : null,
              path: 'mod_browser',
              name: 'mod_browser',
              parentNavigatorKey: shellNavigatorKey,
              routes: [
                GoRoute(
                  path: 'users',
                  name: 'users',
                  parentNavigatorKey: shellNavigatorKey,
                  redirect: (context, state) =>
                      state.fullPath == '/mods/mod_browser/users'
                      ? '/mods/mod_browser'
                      : null,
                  routes: [
                    GoRoute(
                      path: ':id',
                      name: 'nexus_user',
                      pageBuilder: (context, state) => buildCustomSubPage(
                        state: state,
                        pageKey: state.pageKey,
                        child: NexusProfile(
                          userId: int.parse(state.pathParameters['id']!),
                        ),
                      ),
                    ),
                  ],
                ),
                GoRoute(
                  path: ':id',
                  name: 'mod_details',
                  parentNavigatorKey: shellNavigatorKey,
                  redirect: (context, state) {
                    if (int.tryParse(state.pathParameters['id']!) == null) {
                      return '/mods/mod_browser';
                    }

                    return null;
                  },
                  pageBuilder: (context, state) => buildCustomSubPage(
                    state: state,
                    pageKey: state.pageKey,
                    child: BlocProvider(
                      create: (_) => ModCubit(state.pathParameters['id']!),
                      child: ModInfo(id: state.pathParameters['id']!),
                    ),
                  ),
                ),
              ],
            ),
            GoRoute(
              path: 'collection_import',
              name: 'collection_import',
              parentNavigatorKey: shellNavigatorKey,
              pageBuilder: (context, state) => buildCustomSubPage(
                state: state,
                pageKey: state.pageKey,
                child: CollectionImport(
                  collectionPath: state.uri.queryParameters['path']!,
                ),
              ),
            ),
          ],
        ),
        GoRoute(
          path: '/settings',
          name: 'settings',
          pageBuilder: (context, state) => buildCustomPage(
            state: state,
            child: SettingsList(
              initialIndex: state.uri.queryParameters['index'] != null
                  ? int.tryParse(state.uri.queryParameters['index']!)
                  : null,
            ),
          ),
          routes: [
            GoRoute(
              path: 'backgrounds',
              name: 'backgrounds',
              pageBuilder: (context, state) => buildCustomSubPage(
                state: state,
                pageKey: state.pageKey,
                child: const BackgroundSelector(),
              ),
            ),
          ],
        ),
        GoRoute(
          path: '/ingame',
          name: 'ingame',
          pageBuilder: (context, state) => buildCustomPage(
            state: state,
            child: const IngameView(),
          ),
        ),
      ],
    ),
  ],
);
