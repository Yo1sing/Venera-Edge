part of 'reader.dart';

class ReaderWithLoading extends StatefulWidget {
  const ReaderWithLoading({
    super.key,
    required this.id,
    required this.sourceKey,
    this.initialChapterId,
    this.initialEp,
    this.initialPage,
  });

  final String id;

  final String sourceKey;

  final String? initialChapterId;

  final int? initialEp;

  final int? initialPage;

  @override
  State<ReaderWithLoading> createState() => _ReaderWithLoadingState();
}

class _ReaderWithLoadingState
    extends LoadingState<ReaderWithLoading, ReaderProps> {
  // Older image favorites only store a chapter number. Prefer their stable
  // source ID when present, even after the source reorders its directory.
  int? _initialChapter(ComicChapters? chapters) {
    final eid = widget.initialChapterId;
    final number = widget.initialEp;
    if (eid == null || eid.isEmpty) return number;
    if (chapters == null) return eid == '0' ? 1 : null;
    final ids = chapters.ids.toList();
    if (number != null &&
        number > 0 &&
        number <= ids.length &&
        ids[number - 1] == eid) {
      return number;
    }
    final index = ids.indexOf(eid);
    return index < 0 ? null : index + 1;
  }

  @override
  Widget buildContent(BuildContext context, ReaderProps data) {
    return Reader(
      type: data.type,
      cid: data.cid,
      name: data.name,
      chapters: data.chapters,
      history: data.history,
      initialChapter: _initialChapter(data.chapters) ?? data.history.ep,
      initialPage: widget.initialPage ?? data.history.page,
      initialChapterGroup:
          widget.initialEp == null && widget.initialChapterId == null
          ? data.history.group
          : null,
      offlineChapters: data.offlineChapters,
      author: data.author,
      tags: data.tags,
    );
  }

  @override
  Future<Res<ReaderProps>> loadData() async {
    final comicSource = ComicSource.find(widget.sourceKey);
    final type = ComicType.fromKey(widget.sourceKey);
    final history = HistoryManager().find(widget.id, type);
    if (comicSource == null || widget.initialChapterId != null) {
      final local = LocalManager().find(widget.id, type);
      if (local != null && !local.isMissing) {
        final available = local.hasChapters
            ? local.availableChapters.map((chapter) => chapter.number).toSet()
            : {1};
        if (widget.initialChapterId == null ||
            available.contains(_initialChapter(local.chapters))) {
          return Res(
            ReaderProps(
              type: type,
              cid: widget.id,
              name: local.title,
              chapters: local.chapters,
              history:
                  history ?? History.fromModel(model: local, ep: 0, page: 0),
              author: local.subtitle,
              tags: local.tags,
              offlineChapters: available,
            ),
          );
        }
      }
    }
    if (comicSource == null) return Res.error('Files missing'.tl);
    final comic = await comicSource.loadComicInfo!(widget.id);
    if (comic.error) return Res.fromErrorRes(comic);
    if (widget.initialChapterId != null &&
        _initialChapter(comic.data.chapters) == null) {
      return Res.error('Chapter not found'.tl);
    }
    return Res(
      ReaderProps(
        type: type,
        cid: widget.id,
        name: comic.data.title,
        chapters: comic.data.chapters,
        history:
            history ?? History.fromModel(model: comic.data, ep: 0, page: 0),
        author: comic.data.findAuthor() ?? '',
        tags: comic.data.plainTags,
      ),
    );
  }
}

class ReaderProps {
  final ComicType type;

  final String cid;

  final String name;

  final ComicChapters? chapters;

  final History history;

  final String author;

  final List<String> tags;

  final Set<int>? offlineChapters;

  const ReaderProps({
    required this.type,
    required this.cid,
    required this.name,
    required this.chapters,
    required this.history,
    required this.author,
    required this.tags,
    this.offlineChapters,
  });
}
