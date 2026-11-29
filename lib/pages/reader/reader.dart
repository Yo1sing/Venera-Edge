library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_memory_info/flutter_memory_info.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/components/chapter_directory.dart';
import 'package:venera_edge/components/custom_slider.dart';
import 'package:venera_edge/components/rich_comment_content.dart';
import 'package:venera_edge/components/window_frame.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/comic_type.dart';
import 'package:venera_edge/foundation/consts.dart';
import 'package:venera_edge/foundation/favorites.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/foundation/image_provider/cached_image.dart';
import 'package:venera_edge/foundation/image_provider/reader_image.dart';
import 'package:venera_edge/foundation/local.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/foundation/res.dart';
import 'package:venera_edge/foundation/read_later.dart';
import 'package:venera_edge/foundation/reader_orientation.dart';
import 'package:venera_edge/network/images.dart';
import 'package:venera_edge/pages/reader/reading_time_tracker.dart';
import 'package:venera_edge/pages/settings/settings_page.dart';
import 'package:venera_edge/utils/chapter_navigation.dart';
import 'package:venera_edge/utils/clipboard_image.dart';
import 'package:venera_edge/utils/data_sync.dart';
import 'package:venera_edge/utils/ext.dart';
import 'package:venera_edge/utils/file_type.dart';
import 'package:venera_edge/utils/io.dart';
import 'package:venera_edge/utils/opencc.dart';
import 'package:venera_edge/utils/reader_appearance.dart';
import 'package:venera_edge/utils/reader_page_layout.dart';
import 'package:venera_edge/utils/reader_spread_geometry.dart';
import 'package:venera_edge/utils/tags_translation.dart';
import 'package:venera_edge/utils/translations.dart';
import 'package:venera_edge/utils/volume.dart';
import 'package:window_manager/window_manager.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';

part 'scaffold.dart';

part 'images.dart';

part 'waterfall.dart';

part 'gesture.dart';

part 'comic_image.dart';

part 'loading.dart';

part 'chapters.dart';

part 'chapter_comments.dart';

extension _ReaderContext on BuildContext {
  _ReaderState get reader => findAncestorStateOfType<_ReaderState>()!;

  _ReaderScaffoldState get readerScaffold =>
      findAncestorStateOfType<_ReaderScaffoldState>()!;
}

class Reader extends StatefulWidget {
  const Reader({
    super.key,
    required this.type,
    required this.cid,
    required this.name,
    required this.chapters,
    this.offlineChapters,
    required this.history,
    this.initialPage,
    this.initialChapter,
    this.initialChapterGroup,
    required this.author,
    required this.tags,
  });

  final ComicType type;

  final String author;

  final List<String> tags;

  final String cid;

  final String name;

  final ComicChapters? chapters;

  /// Original, one-based chapter numbers available in an offline reading session.
  final Set<int>? offlineChapters;

  /// Starts from 1, invalid values equal to 1
  final int? initialPage;

  /// Starts from 1, invalid values equal to 1
  final int? initialChapter;

  /// Starts from 1, invalid values equal to 1
  final int? initialChapterGroup;

  final History history;

  @override
  State<Reader> createState() => _ReaderState();
}

