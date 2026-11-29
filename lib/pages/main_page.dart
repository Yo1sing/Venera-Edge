import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/pages/categories_page.dart';
import 'package:venera_edge/pages/search_page.dart';
import 'package:venera_edge/pages/settings/home_layout_page.dart';
import 'package:venera_edge/pages/settings/settings_page.dart';
import 'package:venera_edge/utils/app_links.dart';
import 'package:venera_edge/utils/translations.dart';

import '../components/components.dart';
import '../foundation/app.dart';
import 'explore_page.dart';
import 'favorites/favorites_page.dart';
import 'home_page.dart';
import 'main_navigation_glyphs.dart';

class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  late final NaviObserver _observer;

  GlobalKey<NavigatorState>? _navigatorKey;

  void to(Widget Function() widget, {bool preventDuplicate = false}) async {
    if (preventDuplicate) {
      var page = widget();
      if ("/${page.runtimeType}" == _observer.routes.last.toString()) return;
    }
    _navigatorKey!.currentContext!.to(widget);
  }

  void back() {
    _navigatorKey!.currentContext!.pop();
  }

  @override
  void initState() {
    _observer = NaviObserver();
    _navigatorKey = GlobalKey();
    App.mainNavigatorKey = _navigatorKey;
    setAppLinkNavigatorMounted(false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(App.mainNavigatorKey, _navigatorKey)) {
        setAppLinkNavigatorMounted(_navigatorKey?.currentState != null);
      }
    });
    index = int.tryParse(appdata.settings['initialPage'].toString()) ?? 0;
    super.initState();
  }

  @override
  void dispose() {
    if (identical(App.mainNavigatorKey, _navigatorKey)) {
      setAppLinkNavigatorMounted(false);
      App.mainNavigatorKey = null;
    }
    super.dispose();
  }

  final _pages = [
    const HomePage(),
    const FavoritesPage(
      key: PageStorageKey('favorites'),
    ),
    const ExplorePage(
      key: PageStorageKey('explore'),
    ),
    const CategoriesPage(
      key: PageStorageKey('categories'),
    ),
  ];

  var index = 0;

  @override
  Widget build(BuildContext context) {
    return NaviPane(
      initialPage: index,
      observer: _observer,
      navigatorKey: _navigatorKey!,
      paneItems: [
        PaneItemEntry(
          label: 'Home'.tl,
          glyph: MainNavigationGlyphs.dashboard,
        ),
        PaneItemEntry(
          label: 'Favorites'.tl,
          glyph: MainNavigationGlyphs.proxies,
        ),
        PaneItemEntry(
          label: 'Explore'.tl,
          glyph: MainNavigationGlyphs.profiles,
        ),
        PaneItemEntry(
          label: 'Categories'.tl,
          glyph: MainNavigationGlyphs.tools,
        ),
      ],
      onPageChanged: (i) {
        setState(() {
          index = i;
        });
      },
      paneActions: [
        if (index == 0)
          PaneActionEntry(
            icon: Icons.tune,
            label: "Customize home".tl,
            onTap: () => to(() => const HomeLayoutPage(), preventDuplicate: true),
          )
        else
          PaneActionEntry(
            icon: Icons.search,
            label: "Search".tl,
            onTap: () {
              to(() => const SearchPage(), preventDuplicate: true);
            },
          ),
        PaneActionEntry(
          icon: Icons.settings,
          label: "Settings".tl,
          onTap: () {
            to(() => const SettingsPage(), preventDuplicate: true);
          },
        )
      ],
      pageBuilder: (index) {
        return _pages[index];
      },
    );
  }
}
