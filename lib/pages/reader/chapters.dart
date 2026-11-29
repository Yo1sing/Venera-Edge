part of 'reader.dart';

class _ChaptersView extends StatefulWidget {
  const _ChaptersView(this.reader);

  final _ReaderState reader;

  @override
  State<_ChaptersView> createState() => _ChaptersViewState();
}

class _ChaptersViewState extends State<_ChaptersView>
    with SingleTickerProviderStateMixin {
  _ReaderState get reader => widget.reader;
  late final chapters = reader.widget.chapters!;
  late final titles = chapters.titles.toList();
  late final ids = chapters.ids.toList();
  late final Set<String> downloaded;
  late List<ChapterDirectoryGroup> groups;
  late final int initialGroup;
  TabController? tabs;
  late final ScrollController scroll;

  List<ChapterDirectoryGroup> _groups() => chapterDirectoryGroups(
    chapters,
    reader.cid,
    reader.type.sourceKey,
    allowed: reader.offlineChapters,
  );

  @override
  void initState() {
    super.initState();
    groups = _groups();
    final activeGroup = groups.indexWhere(
      (g) => g.numbers.contains(reader.chapter),
    );
    initialGroup = math.max(0, activeGroup);
    if (chapters.isGrouped && groups.isNotEmpty) {
      tabs = TabController(
        length: groups.length,
        vsync: this,
        initialIndex: initialGroup,
      );
    }
    final activeRow = groups.isEmpty
        ? -1
        : groups[initialGroup].numbers.indexOf(reader.chapter);
    scroll = ScrollController(
      initialScrollOffset: math.max(0, activeRow * 48.0),
    );
    final local = LocalManager().find(reader.cid, reader.type);
    downloaded = local?.downloadedChapters.toSet() ?? {};
  }

  @override
  void dispose() {
    tabs?.dispose();
    scroll.dispose();
    super.dispose();
  }

  Widget _chapterRow(ChapterDirectoryGroup group, int row) {
    final number = group.numbers[row];
    return _ChapterListTile(
      title: context.comicText(titles[number - 1]),
      isDownloaded: downloaded.contains(ids[number - 1]),
      isActive: reader.chapter == number,
      onTap: () {
        reader.toChapter(number);
        Navigator.of(context).pop();
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final actions = [
      ChapterOrderControls(
        comicId: reader.cid,
        sourceKey: reader.type.sourceKey,
        onChanged: () => setState(() => groups = _groups()),
        onReadingOrderChanged: reader.chapterReadingOrderChanged,
      ),
    ];
    if (tabs == null) {
      return Scaffold(
        body: SmoothCustomScrollView(
          controller: scroll,
          slivers: [
            SliverAppbar(
              style: AppbarStyle.shadow,
              title: Text('Chapters'.tl),
              actions: actions,
            ),
            if (groups.isNotEmpty) _list(groups.first),
          ],
        ),
      );
    }
    return Column(
      children: [
        Appbar(title: Text('Chapters'.tl), actions: actions),
        AppTabBar(
          controller: tabs!,
          tabs: [
            for (final group in groups) Tab(text: context.comicText(group.name!)),
          ],
        ),
        Expanded(
          child: TabViewBody(
            controller: tabs!,
            children: [
              for (final (i, group) in groups.indexed)
                SmoothCustomScrollView(
                  controller: i == initialGroup ? scroll : null,
                  slivers: [_list(group)],
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _list(ChapterDirectoryGroup group) => SliverList(
    delegate: SliverChildBuilderDelegate(
      (context, index) => _chapterRow(group, index),
      childCount: group.numbers.length,
    ),
  );
}

class _ChapterListTile extends StatelessWidget {
  const _ChapterListTile({
    required this.title,
    required this.isActive,
    required this.isDownloaded,
    required this.onTap,
  });

  final String title;

  final bool isActive;

  final bool isDownloaded;

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: isActive
                  ? context.colorScheme.primary
                  : Colors.transparent,
              width: 4,
            ),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: isActive
                    ? ts.withColor(context.colorScheme.primary).bold.s16
                    : ts.s16,
              ),
            ),
            if (isDownloaded)
              Icon(
                Icons.download_done_rounded,
                color: context.colorScheme.secondary,
              ),
          ],
        ),
      ),
    );
  }
}
