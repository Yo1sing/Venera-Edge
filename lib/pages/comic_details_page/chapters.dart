part of 'comic_page.dart';

class _ComicChapters extends StatefulWidget {
  const _ComicChapters({
    required this.comicId,
    required this.sourceKey,
    required this.chapters,
    required this.history,
    required this.onRead,
  });

  final String comicId;
  final String sourceKey;
  final ComicChapters chapters;
  final History? history;
  final ValueChanged<int> onRead;

  @override
  State<_ComicChapters> createState() => _ComicChaptersState();
}

class _ComicChaptersState extends State<_ComicChapters> {
  bool showAll = false;

  @override
  Widget build(BuildContext context) {
    final chapters = widget.chapters;
    final titles = chapters.titles.toList();
    final groups = chapterDirectoryGroups(
      chapters,
      widget.comicId,
      widget.sourceKey,
    );
    if (groups.isEmpty) return const SliverToBoxAdapter();

    Widget directory(ChapterDirectoryGroup group, {TabController? tabs}) {
      return SliverLayoutBuilder(
        builder: (context, constraints) {
          final columns = math.max(
            1,
            ((constraints.crossAxisExtent - 16) / 200).ceil(),
          );
          final count = showAll
              ? group.numbers.length
              : math.min(columns * 8, group.numbers.length);
          final radius = BorderRadius.circular(chapters.isGrouped ? 12 : 16);
          return SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(
                child: ListTile(
                  title: Text('Chapters'.tl),
                  trailing: ChapterOrderControls(
                    comicId: widget.comicId,
                    sourceKey: widget.sourceKey,
                    onChanged: () => setState(() {}),
                  ),
                ),
              ),
              if (tabs != null) ...[
                SliverToBoxAdapter(
                  child: AppTabBar(
                    withUnderLine: false,
                    controller: tabs,
                    tabs: [
                      for (final item in groups)
                        Tab(text: context.comicText(item.name!)),
                    ],
                  ),
                ),
                const SliverPadding(padding: EdgeInsets.only(top: 8)),
              ],
              SliverGrid(
                gridDelegate: const SliverGridDelegateWithFixedHeight(
                  maxCrossAxisExtent: 250,
                  itemHeight: 48,
                ),
                delegate: SliverChildBuilderDelegate((context, i) {
                  final number = group.numbers[i];
                  final read = widget.history?.readEpisode;
                  final visited =
                      read?.contains(number.toString()) == true ||
                      (chapters.isGrouped &&
                          read?.contains(
                                '${group.groupIndex + 1}-${number - group.offset}',
                              ) ==
                              true);
                  return Padding(
                    padding: const EdgeInsets.all(4),
                    child: Material(
                      color: Theme.of(context).cardColor,
                      borderRadius: radius,
                      child: InkWell(
                        onTap: () => widget.onRead(number),
                        borderRadius: radius,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          child: Center(
                            child: Text(
                              context.comicText(titles[number - 1]),
                              maxLines: 1,
                              textAlign: TextAlign.center,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: visited
                                    ? context.colorScheme.outline
                                    : null,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }, childCount: count),
              ).sliverPadding(const EdgeInsets.symmetric(horizontal: 8)),
              if (count < group.numbers.length)
                SliverToBoxAdapter(
                  child: Align(
                    alignment: Alignment.center,
                    child: TextButton.icon(
                      icon: const Icon(Icons.arrow_drop_down),
                      onPressed: () => setState(() => showAll = true),
                      label: Text("${'Show all'.tl} (${group.numbers.length})"),
                    ).paddingTop(12),
                  ),
                ),
              const SliverToBoxAdapter(child: Divider()),
            ],
          );
        },
      );
    }

    if (!chapters.isGrouped) return directory(groups.first);
    final lastGroup = groups.indexWhere(
      (group) => group.groupIndex + 1 == widget.history?.group,
    );
    return DefaultTabController(
      length: groups.length,
      initialIndex: math.max(0, lastGroup),
      child: Builder(
        builder: (context) {
          final tabs = DefaultTabController.of(context);
          return ListenableBuilder(
            listenable: tabs,
            builder: (context, _) => directory(groups[tabs.index], tabs: tabs),
          );
        },
      ),
    );
  }
}