class _ReaderState extends State<Reader>
    with _ReaderLocation, _ReaderWindow, _VolumeListener {
  @override
  void update() {
    if (mounted) setState(() {});
  }

  bool get waterfallEnabled =>
      mode == ReaderMode.continuousTopToBottom &&
      maxChapter > 1 &&
      appdata.settings.getReaderSetting(
            cid,
            type.sourceKey,
            'readerWaterfall',
          ) ==
          true;

  @override
  bool toNextPage() {
    final controller = _imageViewController;
    return controller is _ContinuousModeState
        ? controller.scrollByViewport(forward: true)
        : super.toNextPage();
  }

  @override
  bool toPrevPage() {
    final controller = _imageViewController;
    return controller is _ContinuousModeState
        ? controller.scrollByViewport(forward: false)
        : super.toPrevPage();
  }

  @override
  bool turnPage({required bool forward}) {
    final controller = _imageViewController;
    if (!_hasLoadedChapter || controller == null || isPageAnimating) {
      return false;
    }
    if (forward ? toNextPage() : toPrevPage()) return true;
    // The waterfall loads the next chapter into the same list. A temporary
    // scroll limit, for example during decoding, is not a chapter boundary.
    if (controller is _WaterfallModeState) return false;
    if (controller is _ContinuousModeState &&
        !(forward ? controller.isAtEnd : controller.isAtStart)) {
      return false;
    }
    return forward ? toNextChapter() : toPrevChapter(toLastPage: true);
  }

  @override
  int get maxPage => imageLayout.pageCount;

  Future<void> reloadVisibleImages() async {
    final states = switch (_imageViewController) {
      _GalleryModeState view => view.imageStates,
      _ContinuousModeState view => view.imageStates,
      _ => <State<ComicImage>>{},
    };
    final viewport = context.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return;
    final reloads = <Future<void>>[];
    for (final state in states.whereType<_ComicImageState>()) {
      if (!state.mounted) continue;
      final image = state.context.findRenderObject();
      if (image is! RenderBox || !image.attached || !image.hasSize) continue;
      final bounds = MatrixUtils.transformRect(
        image.getTransformTo(viewport), image.paintBounds,
      );
      if (viewport.paintBounds.overlaps(bounds)) reloads.add(state.reload());
    }
    await Future.wait(reloads);
  }

  ({int count, bool cover, bool spread}) _layoutSettings = (
    count: 1,
    cover: false,
    spread: false,
  );

  bool get twoPageSpread => _layoutSettings.spread;
  bool showSingleImageOnFirstPage() => _layoutSettings.cover;
  int get imagesPerPage => _layoutSettings.count;

  ({int count, bool cover, bool spread}) _readLayoutSettings() {
    final source = type.sourceKey;
    final spread =
        (mode == ReaderMode.galleryLeftToRight ||
            mode == ReaderMode.galleryRightToLeft) &&
        appdata.settings.getReaderSetting(cid, source, 'readerTwoPageSpread') ==
            true;
    final cover =
        appdata.settings.getReaderSetting(
          cid,
          source,
          'showSingleImageOnFirstPage',
        ) ==
        true;
    int count = 1;
    if (spread) {
      count = 2;
    } else if (!mode.isContinuous) {
      count = appdata.settings.getReaderSetting(
        cid,
        source,
        isPortrait
            ? 'readerScreenPicNumberForPortrait'
            : 'readerScreenPicNumberForLandscape',
      );
    }
    return (count: count, cover: cover, spread: spread);
  }

  bool get canShiftImages =>
      _hasLoadedChapter &&
      !isLoading &&
      !isPageAnimating &&
      !isOnChapterCommentsPage &&
      imagesPerPage > 1;

  final spreadImageSizes = <int, Size>{};
  Map<int, String> _spreadOverrides = {};
  int imageGroupingOffset = 0;
  int? imageGroupingAnchor;
  int spreadLayoutRevision = 0;
  int? _preparedChapter;
  int? _requestedSourcePage;
  int _sourcePage = 1;

  /// The original, one-based image to retain when the visible group changes.
  int get currentSourcePage => _sourcePage;

  Set<int> get standaloneSpreadImages => {
    for (final entry in spreadImageSizes.entries)
      if (isWideReaderImage(entry.value) &&
          _spreadOverrides[entry.key] != 'page')
        entry.key,
    for (final entry in _spreadOverrides.entries)
      if (entry.value == 'spread') entry.key,
  };

  Set<int> get joinedSpreadPairs => {
    for (final entry in _spreadOverrides.entries)
      if (entry.value == 'pair') entry.key,
  };

  Object? _layoutKey;
  late ReaderPageLayout _layout;

  ReaderPageLayout get imageLayout {
    final (:count, :cover, :spread) = _layoutSettings;
    final key = (
      images?.length,
      count,
      cover,
      spread,
      imageGroupingOffset,
      imageGroupingAnchor,
      spreadLayoutRevision,
    );
    if (_layoutKey != key) {
      _layoutKey = key;
      _layout = ReaderPageLayout(
        imageCount: images?.length ?? 0,
        imagesPerPage: count,
        singleCover: cover,
        offset: imageGroupingOffset,
        anchor: spread ? imageGroupingAnchor : null,
        standaloneImages: spread ? standaloneSpreadImages : const {},
        joinedPairs: spread ? joinedSpreadPairs : const {},
      );
    }
    return _layout;
  }

  String get _chapterPositionKey =>
      'readerSpreadPosition:${jsonEncode([type.sourceKey, cid, eid])}';

  void _saveChapterPosition() {
    // No layout is prepared for intermediate chapters in the continuous waterfall.
    if (!_hasLoadedChapter || _preparedChapter != chapter) return;
    final key = _chapterPositionKey;
    final old = appdata.implicitData[key];
    if (imagesPerPage <= 1 && old == null) return;
    final position = <String, int>{
      'image': currentSourcePage,
      if (imageGroupingOffset != 0) 'offset': imageGroupingOffset,
      if (imageGroupingAnchor != null) 'anchor': imageGroupingAnchor!,
    };
    if (old is Map && mapEquals(old, position)) return;
    appdata.setImplicitData(key, position);
    appdata.writeImplicitData();
  }

  /// A gallery is built only after its chapter's original images are available.
  void prepareSpreadLayout() {
    _preparedChapter = chapter;
    spreadImageSizes.clear();
    _spreadOverrides = appdata.settings.getSpreadOverrides(
      type.sourceKey,
      cid,
      eid,
    );
    final length = images!.length;
    final saved = appdata.implicitData[_chapterPositionKey];
    final savedOffset = saved is Map ? saved['offset'] : null;
    final savedAnchor = saved is Map ? saved['anchor'] : null;
    final savedImage = saved is Map ? saved['image'] : null;
    imageGroupingOffset = savedOffset is int && savedOffset >= 0
        ? savedOffset
        : 0;
    imageGroupingAnchor =
        savedAnchor is int && savedAnchor >= 0 && savedAnchor < length
        ? savedAnchor
        : null;
    spreadLayoutRevision++;
    _sourcePage = _jumpToLastPageOnLoad
        ? length
        : (_requestedSourcePage ?? (savedImage is int ? savedImage : 1)).clamp(
            1,
            length,
          );
    _requestedSourcePage = null;
    _jumpToLastPageOnLoad = false;
    _page = imageLayout.pageForImage(currentSourcePage);
  }

  void _checkImagesPerPageChange() {
    final previous = _layoutSettings;
    _layoutSettings = _readLayoutSettings();
    if (previous == _layoutSettings || !_hasLoadedChapter) return;
    if (_preparedChapter != chapter) {
      // Continuous reading may already have entered another chapter.
      _requestedSourcePage = currentSourcePage;
      prepareSpreadLayout();
    } else {
      final wasComments = _page > _layout.pageCount;
      spreadLayoutRevision++;
      _page = wasComments && _shouldShowChapterCommentsAtEnd
          ? maxPage + 1
          : imageLayout.pageForImage(currentSourcePage);
    }
    _cancelPageAnimation();
  }

  bool applySpreadImageSizes(Map<int, Size> sizes) {
    if (!twoPageSpread || !_hasLoadedChapter || _preparedChapter != chapter) {
      return false;
    }
    final oldStandalone = standaloneSpreadImages;
    final wasComments = isOnChapterCommentsPage;
    final wasAtEnd = _atBookEnd;
    spreadImageSizes.addAll(sizes);
    if (setEquals(oldStandalone, standaloneSpreadImages)) {
      if (!wasAtEnd && _atBookEnd) updateHistory();
      return false;
    }
    spreadLayoutRevision++;
    _page = wasComments
        ? maxPage + 1
        : imageLayout.pageForImage(currentSourcePage);
    _cancelPageAnimation();
    update();
    return true;
  }

  void focusSourceImage(int index) {
    final (start, end) = imageLayout.range(page);
    if (!twoPageSpread || index < start || index >= end) return;
    _sourcePage = index + 1;
    updateHistory();
  }

  void shiftImage(int delta) {
    if (!canShiftImages) return;
    final layout = imageLayout;
    final start = layout.range(page).$1;
    final target = (start + delta).clamp(0, images!.length - 1);
    if (target == start) return;
    // At the cover, shifting forward first fills the available slots.
    if (start == 0 && delta > 0 && layout.firstPageCount < imagesPerPage) {
      imageGroupingOffset = (imageGroupingOffset + 1) % imagesPerPage;
      imageGroupingAnchor = null;
      _sourcePage = 1;
    } else {
      imageGroupingOffset = target == 0 && layout.singleCover
          ? (imageGroupingOffset + 1) % imagesPerPage
          : layout.offsetForStart(target);
      imageGroupingAnchor = twoPageSpread ? target : null;
      _sourcePage = target + 1;
    }
    _applyManualLayout();
  }

  void setSpreadOverride(String? kind, {int? imageIndex}) {
    if (!twoPageSpread || !canShiftImages) return;
    final (start, end) = imageLayout.range(page);
    final target = imageIndex ?? start;
    if (target < start ||
        target >= end ||
        (kind == 'pair' && end - start != 2) ||
        (kind != null && !const {'pair', 'page', 'spread'}.contains(kind))) {
      return;
    }
    final saved = appdata.settings.getSpreadOverrides(type.sourceKey, cid, eid);
    final overrides = Map.of(saved);
    if (kind == null) {
      for (var index = start; index < end; index++) {
        overrides.remove(index);
      }
      // Auto layout releases the manual alignment as well as the page overrides.
      imageGroupingOffset = 0;
      imageGroupingAnchor = null;
    } else if (kind == 'pair') {
      if (overrides[start - 1] == 'pair') overrides.remove(start - 1);
      overrides.remove(start + 1);
      overrides[start] = kind;
    } else {
      if (overrides[target - 1] == 'pair') overrides.remove(target - 1);
      overrides[target] = kind;
    }
    if (!mapEquals(overrides, saved)) {
      appdata.settings.setSpreadOverrides(type.sourceKey, cid, eid, overrides);
      unawaited(appdata.saveData());
    }
    _spreadOverrides = overrides;
    if (imageIndex != null) _sourcePage = target + 1;
    _applyManualLayout();
  }

  void _applyManualLayout() {
    spreadLayoutRevision++;
    _page = imageLayout.pageForImage(currentSourcePage);
    _saveChapterPosition();
    updateHistory();
    update();
  }

  /// Total pages including chapter comments page (used for internal page control).
  @override
  int get totalPages {
    var pages = maxPage;
    if (_shouldShowChapterCommentsAtEnd) pages++;
    return pages;
  }

  /// Whether the current page is the chapter comments page.
  bool get isOnChapterCommentsPage {
    return _shouldShowChapterCommentsAtEnd && _page > maxPage;
  }

  bool get _shouldShowChapterCommentsAtEnd {
    if (mode != ReaderMode.galleryLeftToRight &&
        mode != ReaderMode.galleryRightToLeft) {
      return false;
    }
    if (widget.chapters == null || widget.offlineChapters != null) return false;
    var source = ComicSource.find(type.sourceKey);
    if (source?.chapterCommentsLoader == null) return false;
    return appdata.settings.getReaderSetting(
              cid,
              type.sourceKey,
              'showChapterComments',
            ) ==
            true &&
        appdata.settings.getReaderSetting(
              cid,
              type.sourceKey,
              'showChapterCommentsAtEnd',
            ) ==
            true;
  }

  @override
  ComicType get type => widget.type;

  @override
  Set<int>? get offlineChapters => widget.offlineChapters;

  @override
  String get cid => widget.cid;

  String get eid => widget.chapters?.ids.elementAtOrNull(chapter - 1) ?? '0';

  List<String>? images;

  late ReaderMode mode;

  bool get isPortrait =>
      MediaQuery.of(context).orientation == Orientation.portrait;

  History? history;

  @override
  bool isLoading = false;

  var focusNode = FocusNode();

  @override
  void initState() {
    // A chapter selected from the contents may have its own saved spread.
    // An explicit history, bookmark or start-over page takes precedence.
    _requestedSourcePage =
        widget.initialPage ?? (widget.initialChapter == null ? 1 : null);
    chapter = widget.initialChapter ?? 1;
    if (chapter < 1) {
      chapter = 1;
    }
    if (widget.initialChapterGroup != null) {
      for (int i = 0; i < (widget.initialChapterGroup! - 1); i++) {
        chapter += widget.chapters!.getGroupByIndex(i).length;
      }
    }
    mode = ReaderMode.fromKey(
      appdata.settings.getReaderSetting(cid, type.sourceKey, 'readerMode'),
    );
    history = widget.history;
    setImageCacheSize();
    Future.delayed(const Duration(milliseconds: 200), () {
      LocalFavoritesManager().onRead(cid, type);
    });
    super.initState();
  }

  @override
  bool isCurrentReader = false;
  bool _wasCovered = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    initReaderWindow();
    final current = ModalRoute.isCurrentOf(context) ?? true;
    if (isCurrentReader != current) {
      isCurrentReader = current;
      if (current) {
        if (appdata.settings.getReaderSetting(
          cid, type.sourceKey, 'enableTurnPageByVolumeKey',
        )) {
          handleVolumeEvent();
        }
        if (_wasCovered) {
          _wasCovered = false;
          unawaited(Future.microtask(_resumeHistory));
        }
      } else {
        _wasCovered = true;
        stopVolumeEvent();
        _flushHistory();
      }
    }
  }

  void setImageCacheSize() async {
    var availableRAM = await MemoryInfo.getFreePhysicalMemorySize();
    if (availableRAM == null) return;
    int maxImageCacheSize;
    if (availableRAM < 1 << 30) {
      maxImageCacheSize = 100 << 20;
    } else if (availableRAM < 2 << 30) {
      maxImageCacheSize = 200 << 20;
    } else if (availableRAM < 4 << 30) {
      maxImageCacheSize = 300 << 20;
    } else {
      maxImageCacheSize = 500 << 20;
    }
    Log.info(
      "Reader",
      "Detect available RAM: $availableRAM, set image cache size to $maxImageCacheSize",
    );
    PaintingBinding.instance.imageCache.maximumSizeBytes = maxImageCacheSize;
  }

  @override
  void dispose() {
    if (isFullscreen) {
      fullscreen();
    }
    if (isCurrentReader) _saveChapterPosition();
    autoPageTurningTimer?.cancel();
    focusNode.dispose();
    stopVolumeEvent();
    _flushHistory();
    unawaited(_historyWrites.then((_) => DataSync().onDataChanged()));
    PaintingBinding.instance.imageCache.maximumSizeBytes = 100 << 20;
    disposeReaderWindow();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _checkImagesPerPageChange();
    return KeyboardListener(
      focusNode: focusNode,
      autofocus: true,
      onKeyEvent: onKeyEvent,
      child: ReaderAppearance.fromSettings(
        context: context,
        comicId: cid,
        sourceKey: type.sourceKey,
        child: Overlay(
          initialEntries: [
            OverlayEntry(
              builder: (context) {
                return _ReaderScaffold(
                  child: _ReaderGestureDetector(
                    child: _ReaderImages(key: ValueKey(_chapterSession)),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  void onKeyEvent(KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.f12 && event is KeyUpEvent) {
      fullscreen();
    }
    _imageViewController?.handleKeyEvent(event);
  }

  @override
  int get maxChapter => widget.chapters?.length ?? 1;

  @override
  void onPageChanged() {
    if (!_hasLoadedChapter) return;
    final (start, end) = imageLayout.range(page.clamp(1, maxPage));
    // Keep the focused half if Flutter reports the same screen a second time.
    if (isOnChapterCommentsPage || _sourcePage <= start || _sourcePage > end) {
      _sourcePage =
          isOnChapterCommentsPage || (!twoPageSpread && page >= maxPage)
          ? images!.length
          : start + 1;
    }
    updateHistory();
  }

  /// Debounce page turns, and finish outgoing writes before resuming a reader.
  Timer? _updateHistoryTimer;
  static Future<void> _historyWrites = Future.value();

  Future<void> _resumeHistory() async {
    await _historyWrites;
    if (!mounted || !isCurrentReader) return;
    final latest = HistoryManager().find(cid, type);
    if (latest != null) {
      history?.readEpisode.addAll(latest.readEpisode);
      if (latest.bookCompleted == true) history?.bookCompleted = true;
    }
    if (_hasLoadedChapter) updateHistory();
  }

  void _persistHistory() {
    final progress = history!;
    _historyWrites = _historyWrites
        .then((_) => HistoryManager().addHistoryAsync(progress))
        .catchError((Object error, StackTrace stack) {
          Log.error('Reader history', error, stack);
        });
  }

  void _flushHistory() {
    if (_updateHistoryTimer?.isActive != true) return;
    _updateHistoryTimer!.cancel();
    _updateHistoryTimer = null;
    _saveChapterPosition();
    _persistHistory();
  }

  int? _loadedChapterSession;
  bool _removedCompletedBook = false;
  bool get _hasLoadedChapter =>
      _loadedChapterSession == _chapterSession && images?.isNotEmpty == true;
  bool get _atBookEnd {
    if (!_hasLoadedChapter || page != maxPage || !isFinalChapter(chapter)) {
      return false;
    }
    if (mode.isContinuous) {
      final controller = _imageViewController;
      return controller is _ContinuousModeState && controller.isAtEnd;
    }
    if (!twoPageSpread || currentSourcePage == images!.length) return true;
    // A provisional last pair can split into two screens when its images decode.
    final start = imageLayout.range(page).$1;
    return _spreadOverrides[start] == 'pair' ||
        (spreadImageSizes.containsKey(start) &&
            spreadImageSizes.containsKey(start + 1));
  }

  void updateHistory() {
    if (!_hasLoadedChapter || !isCurrentReader) return;
    if (!_removedCompletedBook &&
        _atBookEnd &&
        appdata.settings.getReaderSetting(
              cid,
              type.sourceKey,
              'removeReadLaterOnComplete',
            ) ==
            true) {
      ReadLaterManager().remove(cid, type);
      _removedCompletedBook = true;
    }
    if (history != null) {
      history!.page = currentSourcePage;
      history!.maxPage = images?.length ?? 1;
      if (_hasLoadedChapter) {
        history!.bookCompleted = history!.bookCompleted == true || _atBookEnd;
      }
      if (widget.chapters?.isGrouped ?? false) {
        int g = 0;
        int c = chapter;
        while (c > widget.chapters!.getGroupByIndex(g).length) {
          c -= widget.chapters!.getGroupByIndex(g).length;
          g++;
        }
        history!.readEpisode.add('${g + 1}-$c');
        history!.ep = c;
        history!.group = g + 1;
      } else {
        history!.readEpisode.add(chapter.toString());
        history!.ep = chapter;
        history!.group = null;
      }
      history!.time = DateTime.now();
      _updateHistoryTimer?.cancel();
      _updateHistoryTimer = Timer(const Duration(seconds: 1), () {
        _saveChapterPosition();
        _persistHistory();
        _updateHistoryTimer = null;
      });
    }
  }

  @override
  void beforeChapterChange({required bool resume}) {
    _saveChapterPosition();
    _requestedSourcePage = resume ? null : 1;
  }

  ChapterReadingOrder get chapterReadingOrder =>
      ChapterReadingOrder.forComic(cid, type.sourceKey);

  final _chapterLinks = <int, ChapterNavigation>{};

  String _directionKey(String? group) =>
      'chapterReadingDirection:${jsonEncode([type.sourceKey, cid, group])}';

  void _recordChapterLinks(int number, Object? links) {
    final chapters = widget.chapters;
    if (chapters == null) return;
    final navigation = ChapterNavigation.fromLinks(chapters, number, links);
    if (navigation == null) {
      _chapterLinks.remove(number);
      return;
    }
    _chapterLinks[number] = navigation;
    final descending = navigation.descendingFrom(number);
    if (descending == null) return;
    final group = ChapterNavigation.groupRange(chapters, number);
    final key = _directionKey(group.name);
    if (appdata.implicitData[key] != descending) {
      appdata.setImplicitData(key, descending);
      appdata.writeImplicitData();
    }
  }

  void chapterReadingOrderChanged() {
    _cancelPageAnimation();
    update();
  }

  bool get isFirstChapterOfGroup =>
      adjacentChapter(chapter, forward: false) == null;

  bool get isLastChapterOfGroup =>
      adjacentChapter(chapter, forward: true) == null;

  @override
  int? adjacentChapter(int from, {required bool forward}) =>
      _neighbour(from, forward: forward, available: offlineChapters);

  int? _neighbour(int from, {required bool forward, Set<int>? available}) {
    final chapters = widget.chapters;
    if (chapters == null) return null;
    final order = chapterReadingOrder;
    final links = order == ChapterReadingOrder.automatic
        ? _chapterLinks[from]
        : null;
    final range = ChapterNavigation.groupRange(chapters, from);
    if (links != null) {
      final target = forward ? links.next : links.previous;
      if (target == null || available == null || available.contains(target)) {
        return target;
      }
    }
    final descending =
        order == ChapterReadingOrder.reverse ||
        order == ChapterReadingOrder.automatic &&
            appdata.implicitData[_directionKey(range.name)] == true;
    return ChapterNavigation.adjacent(
      range,
      from,
      forward: forward,
      descending: descending,
      available: available,
    );
  }

  bool isFinalChapter(int number) {
    final chapters = widget.chapters;
    if (chapters == null) return number == 1;
    final range = ChapterNavigation.groupRange(chapters, number);
    return number >= range.first &&
        number <= range.last &&
        range.last == maxChapter &&
        _neighbour(number, forward: true) == null;
  }

  /// Get the size of the reader.
  /// The size is not always the same as the size of the screen.
  Size get size {
    var renderBox = context.findRenderObject() as RenderBox;
    return renderBox.size;
  }
}

abstract mixin class _VolumeListener {
  bool turnPage({required bool forward});

  VolumeListener? volumeListener;

  void onDown() {
    turnPage(forward: true);
  }

  void onUp() {
    turnPage(forward: false);
  }

  void handleVolumeEvent() {
    if (!App.isAndroid) {
      // Currently only support Android
      return;
    }
    if (volumeListener != null) {
      volumeListener?.cancel();
    }
    volumeListener = VolumeListener(onDown: onDown, onUp: onUp)..listen();
  }

  void stopVolumeEvent() {
    if (volumeListener != null) {
      volumeListener?.cancel();
      volumeListener = null;
    }
  }
}

abstract mixin class _ReaderLocation {
  bool get isCurrentReader;
  int _page = 1;
  int? _pendingPage;
  int _chapterSession = 0;

  /// Flag to indicate that the page should jump to the last page after images are loaded.
  bool _jumpToLastPageOnLoad = false;

  int get page => _page;

  set page(int value) {
    _page = value;
    onPageChanged();
  }

  int chapter = 1;

  int get maxPage;

  /// Total pages including chapter comments page (for internal page control).
  int get totalPages;

  int get maxChapter;

  bool get isLoading;

  String get cid;

  ComicType get type;

  void update();

  bool enablePageAnimation(String cid, ComicType type) => appdata.settings
      .getReaderSetting(cid, type.sourceKey, 'enablePageAnimation');

  _ImageViewController? _imageViewController;

  void onPageChanged();

  void setPage(int page) {
    // Prevent page change during animation
    if (_animationCount > 0 && _pendingPage != null && page != _pendingPage) {
      return;
    }
    this.page = page;
  }

  bool _validatePage(int page) {
    return page >= 1 && page <= totalPages;
  }

  /// Returns true if the page is changed
  bool toNextPage() {
    return toPage(page + 1);
  }

  /// Returns true if the page is changed
  bool toPrevPage() {
    return toPage(page - 1);
  }

  int _animationCount = 0;
  int _navigationId = 0;

  void _cancelPageAnimation() {
    _navigationId++;
    _animationCount = 0;
    _pendingPage = null;
  }

  bool toPage(int page) {
    final controller = _imageViewController;
    if (isLoading || controller == null) return false;
    if (_validatePage(page)) {
      if (page == this.page && page != 1 && page != totalPages) {
        return false;
      }
      final hasAnimation = enablePageAnimation(cid, type);
      if (hasAnimation) {
        _pendingPage = page;
        _animationCount++;
        update();
        final navigation = _navigationId;
        controller.animateToPage(page).whenComplete(() {
          if (navigation != _navigationId) return;
          _animationCount--;
          if (_pendingPage == page) {
            _pendingPage = null;
          }
          if (identical(controller, _imageViewController) &&
              controller is _WaterfallModeState) {
            controller.onPositionChanged();
          }
          update();
        });
      } else {
        this.page = page;
        update();
        controller.toPage(page);
      }
      return true;
    }
    return false;
  }

  bool get isPageAnimating => _animationCount > 0;

  Set<int>? get offlineChapters;

  bool _validateChapter(int chapter) {
    return chapter >= 1 &&
        chapter <= maxChapter &&
        (offlineChapters?.contains(chapter) ?? true);
  }

  int? adjacentChapter(int from, {required bool forward});

  /// Returns true if the chapter is changed
  bool toNextChapter() {
    final next = adjacentChapter(chapter, forward: true);
    return next != null && toChapter(next, resume: false);
  }

  /// Returns true if the chapter is changed
  /// If [toLastPage] is true, the page will be set to the last page of the previous chapter.
  bool toPrevChapter({bool toLastPage = false}) {
    final previous = adjacentChapter(chapter, forward: false);
    return previous != null &&
        toChapter(previous, toLastPage: toLastPage, resume: false);
  }

  void beforeChapterChange({required bool resume});

  bool toChapter(int c, {bool toLastPage = false, bool resume = true}) {
    if (_validateChapter(c) && !isLoading) {
      beforeChapterChange(resume: resume);
      _cancelPageAnimation();
      _chapterSession++;
      chapter = c;
      _page = 1;
      _jumpToLastPageOnLoad = toLastPage;
      update();
      return true;
    }
    return false;
  }

  Timer? autoPageTurningTimer;

  void autoPageTurning(String cid, ComicType type) {
    if (autoPageTurningTimer != null) {
      autoPageTurningTimer!.cancel();
      autoPageTurningTimer = null;
    } else {
      int interval = appdata.settings.getReaderSetting(
        cid,
        type.sourceKey,
        'autoPageTurningInterval',
      );
      autoPageTurningTimer = Timer.periodic(Duration(seconds: interval), (
        timer,
      ) {
        if (!isCurrentReader) return;
        final controller = _imageViewController;
        if (controller is _ContinuousModeState) {
          if (!toNextPage() && controller.isAtEnd) timer.cancel();
        } else {
          if (page == maxPage) timer.cancel();
          toNextPage();
        }
        if (!timer.isActive) autoPageTurningTimer = null;
      });
    }
  }
}

mixin class _ReaderWindow {
  bool isFullscreen = false;

  late WindowFrameController windowFrame;

  bool _isInit = false;

  void initReaderWindow() {
    if (!App.isDesktop || _isInit) return;
    windowFrame = WindowFrame.of(App.rootContext);
    windowFrame.addCloseListener(onWindowClose);
    _isInit = true;
  }

  void fullscreen() async {
    if (!App.isDesktop) return;
    await windowManager.hide();
    await windowManager.setFullScreen(!isFullscreen);
    await windowManager.show();
    isFullscreen = !isFullscreen;
    WindowFrame.of(App.rootContext).setWindowFrame(!isFullscreen);
  }

  bool onWindowClose() {
    if (Navigator.of(App.rootContext).canPop()) {
      Navigator.of(App.rootContext).pop();
      return false;
    } else {
      return true;
    }
  }

  void disposeReaderWindow() {
    if (!App.isDesktop) return;
    windowFrame.removeCloseListener(onWindowClose);
  }
}

enum ReaderMode {
  galleryLeftToRight('galleryLeftToRight'),
  galleryRightToLeft('galleryRightToLeft'),
  galleryTopToBottom('galleryTopToBottom'),
  continuousTopToBottom('continuousTopToBottom'),
  continuousLeftToRight('continuousLeftToRight'),
  continuousRightToLeft('continuousRightToLeft');

  final String key;

  bool get isGallery => key.startsWith('gallery');

  bool get isContinuous => key.startsWith('continuous');

  const ReaderMode(this.key);

  static ReaderMode fromKey(String key) {
    for (var mode in values) {
      if (mode.key == key) {
        return mode;
      }
    }
    return galleryLeftToRight;
  }
}

abstract interface class _ImageViewController {
  void toPage(int page);

  Future<void> animateToPage(int page);

  void handleDoubleTap(Offset location);

  void handleLongPressDown(Offset location);

  void handleLongPressUp(Offset location);

  void handleKeyEvent(KeyEvent event);

  /// Returns true if the event is handled.
  bool handleOnTap(Offset location);

  Future<Uint8List?> getImageByOffset(Offset offset);

}
