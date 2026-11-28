part of 'reader.dart';

class _ChaptersView extends StatefulWidget {
  const _ChaptersView(this.reader);

  final _ReaderState reader;

  @override
  State<_ChaptersView> createState() => _ChaptersViewState();
}

class _ChaptersViewState extends State<_ChaptersView> {
  bool desc = false;

  late final ScrollController _scrollController;
  late final List<int> numbers;

  var downloaded = <String>[];

  @override
  void initState() {
    super.initState();
    numbers = [
      for (var i = 1; i <= widget.reader.maxChapter; i++)
        if (widget.reader._validateChapter(i)) i,
    ];
    final epIndex = numbers.indexOf(widget.reader.chapter) - 1;
    _scrollController = ScrollController(
      initialScrollOffset: (epIndex * 48.0 + 52).clamp(0, double.infinity),
    );
    var local = LocalManager().find(widget.reader.cid, widget.reader.type);
    if (local != null) {
      downloaded = local.downloadedChapters;
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    var chapters = widget.reader.widget.chapters!;
    var current = widget.reader.chapter - 1;
    return Scaffold(
      body: SmoothCustomScrollView(
        controller: _scrollController,
        slivers: [
          SliverAppbar(
            style: AppbarStyle.shadow,
            title: Text("Chapters".tl),
            actions: [
              Tooltip(
                message: "Click to change the order".tl,
                child: TextButton.icon(
                  icon: Icon(
                    !desc ? Icons.arrow_upward : Icons.arrow_downward,
                    size: 18,
                  ),
                  label: Text(!desc ? "Ascending".tl : "Descending".tl),
                  onPressed: () {
                    setState(() {
                      desc = !desc;
                    });
                  },
                ),
              ),
            ],
          ),
          SliverList(
            delegate: SliverChildBuilderDelegate((context, index) {
              if (desc) {
                index = numbers.length - 1 - index;
              }
              index = numbers[index] - 1;
              var chapter = chapters.titles.elementAt(index);
              return _ChapterListTile(
                onTap: () {
                  widget.reader.toChapter(index + 1);
                  Navigator.of(context).pop();
                },
                title: chapter,
                isActive: current == index,
                isDownloaded: downloaded.contains(
                  chapters.ids.elementAt(index),
                ),
              );
            }, childCount: numbers.length),
          ),
        ],
      ),
    );
  }
}

class _GroupedChaptersView extends StatefulWidget {
  const _GroupedChaptersView(this.reader);

  final _ReaderState reader;

  @override
  State<_GroupedChaptersView> createState() => _GroupedChaptersViewState();
}

class _GroupedChaptersViewState extends State<_GroupedChaptersView>
    with SingleTickerProviderStateMixin {
  ComicChapters get chapters => widget.reader.widget.chapters!;

  late final TabController tabController;

  late final ScrollController _scrollController;

  late final String initialGroupName;
  final groupNumbers = <String, List<int>>{};
  late final titles = chapters.titles.toList();
  late final ids = chapters.ids.toList();

  var downloaded = <String>[];

  @override
  void initState() {
    super.initState();
    var number = 0;
    for (final group in chapters.groups) {
      final numbers = <int>[];
      for (var i = 0; i < chapters.getGroup(group).length; i++) {
        number++;
        if (widget.reader._validateChapter(number)) numbers.add(number);
      }
      if (numbers.isNotEmpty || widget.reader.offlineChapters == null) {
        groupNumbers[group] = numbers;
      }
    }
    initialGroupName = groupNumbers.entries
        .firstWhere((entry) => entry.value.contains(widget.reader.chapter))
        .key;
    tabController = TabController(
      length: groupNumbers.length,
      vsync: this,
      initialIndex: groupNumbers.keys.toList().indexOf(initialGroupName),
    );
    final epIndexAtGroup = groupNumbers[initialGroupName]!.indexOf(
      widget.reader.chapter,
    );
    _scrollController = ScrollController(
      initialScrollOffset: (epIndexAtGroup * 48.0).clamp(0, double.infinity),
    );
    var local = LocalManager().find(widget.reader.cid, widget.reader.type);
    if (local != null) {
      downloaded = local.downloadedChapters;
    }
  }

  @override
  void dispose() {
    tabController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Appbar(title: Text("Chapters".tl)),
        AppTabBar(
          controller: tabController,
          tabs: groupNumbers.keys.map((e) => Tab(text: e)).toList(),
        ),
        Expanded(
          child: TabViewBody(
            controller: tabController,
            children: groupNumbers.keys.map(buildGroup).toList(),
          ),
        ),
      ],
    );
  }

  Widget buildGroup(String groupName) {
    final numbers = groupNumbers[groupName]!;
    return SmoothCustomScrollView(
      controller: initialGroupName == groupName ? _scrollController : null,
      slivers: [
        SliverList(
          delegate: SliverChildBuilderDelegate((context, index) {
            final i = numbers[index];
            return _ChapterListTile(
              onTap: () {
                widget.reader.toChapter(i);
                context.pop();
              },
              title: titles[i - 1],
              isActive: widget.reader.chapter == i,
              isDownloaded: downloaded.contains(ids[i - 1]),
            );
          }, childCount: numbers.length),
        ),
      ],
    );
  }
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
            Text(
              title,
              style: isActive
                  ? ts.withColor(context.colorScheme.primary).bold.s16
                  : ts.s16,
            ),
            const Spacer(),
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
