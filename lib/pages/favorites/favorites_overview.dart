part of 'favorites_page.dart';

List<FavoriteData> _visibleNetworkFavorites() {
  final keys = (appdata.settings['favorites'] as List)
      .whereType<String>()
      .toSet();
  return keys.map(getFavoriteDataOrNull).whereType<FavoriteData>().toList();
}

class _FavoritesOverview extends StatefulWidget {
  const _FavoritesOverview({required this.page});

  final _FavoritesPageState page;

  @override
  State<_FavoritesOverview> createState() => _FavoritesOverviewState();
}

class _FavoritesOverviewState extends State<_FavoritesOverview> {
  late int columns;

  @override
  void initState() {
    super.initState();
    columns =
        (int.tryParse('${appdata.implicitData['favoritesOverviewColumns']}') ??
                2)
            .clamp(1, 4);
    LocalFavoritesManager().addListener(update);
    ComicSourceManager().addListener(update);
    appdata.settings.addListener(update);
  }

  @override
  void dispose() {
    LocalFavoritesManager().removeListener(update);
    ComicSourceManager().removeListener(update);
    appdata.settings.removeListener(update);
    super.dispose();
  }

  void update() => setState(() {});

  void setColumns(int value) {
    setState(() => columns = value);
    appdata.setImplicitData('favoritesOverviewColumns', value);
    appdata.writeImplicitData();
  }

  Widget header(String title) => SliverPadding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
    sliver: SliverToBoxAdapter(
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    ),
  );

  Widget grid(int count, IndexedWidgetBuilder builder) {
    final textHeight = MediaQuery.textScalerOf(context).scale(16);
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      sliver: SliverGrid.builder(
        itemCount: count,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          mainAxisExtent: columns >= 3
              ? 40 + textHeight * 1.5
              : max(48, 20 + textHeight * 1.5),
          crossAxisSpacing: 4,
          mainAxisSpacing: 4,
        ),
        itemBuilder: builder,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final manager = LocalFavoritesManager();
    final folders = manager.folderNames;
    final network = _visibleNetworkFavorites();
    return SmoothCustomScrollView(
      slivers: [
        SliverAppbar(
          style: context.width < changePoint
              ? AppbarStyle.shadow
              : AppbarStyle.blur,
          leading: widget.page.buildLeading(context),
          title: Text('Overview'.tl),
          actions: [
            IconButton(
              tooltip: 'Search'.tl,
              icon: const Icon(Icons.search),
              onPressed: () => widget.page.setFolder(
                false,
                _localAllFolderLabel,
                search: true,
              ),
            ),
            PopupMenuButton<int>(
              key: const Key('favorites-overview-layout'),
              tooltip: 'Layout'.tl,
              icon: const Icon(Icons.grid_view_outlined),
              initialValue: columns,
              onSelected: setColumns,
              itemBuilder: (context) => [
                for (var i = 1; i <= 4; i++)
                  CheckedPopupMenuItem(
                    value: i,
                    checked: columns == i,
                    child: Text(
                      i == 1 ? '1 column'.tl : '@c columns'.tlParams({'c': i}),
                    ),
                  ),
              ],
            ),
            MenuButton(
              key: const Key('favorites-overview-menu'),
              entries: [
                MenuEntry(
                  icon: Icons.create_new_folder_outlined,
                  text: 'Create Folder'.tl,
                  onClick: newFolder,
                ),
                MenuEntry(
                  icon: Icons.file_open_outlined,
                  text: 'Import from file'.tl,
                  onClick: importFavoriteFolder,
                ),
                if (folders.isNotEmpty) ...[
                  MenuEntry(
                    icon: Icons.upload_file,
                    text: 'Export'.tl,
                    onClick: () => exportFavoriteFolder(),
                  ),
                  MenuEntry(
                    icon: Icons.reorder,
                    text: 'Sort'.tl,
                    onClick: sortFolders,
                  ),
                  MenuEntry(
                    icon: Icons.refresh,
                    text: 'Refresh all favorites'.tl,
                    onClick: updateAllComicsInfo,
                  ),
                ],
              ],
            ),
          ],
        ),
        header('Local'.tl),
        grid(folders.length + 1, (context, i) {
          final all = i == 0;
          final folder = all ? _localAllFolderLabel : folders[i - 1];
          return _OverviewFolderTile(
            key: all
                ? const Key('favorites-overview-all')
                : ValueKey('favorites-overview-local-$folder'),
            title: all
                ? 'All'.tl
                : getFavoriteDataOrNull(folder)?.title ?? folder,
            count: all ? manager.totalComics : manager.folderComics(folder),
            compact: columns >= 3,
            onTap: () => widget.page.setFolder(false, folder),
          );
        }),
        header('Network'.tl),
        if (network.isEmpty)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
            sliver: SliverToBoxAdapter(child: Text('No folders available'.tl)),
          )
        else
          grid(network.length, (context, i) {
            final data = network[i];
            return _OverviewFolderTile(
              key: ValueKey('favorites-overview-network-${data.key}'),
              title: data.title,
              compact: columns >= 3,
              onTap: () => widget.page.setFolder(true, data.key),
            );
          }),
      ],
    );
  }
}

class _OverviewFolderTile extends StatelessWidget {
  const _OverviewFolderTile({
    required super.key,
    required this.title,
    required this.compact,
    required this.onTap,
    this.count,
  });

  final String title;
  final int? count;
  final bool compact;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final icon = Icon(
      count == null ? Icons.folder_special_outlined : Icons.folder_outlined,
      size: 22,
      color: context.colorScheme.primary,
    );
    final label = Text(title, maxLines: 1, overflow: TextOverflow.ellipsis);
    final number = Text(
      '$count',
      style: Theme.of(context).textTheme.labelMedium,
    );
    return Tooltip(
      message: title,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: compact
              ? Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        icon,
                        if (count != null) ...[
                          const SizedBox(width: 4),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: number,
                            ),
                          ),
                        ],
                      ],
                    ),
                    label,
                  ],
                )
              : Row(
                  children: [
                    icon,
                    const SizedBox(width: 8),
                    Expanded(child: label),
                    if (count != null) ...[const SizedBox(width: 4), number],
                  ],
                ),
        ),
      ),
    );
  }
}
