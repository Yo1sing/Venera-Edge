import 'dart:convert';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_reorderable_grid_view/widgets/reorderable_builder.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/consts.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/follow_updates.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/js_engine.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/foundation/res.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/network/download.dart';
import 'package:venera_edge/network/cache.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';
import 'package:venera_edge/pages/reader/reader.dart';
import 'package:venera_edge/pages/settings/settings_page.dart';
import 'package:venera_edge/utils/ext.dart';
import 'package:venera_edge/utils/io.dart';
import 'package:venera_edge/utils/opencc.dart';
import 'package:venera_edge/utils/tags_translation.dart';
import 'package:venera_edge/utils/translations.dart';

part 'favorite_actions.dart';
part 'favorites_overview.dart';
part 'side_bar.dart';
part 'local_favorites_page.dart';
part 'network_favorites_page.dart';

const _kLeftBarWidth = 256.0;

const _kTwoPanelChangeWidth = 720.0;

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key, this.initialLocalFolder});

  final String? initialLocalFolder;

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  String? folder;

  bool isNetwork = false;
  bool openLocalSearch = false;

  FolderList? folderList;

  bool get isHomeShortcut => widget.initialLocalFolder != null;

  void setFolder(bool isNetwork, String? folder, {bool search = false}) {
    setState(() {
      this.isNetwork = isNetwork;
      this.folder = folder;
      openLocalSearch = search;
    });
    folderList?.update();
    if (isHomeShortcut) return;
    appdata.setImplicitData('favoriteFolder', {
      'name': folder,
      'isNetwork': isNetwork,
    });
    appdata.writeImplicitData();
  }

  Widget buildLeading(BuildContext context) {
    if (isHomeShortcut) {
      return BackButton(onPressed: () => Navigator.maybePop(context));
    }
    if (context.width > _kTwoPanelChangeWidth) return const SizedBox.shrink();
    return IconButton(
      tooltip: 'Folders'.tl,
      icon: const Icon(Icons.menu),
      color: context.colorScheme.primary,
      onPressed: showFolderSelector,
    );
  }

  Widget folderTitle(String title, {bool nested = false}) {
    return ListenableBuilder(
      listenable: appdata.settings,
      child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      builder: (context, child) {
        final overview = appdata.settings['favoriteFolderTitleAction'] == 'returnToOverview';
        final canShowSidebar = !isHomeShortcut && context.width <= _kTwoPanelChangeWidth;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: !overview && !canShowSidebar ? null : () {
            if (isHomeShortcut) {
              Navigator.maybePop(context);
              return;
            }
            if (nested) Navigator.pop(context);
            if (overview) {
              setFolder(false, null);
            } else {
              showFolderSelector();
            }
          },
          child: child,
        );
      },
    );
  }

  @override
  void initState() {
    super.initState();
    final data = appdata.implicitData['favoriteFolder'];
    if (isHomeShortcut) {
      folder = widget.initialLocalFolder;
    } else if (data is Map && data['name'] is String) {
      folder = data['name'] as String;
      isNetwork = data['isNetwork'] == true;
    }
    if (folder != null &&
        !isNetwork &&
        folder != _localAllFolderLabel &&
        !LocalFavoritesManager().existsFolder(folder!)) {
      folder = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (isHomeShortcut) {
      return Scaffold(
        body: ListenableBuilder(
          listenable: LocalFavoritesManager(),
          builder: (context, _) {
            if (LocalFavoritesManager().counts.containsKey(folder)) {
              return buildBody();
            }
            return CustomScrollView(
              slivers: [
                SliverAppbar(title: Text(folder ?? widget.initialLocalFolder!)),
                SliverFillRemaining(
                  child: Center(child: Text('Favorite folder unavailable'.tl)),
                ),
              ],
            );
          },
        ),
      );
    }
    return IconTheme(
      data: IconThemeData(color: Theme.of(context).colorScheme.secondary),
      child: Stack(
        children: [
          AnimatedPositioned(
            left: context.width <= _kTwoPanelChangeWidth ? -_kLeftBarWidth : 0,
            top: 0,
            bottom: 0,
            duration: const Duration(milliseconds: 200),
            child: (const _LeftBar()).fixWidth(_kLeftBarWidth),
          ),
          Positioned(
            top: 0,
            left: context.width <= _kTwoPanelChangeWidth ? 0 : _kLeftBarWidth,
            right: 0,
            bottom: 0,
            child: buildBody(),
          ),
        ],
      ),
    );
  }

  void showFolderSelector() {
    Navigator.of(App.rootContext).push(PageRouteBuilder(
      barrierDismissible: true,
      fullscreenDialog: true,
      opaque: false,
      barrierColor: Colors.black.toOpacity(0.36),
      pageBuilder: (context, animation, secondary) {
        return Align(
          alignment: Alignment.centerLeft,
          child: Material(
            child: SizedBox(
              width: min(300, context.width - 16),
              child: _LeftBar(
                withAppbar: true,
                favPage: this,
                onSelected: () {
                  context.pop();
                },
              ),
            ),
          ),
        );
      },
      transitionsBuilder: (context, animation, secondary, child) {
        var offset =
            Tween<Offset>(begin: const Offset(-1, 0), end: const Offset(0, 0));
        return SlideTransition(
          position: offset.animate(CurvedAnimation(
            parent: animation,
            curve: Curves.fastOutSlowIn,
          )),
          child: child,
        );
      },
    ));
  }

  Widget buildBody() {
    if (folder == null) {
      return _FavoritesOverview(page: this);
    }
    if (!isNetwork) {
      return _LocalFavoritesPage(
        folder: folder!,
        initialSearch: openLocalSearch,
        key: PageStorageKey("local_$folder"),
      );
    } else {
      var favoriteData = getFavoriteDataOrNull(folder!);
      if (favoriteData == null) {
        folder = null;
        return buildBody();
      } else {
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) setFolder(false, null);
          },
          child: NetworkFavoritePage(favoriteData, key: PageStorageKey("network_$folder")),
        );
      }
    }
  }
}

abstract interface class FolderList {
  void update();

  void updateFolders();
}
