part of 'reader.dart';

Future<List<String>> _loadChapterImages(_ReaderState reader, int chapter) async {
  final chapters = reader.widget.chapters;
  final chapterId = chapters?.ids.elementAtOrNull(chapter - 1);
  if (reader.offlineChapters != null && !reader._validateChapter(chapter)) {
    throw StateError('No downloaded chapters'.tl);
  }
  if (reader.offlineChapters != null ||
      reader.type == ComicType.local ||
      LocalManager().isDownloaded(reader.cid, reader.type, chapter, chapters)) {
    return LocalManager().getImages(
      reader.cid, reader.type, chapterId ?? chapter,
    );
  }

  final session = reader._chapterSession;
  final result = await reader.type.comicSource!.loadComicPages!(
    reader.cid,
    chapterId,
  );
  if (result.error) throw StateError(result.errorMessage ?? 'Error'.tl);
  if (reader.mounted &&
      reader._chapterSession == session &&
      result.data.isNotEmpty) {
    reader._recordChapterLinks(chapter, result.subData);
  }
  return result.data;
}

class _ReaderImages extends StatefulWidget {
  const _ReaderImages({super.key});

  @override
  State<_ReaderImages> createState() => _ReaderImagesState();
}

class _ReaderImagesState extends State<_ReaderImages> {
  String? error;

  bool inProgress = false;
  bool _alignEndOnOpen = false;

  late _ReaderState reader;
  final _prefetches = <StreamSubscription<ImageDownloadProgress>>{};

  @override
  void initState() {
    reader = context.reader;
    reader.isLoading = true;
    super.initState();
  }

  @override
  void dispose() {
    for (final subscription in _prefetches) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }

  void preDownload(int page) {
    if (page <= 0 || page > reader.images!.length) return;
    final imageKey = reader.images![page - 1];
    if (imageKey.startsWith('file://')) return;
    final stream = ImageDownloader.loadComicImage(
      imageKey, reader.type.comicSource?.key, reader.cid, reader.eid,
    );
    late final StreamSubscription<ImageDownloadProgress> subscription;
    subscription = stream.listen(
      null,
      onError: (Object _) {},
      onDone: () => _prefetches.remove(subscription),
    );
    _prefetches.add(subscription);
  }

  Future<void> load() async {
    if (inProgress) return;
    inProgress = true;
    final session = reader._chapterSession;
    try {
      final images = await _loadChapterImages(reader, reader.chapter);
      if (!mounted || session != reader._chapterSession) return;
      if (images.isEmpty) throw StateError('No pages in this chapter'.tl);
      setState(() {
        reader.images = images;
        reader._loadedChapterSession = session;
        reader.isLoading = false;
        inProgress = false;
        _alignEndOnOpen =
            reader._jumpToLastPageOnLoad && reader.mode.isContinuous;
        reader.prepareSpreadLayout();
        reader.updateHistory();
      });
      if (session != 0) context.readerScaffold.flashOnPageTurn();
    } catch (e) {
      if (!mounted || session != reader._chapterSession) return;
      setState(() {
        error = e is StateError ? e.message.toString() : e.toString();
        reader.isLoading = false;
        inProgress = false;
      });
    }
    context.readerScaffold.update();
  }

  @override
  Widget build(BuildContext context) {
    if (reader.isLoading) {
      load();
      return const Center(child: CircularProgressIndicator());
    } else if (error != null) {
      return GestureDetector(
        onTap: () {
          context.readerScaffold.openOrClose();
        },
        child: SizedBox.expand(
          child: NetworkError(
            message: error!,
            retry: () {
              setState(() {
                reader.isLoading = true;
                error = null;
              });
            },
          ),
        ),
      );
    }
    return ReadingTimeTracker(
      comic: reader.widget.history,
      child: _loadedImages(),
    );
  }

  Widget _loadedImages() {
    if (reader.mode.isGallery) {
      var showComments =
          appdata.settings.getReaderSetting(
            reader.cid,
            reader.type.sourceKey,
            'showChapterComments',
          ) ==
          true;
      var showCommentsAtEnd =
          appdata.settings.getReaderSetting(
            reader.cid,
            reader.type.sourceKey,
            'showChapterCommentsAtEnd',
          ) ==
          true;
      return _GalleryMode(
        key: Key(
          '${reader.mode.key}_${reader.imagesPerPage}_${reader.twoPageSpread}_${reader.showSingleImageOnFirstPage()}_${reader.imageGroupingOffset}_${reader.imageGroupingAnchor}_${reader.spreadLayoutRevision}_${showComments}_$showCommentsAtEnd',
        ),
      );
    }
    final alignEnd = _alignEndOnOpen;
    _alignEndOnOpen = false;
    if (reader.waterfallEnabled) {
      return _WaterfallMode(
        key: ValueKey(reader.chapterReadingOrder),
        alignEnd: alignEnd,
      );
    }
    return _ContinuousMode(key: Key(reader.mode.key), alignEnd: alignEnd);
  }
}

class _GalleryMode extends StatefulWidget {
  const _GalleryMode({super.key});

  @override
  State<_GalleryMode> createState() => _GalleryModeState();
}

class _GalleryModeState extends State<_GalleryMode>
    implements _ImageViewController {
  late PageController controller;

  int get preCacheCount => appdata.settings["preloadImageCount"];

  var photoViewControllers = <int, PhotoViewController>{};
  final _unmarginedInitialScales = <int, double>{};
  double? _lastMargin;
  late int _displayedPage;

  late final int _chapterSession;
  final _pendingSpreadSizes = <int, Size>{};
  bool _spreadSizeUpdateScheduled = false;
  Timer? _spreadSizeRetry;
  final _spreadMetadataStreams = <int, (ImageStream, ImageStreamListener)>{};

  void _queueSpreadSize(int index, Size size) {
    if (!mounted || _chapterSession != reader._chapterSession) return;
    if (reader.spreadImageSizes[index] == size ||
        _pendingSpreadSizes[index] == size) {
      return;
    }
    _pendingSpreadSizes[index] = size;
    if (_spreadSizeUpdateScheduled) return;
    _spreadSizeUpdateScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) => _flushSpreadSizes());
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  void _flushSpreadSizes() {
    if (!mounted || _chapterSession != reader._chapterSession) return;
    if (reader.isPageAnimating ||
        (controller.hasClients &&
            controller.position.isScrollingNotifier.value)) {
      _spreadSizeRetry?.cancel();
      _spreadSizeRetry = Timer(
        const Duration(milliseconds: 50),
        _flushSpreadSizes,
      );
      return;
    }
    _spreadSizeUpdateScheduled = false;
    final sizes = Map<int, Size>.of(_pendingSpreadSizes);
    _pendingSpreadSizes.clear();
    if (sizes.isEmpty) return;
    if (reader.applySpreadImageSizes(sizes)) {
      reader.updateHistory();
      context.readerScaffold.update();
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _spreadSizeRetry?.cancel();
    keyRepeatTimer?.cancel();
    for (final (stream, listener) in _spreadMetadataStreams.values) {
      stream.removeListener(listener);
    }
    _spreadMetadataStreams.clear();
    if (identical(reader._imageViewController, this)) {
      reader._imageViewController = null;
    }
    controller.dispose();
    for (final photo in photoViewControllers.values) {
      photo.dispose();
    }
    super.dispose();
  }

  late _ReaderState reader;

  bool get showChapterCommentsAtEnd => reader._shouldShowChapterCommentsAtEnd;

  int get totalImagePages => reader.maxPage;

  int get totalPages => reader.totalPages;

  bool isChapterCommentsPage(int pageIndex) {
    return showChapterCommentsAtEnd && pageIndex == totalImagePages + 1;
  }

  var imageStates = <State<ComicImage>>{};

  bool isLongPressing = false;

  int fingers = 0;

  @override
  void initState() {
    reader = context.reader;
    _chapterSession = reader._chapterSession;
    _displayedPage = reader.page;
    controller = PageController(initialPage: reader.page, keepPage: false);
    reader._imageViewController = this;
    Future.microtask(() {
      if (mounted) context.readerScaffold.setFloatingButton(0);
    });
    super.initState();
  }

  /// Get the range of images for the given page. [page] is 1-based.
  (int start, int end) getPageImagesRange(int page) =>
      reader.imageLayout.range(page);

  /// Get the image indices for current page. Returns null if no images.
  /// Returns a single index if only one image, or a range if multiple images.
  (int, int)? getCurrentPageImageRange() {
    if (reader.images == null ||
        reader.images!.isEmpty ||
        isChapterCommentsPage(reader.page)) {
      return null;
    }
    var (startIndex, endIndex) = getPageImagesRange(reader.page);
    return (startIndex, endIndex);
  }

  void cache(int startPage) {
    for (int i = startPage - 1; i <= startPage + preCacheCount; i++) {
      if (i == startPage ||
          i <= 0 ||
          i > totalPages ||
          isChapterCommentsPage(i)) {
        continue;
      }
      _cachePage(i, i == startPage + 1 || i == startPage - 1);
    }
  }

  void _cachePage(int page, bool shouldPreCache) {
    if (isChapterCommentsPage(page)) return;
    var (startIndex, endIndex) = getPageImagesRange(page);
    for (int i = startIndex; i < endIndex; i++) {
      if (shouldPreCache && reader.twoPageSpread) {
        _precacheSpreadImage(i);
      } else if (shouldPreCache) {
        _precacheImage(i + 1, context);
      } else {
        context.findAncestorStateOfType<_ReaderImagesState>()!.preDownload(i + 1);
      }
    }
  }

  void _precacheSpreadImage(int index) {
    if (_spreadMetadataStreams.containsKey(index)) return;
    final stream = _createImageProvider(
      index + 1,
      context,
    ).resolve(createLocalImageConfiguration(context));
    late final ImageStreamListener listener;
    void release() {
      if (_spreadMetadataStreams[index]?.$2 != listener) return;
      stream.removeListener(listener);
      _spreadMetadataStreams.remove(index);
    }

    listener = ImageStreamListener((info, synchronous) {
      _queueSpreadSize(
        index,
        Size(info.image.width.toDouble(), info.image.height.toDouble()),
      );
      // Match precacheImage's ownership and keep it alive through this frame.
      SchedulerBinding.instance.addPostFrameCallback((_) {
        info.dispose();
        release();
      });
    }, onError: (Object error, StackTrace? stack) => release());
    _spreadMetadataStreams[index] = (stream, listener);
    stream.addListener(listener);
  }

  Widget _buildChapterCommentsPage() {
    var source = ComicSource.find(reader.type.sourceKey);
    var chapters = reader.widget.chapters;
    if (source == null || chapters == null) return const SizedBox();
    var chapterIndex = reader.chapter - 1;
    return _EmbeddedChapterCommentsPage(
      comicId: reader.cid,
      epId: chapters.ids.elementAt(chapterIndex),
      source: source,
      comicTitle: reader.widget.name,
      chapterTitle: chapters.titles.elementAt(chapterIndex),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appearance = ReaderAppearance.of(context);
    final margin = appearance.margin ?? 0;
    final previousMargin = _lastMargin;
    _lastMargin = margin;
    if (previousMargin != null &&
        previousMargin != margin &&
        !reader.twoPageSpread) {
      // Native single-image PhotoViews keep the controller scale across builds.
      // Preserve the user's zoom relative to the new fit-to-screen scale.
      final ratio = (1 - 2 * margin) / (1 - 2 * previousMargin);
      for (final entry in photoViewControllers.entries) {
        final (start, end) = getPageImagesRange(entry.key);
        if (end - start != 1) continue;
        final photo = entry.value;
        final scale = photo.scale;
        final initial = photo.getInitialScale?.call();
        if (scale == null || initial == null) continue;
        _unmarginedInitialScales.putIfAbsent(
          entry.key, () => initial / (1 - 2 * previousMargin),
        );
        photo.updateMultiple(
          scale: scale * ratio, position: photo.position * ratio,
        );
      }
    }
    return LayoutBuilder(
      builder: (context, constraints) =>
          _buildGallery(constraints.biggest, appearance.background, margin),
    );
  }

  Widget _buildGallery(Size viewportSize, Color background, double margin) {
    return Listener(
      onPointerDown: (event) {
        fingers++;
      },
      onPointerUp: (event) {
        fingers--;
      },
      onPointerCancel: (event) {
        fingers--;
      },
      onPointerMove: (event) {
        if (isLongPressing) {
          final photo = photoViewControllers[reader.page];
          if (photo != null) {
            photo.updateMultiple(position: photo.position + event.delta);
          }
        }
      },
      child: PhotoViewGallery.builder(
        backgroundDecoration: BoxDecoration(
          color: background,
        ),
        reverse: reader.mode == ReaderMode.galleryRightToLeft,
        scrollDirection: reader.mode == ReaderMode.galleryTopToBottom
            ? Axis.vertical
            : Axis.horizontal,
        itemCount: totalPages + 2,
        builder: (BuildContext context, int index) {
          if (index == 0 || index == totalPages + 1) {
            return PhotoViewGalleryPageOptions.customChild(
              child: const SizedBox(),
            );
          } else if (isChapterCommentsPage(index)) {
            return PhotoViewGalleryPageOptions.customChild(
              child: _buildChapterCommentsPage(),
            );
          } else {
            var (startIndex, endIndex) = getPageImagesRange(index);
            List<String> pageImages = reader.images!.sublist(
              startIndex,
              endIndex,
            );

            cache(index);

            photoViewControllers[index] ??= PhotoViewController();

            if (!reader.twoPageSpread && pageImages.length == 1) {
              return PhotoViewGalleryPageOptions(
                filterQuality: FilterQuality.medium,
                initialScale: PhotoViewComputedScale.contained * (1 - 2 * margin),
                controller: photoViewControllers[index],
                imageProvider: _createImageProviderFromKey(
                  pageImages[0],
                  context,
                  startIndex + 1,
                ),
                fit: BoxFit.contain,
                errorBuilder: (_, error, s, retry) {
                  return NetworkError(message: error.toString(), retry: retry);
                },
              );
            }

            return PhotoViewGalleryPageOptions.customChild(
              childSize: viewportSize,
              controller: photoViewControllers[index],
              minScale: PhotoViewComputedScale.contained * 1.0,
              maxScale: PhotoViewComputedScale.covered * 10.0,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: viewportSize.width * margin,
                  vertical: viewportSize.height * margin,
                ),
                child: buildPageImages(
                  pageImages,
                  startIndex,
                  singleCover:
                      index == 1 && reader.imageLayout.firstPageCount == 1,
                ),
              ),
            );
          }
        },
        pageController: controller,
        loadingBuilder: (context, event) {
          return PhotoView.customChild(
            childSize: MediaQuery.of(context).size,
            initialScale: PhotoViewComputedScale.contained,
            minScale: PhotoViewComputedScale.contained * 1.0,
            maxScale: PhotoViewComputedScale.covered * 10.0,
            backgroundDecoration: BoxDecoration(
              color: background,
            ),
            child: Center(
              child: SizedBox(
                width: 20.0,
                height: 20.0,
                child: CircularProgressIndicator(
                  backgroundColor: context.colorScheme.surfaceContainerHigh,
                  value: event == null || event.expectedTotalBytes == null
                      ? null
                      : event.cumulativeBytesLoaded / event.expectedTotalBytes!,
                ),
              ),
            ),
          );
        },
        onPageChanged: (i) {
          if (!mounted ||
              !identical(reader._imageViewController, this) ||
              _chapterSession != reader._chapterSession) {
            return;
          }
          if (i == 0) {
            if (reader.isFirstChapterOfGroup ||
                !reader.toPrevChapter(toLastPage: true)) {
              controller.jumpToPage(1);
            }
          } else if (i == totalPages + 1) {
            if (reader.isLastChapterOfGroup || !reader.toNextChapter()) {
              controller.jumpToPage(totalPages);
            }
          } else {
            if (i != _displayedPage) {
              _displayedPage = i;
              context.readerScaffold.flashOnPageTurn();
            }
            reader.setPage(i);
            context.readerScaffold.update();
            // Auto close toolbar when entering chapter comments page
            if (isChapterCommentsPage(i) && context.readerScaffold.isOpen) {
              context.readerScaffold.openOrClose();
            }
          }
          // Remove other pages' controllers to reset their state.
          var keys = photoViewControllers.keys.toList();
          for (var key in keys) {
            if (key != i) {
              photoViewControllers.remove(key);
              _unmarginedInitialScales.remove(key);
            }
          }
        },
      ),
    );
  }

  Widget buildPageImages(
    List<String> images,
    int startIndex, {
    bool singleCover = false,
  }) {
    if (reader.twoPageSpread) {
      return _buildBookSpread(images, startIndex, singleCover: singleCover);
    }
    final axis = reader.mode == ReaderMode.galleryTopToBottom
        ? Axis.vertical
        : Axis.horizontal;
    final reverse = reader.mode == ReaderMode.galleryRightToLeft;
    // Keep the original image index when reversing visual order. Network
    // sources can use that index to resolve an image request.
    final slots = List<int>.generate(
      images.length,
      (i) => reverse ? images.length - 1 - i : i,
    );
    final children = <Widget>[];
    for (var slot = 0; slot < slots.length; slot++) {
      final imageIndex = slots[slot];
      children.add(
        Expanded(
          child: ComicImage(
            key: ValueKey('reader-spread-image-${startIndex + imageIndex + 1}'),
            width: double.infinity,
            height: double.infinity,
            image: _createImageProviderFromKey(
              images[imageIndex],
              context,
              startIndex + imageIndex + 1,
            ),
            fit: BoxFit.contain,
            alignment: slots.length != 2
                ? Alignment.center
                : axis == Axis.vertical
                ? (slot == 0 ? Alignment.bottomCenter : Alignment.topCenter)
                : (slot == 0 ? Alignment.centerRight : Alignment.centerLeft),
            onInit: (state) => imageStates.add(state),
            onDispose: (state) => imageStates.remove(state),
          ),
        ),
      );
    }
    return axis == Axis.vertical
        ? Column(children: children)
        : Row(children: children);
  }

  Widget _buildBookSpread(
    List<String> images,
    int startIndex, {
    required bool singleCover,
  }) {
    var slots = List<int?>.generate(images.length, (i) => i);
    if (slots.length == 1 &&
        !reader.standaloneSpreadImages.contains(startIndex)) {
      slots = singleCover ? [null, 0] : [0, null];
    }
    if (reader.mode == ReaderMode.galleryRightToLeft) {
      slots = slots.reversed.toList();
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final rects = readerSpreadRects(constraints.biggest, [
          for (final slot in slots)
            slot == null ? null : reader.spreadImageSizes[startIndex + slot],
        ]);
        return Stack(
          children: [
            for (var i = 0; i < rects.length; i++)
              Positioned.fromRect(
                rect: rects[i],
                child: slots[i] == null
                    ? const SizedBox.expand(
                        key: ValueKey('reader-spread-blank'),
                      )
                    : ComicImage(
                        key: ValueKey(
                          'reader-spread-image-${startIndex + slots[i]! + 1}',
                        ),
                        image: _createImageProviderFromKey(
                          images[slots[i]!],
                          context,
                          startIndex + slots[i]! + 1,
                        ),
                        width: rects[i].width,
                        height: rects[i].height,
                        fit: BoxFit.contain,
                        onImageSize: (size) =>
                            _queueSpreadSize(startIndex + slots[i]!, size),
                        onInit: imageStates.add,
                        onDispose: imageStates.remove,
                      ),
              ),
          ],
        );
      },
    );
  }

  @override
  Future<void> animateToPage(int page) {
    if ((page - controller.page!.round()).abs() > 1) {
      controller.jumpToPage(page > controller.page! ? page - 1 : page + 1);
    }
    return controller.animateToPage(
      page,
      duration: const Duration(milliseconds: 200),
      curve: Curves.ease,
    );
  }

  @override
  void toPage(int page) {
    controller.jumpToPage(page);
  }

  @override
  void handleDoubleTap(Offset location) {
    if (appdata.settings['quickCollectImage'] == 'DoubleTap') {
      context.readerScaffold.addImageFavorite();
      return;
    }
    final controller = photoViewControllers[reader.page];
    final initial = controller?.getInitialScale?.call();
    if (controller == null || initial == null) return;
    if (reader.twoPageSpread) {
      if ((controller.scale ?? initial) > initial * 1.05) {
        controller.animateScale?.call(initial, Offset.zero);
        return;
      }
      final (start, end) = getPageImagesRange(reader.page);
      final viewport = context.findRenderObject();
      if (end - start == 2 && viewport is RenderBox) {
        for (final imageState in imageStates) {
          final sourceIndex =
              (imageState.widget.image as ReaderImageProvider).page - 1;
          if (sourceIndex < start || sourceIndex >= end) continue;
          final box = imageState.context.findRenderObject();
          if (box is! RenderBox || !box.hasSize) continue;
          if (!box.paintBounds.contains(box.globalToLocal(location))) continue;
          final center = viewport.globalToLocal(
            box.localToGlobal(box.size.center(Offset.zero)),
          );
          reader.focusSourceImage(sourceIndex);
          final target =
              initial * (viewport.size.width / box.size.width).clamp(1.0, 4.0);
          controller.animateScale?.call(
            target,
            (viewport.size.center(Offset.zero) - center) * (target / initial),
          );
          return;
        }
      }
    }
    controller.onDoubleClick?.call();
  }

  @override
  void handleLongPressDown(Offset location) {
    if (!appdata.settings['enableLongPressToZoom'] || fingers != 1) {
      return;
    }
    final photoViewController = photoViewControllers[reader.page];
    final initial = _initialScale();
    if (photoViewController == null || initial == null) return;
    final target = initial * 1.75;
    var size = reader.size;
    Offset zoomPosition;
    if (appdata.settings['longPressZoomPosition'] != 'center') {
      zoomPosition = Offset(
        size.width / 2 - location.dx,
        size.height / 2 - location.dy,
      );
    } else {
      zoomPosition = Offset(0, 0);
    }
    photoViewController.animateScale?.call(target, zoomPosition);
    isLongPressing = true;
  }

  @override
  void handleLongPressUp(Offset location) {
    if (!appdata.settings['enableLongPressToZoom'] || !isLongPressing) {
      return;
    }
    isLongPressing = false;
    final photoViewController = photoViewControllers[reader.page];
    final initial = _initialScale();
    if (initial != null) photoViewController?.animateScale?.call(initial);
  }

  Timer? keyRepeatTimer;

  double? _initialScale() {
    final base = _unmarginedInitialScales[reader.page];
    if (base != null) return base * (1 - 2 * (_lastMargin ?? 0));
    return photoViewControllers[reader.page]?.getInitialScale?.call();
  }

  @override
  void handleKeyEvent(KeyEvent event) {
    bool? forward;
    if (reader.mode == ReaderMode.galleryLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      forward = false;
    } else if (reader.mode == ReaderMode.galleryLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = false;
    } else if (reader.mode == ReaderMode.galleryRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = false;
    }
    if (event is KeyDownEvent) {
      if (keyRepeatTimer != null) {
        keyRepeatTimer!.cancel();
        keyRepeatTimer = null;
      }
      if (forward == true) {
        reader.toPage(reader.page + 1);
      } else if (forward == false) {
        reader.toPage(reader.page - 1);
      }
    }
    if (event is KeyRepeatEvent && keyRepeatTimer == null) {
      keyRepeatTimer = Timer.periodic(
        reader.enablePageAnimation(reader.cid, reader.type)
            ? const Duration(milliseconds: 200)
            : const Duration(milliseconds: 50),
        (timer) {
          if (!mounted) {
            timer.cancel();
            return;
          } else if (forward == true) {
            reader.toPage(reader.page + 1);
          } else if (forward == false) {
            reader.toPage(reader.page - 1);
          }
        },
      );
    }
    if (event is KeyUpEvent && keyRepeatTimer != null) {
      keyRepeatTimer!.cancel();
      keyRepeatTimer = null;
    }
  }

  @override
  bool handleOnTap(Offset location) {
    return false;
  }

  @override
  Future<Uint8List?> getImageByOffset(Offset offset) async {
    final index = imageIndexAt(offset);
    if (index == null) return null;
    final reader = context.reader;
    return ImageDownloader.loadOriginal(
      reader.images![index],
      reader.type.comicSource?.key,
      reader.cid,
      reader.eid,
    );
  }

  int? imageIndexAt(Offset offset) {
    var range = getCurrentPageImageRange();
    if (range == null) return null;

    var (startIndex, endIndex) = range;
    int actualImageCount = endIndex - startIndex;

    if (actualImageCount == 1) {
      return startIndex;
    }

    for (var imageState in imageStates) {
      if ((imageState as _ComicImageState).containsPoint(offset)) {
        final provider = imageState.widget.image as ReaderImageProvider;
        final index = provider.page - 1;
        if (index >= startIndex && index < endIndex) {
          return index;
        }
      }
    }

    return startIndex;
  }
}

const Set<PointerDeviceKind> _kTouchLikeDeviceTypes = <PointerDeviceKind>{
  PointerDeviceKind.touch,
  PointerDeviceKind.mouse,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.unknown,
};

const double _kChangeChapterOffset = 160;

class _ContinuousMode extends StatefulWidget {
  const _ContinuousMode({super.key, required this.alignEnd});

  final bool alignEnd;

  @override
  State<_ContinuousMode> createState() => _ContinuousModeState();
}

class _ContinuousModeState extends State<_ContinuousMode>
    implements _ImageViewController {
  late _ReaderState reader;
  late final bool _alignEndOnOpen;

  var itemScrollController = ItemScrollController();
  var itemPositionsListener = ItemPositionsListener.create();
  var photoViewController = PhotoViewController();
  ScrollController? _scrollController;
  ({Size viewport, double extent})? _lastImageLayout;
  ({int page, double offset})? _resizeAnchor;
  int _resizeGeneration = 0;

  ScrollController get scrollController => _scrollController!;

  int get itemCount => reader.maxPage + 2;

  int listIndex(int page) => page;

  Widget? boundaryItem(int index) =>
      index == 0 || index == itemCount - 1 ? const SizedBox() : null;

  ImageProvider imageAt(int index) => _createImageProvider(index, context);

  bool get swipeToChangeChapter => true;

  bool get _canTurn =>
      _resizeAnchor == null &&
      _scrollController?.hasClients == true &&
      scrollController.position.hasContentDimensions;

  bool get _imagesReady =>
      imageStates.isNotEmpty &&
      imageStates.every(
        (state) =>
            state is _ComicImageState &&
            (state._imageInfo != null || state._lastException != null),
      );

  bool get isAtStart =>
      _canTurn && scrollController.position.extentBefore <= .5 && _imagesReady;
  bool get isAtEnd =>
      _canTurn && scrollController.position.extentAfter <= .5 && _imagesReady;

  bool scrollByViewport({required bool forward}) {
    if (!_canTurn) return false;
    final position = scrollController.position;
    if ((forward ? position.extentAfter : position.extentBefore) <= .5) {
      return false;
    }
    final zoom = photoViewController.scale ?? 1.0;
    final step = position.viewportDimension * .9 / zoom;
    final target = (position.pixels + (forward ? step : -step)).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    _futurePosition = null;
    if (reader.enablePageAnimation(reader.cid, reader.type)) {
      position.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.ease,
      );
    } else {
      position.jumpTo(target);
    }
    return true;
  }

  bool _wasAtEnd = false;
  void _recordEndIfReached() {
    final atEnd = isAtEnd;
    if (atEnd && !_wasAtEnd) reader.updateHistory();
    _wasAtEnd = atEnd;
  }

  var isCTRLPressed = false;
  static var _isMouseScrolling = false;
  var fingers = 0;
  bool disableScroll = false;

  late List<bool> cached;

  int get preCacheCount => appdata.settings["preloadImageCount"];

  /// Whether the user was scrolling the page.
  /// The gesture detector has a delay to detect tap event.
  /// To handle the tap event, we need to know if the user was scrolling before the delay.
  bool delayedIsScrolling = false;

  final imageStates = <State<ComicImage>>{};

  void delayedSetIsScrolling(bool value) {
    Future.delayed(
      const Duration(milliseconds: 300),
      () => delayedIsScrolling = value,
    );
  }

  bool prepareToPrevChapter = false;
  bool prepareToNextChapter = false;
  bool jumpToNextChapter = false;
  bool jumpToPrevChapter = false;

  bool isZoomedIn = false;
  bool isLongPressing = false;

  @override
  void initState() {
    reader = context.reader;
    _alignEndOnOpen = widget.alignEnd;
    reader._imageViewController = this;
    itemPositionsListener.itemPositions.addListener(onPositionChanged);
    cached = List.filled(reader.maxPage + 2, false);
    Future.delayed(
      const Duration(milliseconds: 100),
      () {
        if (mounted) cacheImages(reader.page);
      },
    );
    super.initState();
  }

  @override
  void dispose() {
    itemPositionsListener.itemPositions.removeListener(onPositionChanged);
    _scrollController?.removeListener(onScroll);
    if (identical(reader._imageViewController, this)) {
      reader._imageViewController = null;
    }
    super.dispose();
  }

  void onPositionChanged() {
    if (_resizeAnchor != null ||
        itemPositionsListener.itemPositions.value.isEmpty) {
      return;
    }
    final positions = itemPositionsListener.itemPositions.value;
    var page = positions.first.index;
    // A short final image may fit beneath the previous page at the scroll limit.
    if (reader.isFinalChapter(reader.chapter) &&
        _scrollController?.hasClients == true &&
        scrollController.position.extentAfter <= 0.5 &&
        positions.any((item) => item.index == reader.maxPage &&
            item.itemTrailingEdge > 0 && item.itemTrailingEdge <= 1.001)) {
      page = reader.maxPage;
    }
    page = page.clamp(1, reader.maxPage);
    if (page != reader.page) {
      reader.setPage(page);
      context.readerScaffold.update();
    }
    cacheImages(page);
    _recordEndIfReached();
  }

  double? _futurePosition;

  void smoothTo(double offset) {
    if (HardwareKeyboard.instance.isShiftPressed ||
        _scrollController?.hasClients != true) {
      return;
    }
    var currentLocation = scrollController.position.pixels;
    var old = _futurePosition;
    _futurePosition ??= currentLocation;
    double k = (_futurePosition! - currentLocation).abs() / 1600 + 1;
    final customSpeed = appdata.settings.getReaderSetting(
      context.reader.cid,
      context.reader.type.sourceKey,
      "readerScrollSpeed",
    );
    if (customSpeed is num) {
      k *= customSpeed;
    }
    _futurePosition = _futurePosition! + offset * k;
    var beforeOffset = (_futurePosition! - currentLocation).abs();
    _futurePosition = _futurePosition!.clamp(
      scrollController.position.minScrollExtent,
      scrollController.position.maxScrollExtent,
    );
    var afterOffset = (_futurePosition! - currentLocation).abs();
    if (_futurePosition == old) return;
    var target = _futurePosition!;
    var duration = const Duration(milliseconds: 160);
    if (afterOffset < beforeOffset) {
      duration = duration * (afterOffset / beforeOffset);
      if (duration < Duration(milliseconds: 10)) {
        duration = Duration(milliseconds: 10);
      }
    }
    scrollController
        .animateTo(_futurePosition!, duration: duration, curve: Curves.linear)
        .then((_) {
          if (!mounted || _scrollController?.hasClients != true) return;
          var current = scrollController.position.pixels;
          if (current == target && current == _futurePosition) {
            _futurePosition = null;
          }
        });
  }

  void onPointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      if (!_isMouseScrolling) {
        setState(() {
          _isMouseScrolling = true;
        });
      }
      if (isCTRLPressed) {
        return;
      }
      smoothTo(event.scrollDelta.dy);
    }
  }

  void cacheImages(int current) {
    for (int i = current + 1; i <= current + preCacheCount; i++) {
      if (i <= reader.maxPage && !cached[i]) {
        context.findAncestorStateOfType<_ReaderImagesState>()!.preDownload(i);
        cached[i] = true;
      }
    }
  }

  void onScroll() {
    if (prepareToPrevChapter) {
      jumpToNextChapter = false;
      jumpToPrevChapter =
          scrollController.offset <
          scrollController.position.minScrollExtent - _kChangeChapterOffset;
    } else if (prepareToNextChapter) {
      jumpToNextChapter =
          scrollController.offset >
          scrollController.position.maxScrollExtent + _kChangeChapterOffset;
      jumpToPrevChapter = false;
    }
  }

  bool onScaleUpdate([double? scale]) {
    if (prepareToNextChapter || prepareToPrevChapter) {
      setState(() {
        prepareToPrevChapter = false;
        prepareToNextChapter = false;
      });
      context.readerScaffold.setFloatingButton(0);
    }
    var isZoomedIn = (scale ?? photoViewController.scale) != 1.0;
    if (isZoomedIn != this.isZoomedIn) {
      setState(() {
        this.isZoomedIn = isZoomedIn;
      });
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final appearance = ReaderAppearance.of(context);
    return LayoutBuilder(
      builder: (context, constraints) =>
          _buildImages(constraints.biggest, appearance),
    );
  }

  void _preserveReadingPosition(Size viewport, double crossExtent) {
    final layout = (viewport: viewport, extent: crossExtent);
    final previous = _lastImageLayout;
    _lastImageLayout = layout;
    if (previous == null || layout == previous || previous.extent <= 0) return;
    final vertical = reader.mode == ReaderMode.continuousTopToBottom;
    if (_resizeAnchor == null) {
      final page = reader.page;
      final row = listIndex(page);
      final position = itemPositionsListener.itemPositions.value
          .where((item) => item.index == row).firstOrNull;
      if (position == null) return;
      final main = vertical ? previous.viewport.height : previous.viewport.width;
      _resizeAnchor = (
        page: page,
        offset: position.itemLeadingEdge * main / previous.extent,
      );
    }
    final anchor = _resizeAnchor!;
    final main = vertical ? viewport.height : viewport.width;
    final alignment = main > 0 ? anchor.offset * crossExtent / main : 0.0;
    final generation = ++_resizeGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _resizeGeneration) return;
      if (itemScrollController.isAttached) {
        itemScrollController.jumpTo(
          index: listIndex(anchor.page), alignment: alignment.clamp(0.0, 1.0),
        );
      }
      // The positioned list accepts non-negative alignments. Restore the part
      // of a tall page already above the viewport once its row is laid out.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || generation != _resizeGeneration) return;
        if (alignment < 0 && _scrollController?.hasClients == true) {
          final pos = scrollController.position;
          final target = pos.pixels - alignment * pos.viewportDimension;
          pos.jumpTo(target.clamp(pos.minScrollExtent, pos.maxScrollExtent));
        }
        _resizeAnchor = null;
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    });
  }

  Widget _buildImages(Size viewport, ReaderAppearance appearance) {
    final vertical = reader.mode == ReaderMode.continuousTopToBottom;
    final margin = appearance.margin;
    final crossExtent = vertical && margin == null && appearance.limitImageWidth
        ? math.min(viewport.width, viewport.height * 0.7)
        : (vertical ? viewport.width : viewport.height) * (1 - 2 * (margin ?? 0));
    _preserveReadingPosition(viewport, crossExtent);
    Widget widget = ScrollablePositionedList.builder(
      // Anchoring the row after the image keeps the image's trailing edge in
      // place even when decoding changes its size after the first layout.
      initialScrollIndex: listIndex(reader.page) + (_alignEndOnOpen ? 1 : 0),
      initialAlignment: _alignEndOnOpen ? 1.0 : 0.0,
      itemScrollController: itemScrollController,
      itemPositionsListener: itemPositionsListener,
      scrollControllerCallback: (scrollController) {
        if (_scrollController != null) {
          _scrollController!.removeListener(onScroll);
        }
        _scrollController = scrollController;
        _scrollController!.addListener(onScroll);
      },
      itemCount: itemCount,
      addSemanticIndexes: false,
      scrollDirection: reader.mode == ReaderMode.continuousTopToBottom
          ? Axis.vertical
          : Axis.horizontal,
      reverse: reader.mode == ReaderMode.continuousRightToLeft,
      physics: isCTRLPressed || _isMouseScrolling || disableScroll
          ? const NeverScrollableScrollPhysics()
          : isZoomedIn
          ? const ClampingScrollPhysics()
          : const BouncingScrollPhysics(),
      itemBuilder: (context, index) {
        final boundary = boundaryItem(index);
        if (boundary != null) return boundary;
        final image = imageAt(index);
        return ColoredBox(
          color: appearance.background,
          child: Center(
            child: SizedBox(
              width: vertical ? crossExtent : null,
              height: vertical ? null : crossExtent,
              child: ComicImage(
                key: swipeToChangeChapter
                    ? ValueKey('reader-continuous-image-$index')
                    : ValueKey(image),
                filterQuality: FilterQuality.medium,
                image: image,
                width: vertical ? double.infinity : null,
                height: vertical ? null : double.infinity,
                fit: BoxFit.contain,
                onInit: (state) => imageStates.add(state),
                onDispose: (state) => imageStates.remove(state),
              ),
            ),
          ),
        );
      },
      scrollBehavior: const MaterialScrollBehavior().copyWith(
        scrollbars: false,
        dragDevices: _kTouchLikeDeviceTypes,
      ),
    );

    widget = Stack(
      children: [
        Positioned.fill(child: buildBackground(context)),
        Positioned.fill(child: widget),
      ],
    );

    widget = Listener(
      onPointerDown: (event) {
        fingers++;
        if (fingers > 1 && !disableScroll) {
          setState(() {
            disableScroll = true;
          });
        }
        _futurePosition = null;
        if (_isMouseScrolling) {
          setState(() {
            _isMouseScrolling = false;
          });
        }
      },
      onPointerUp: (event) {
        fingers--;
        if (fingers <= 1 && disableScroll) {
          setState(() {
            disableScroll = false;
          });
        }
        if (fingers == 0) {
          if (jumpToPrevChapter && isAtStart) {
            context.readerScaffold.setFloatingButton(0);
            reader.toPrevChapter(toLastPage: true);
          } else if (jumpToNextChapter && isAtEnd) {
            context.readerScaffold.setFloatingButton(0);
            reader.toNextChapter();
          }
        }
      },
      onPointerCancel: (event) {
        fingers--;
        if (fingers <= 1 && disableScroll) {
          setState(() {
            disableScroll = false;
          });
        }
      },
      onPointerPanZoomUpdate: (event) {
        if (event.scale == 1.0) {
          smoothTo(0 - event.panDelta.dy);
        }
      },
      onPointerMove: (event) {
        Offset value = event.delta;
        if (photoViewController.scale == 1 || fingers != 1) {
          return;
        }
        Offset offset;
        var sp = scrollController.position;
        if (sp.pixels <= sp.minScrollExtent ||
            sp.pixels >= sp.maxScrollExtent) {
          offset = Offset(value.dx, value.dy);
        } else {
          if (reader.mode == ReaderMode.continuousTopToBottom) {
            offset = Offset(value.dx, 0);
          } else {
            offset = Offset(0, value.dy);
          }
        }
        if (isLongPressing) {
          offset += value;
        }
        photoViewController.updateMultiple(
          position: photoViewController.position + offset,
        );
      },
      onPointerSignal: onPointerSignal,
      child: widget,
    );

    widget = NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification is ScrollStartNotification) {
          delayedSetIsScrolling(true);
        } else if (notification is ScrollEndNotification) {
          delayedSetIsScrolling(false);
        }

        var scale = photoViewController.scale ?? 1.0;

        if (swipeToChangeChapter &&
            notification is ScrollUpdateNotification &&
            (scale - 1).abs() < 0.05) {
          if (!scrollController.hasClients) return false;
          if (scrollController.position.pixels <=
                  scrollController.position.minScrollExtent &&
              !reader.isFirstChapterOfGroup) {
            if (!prepareToPrevChapter) {
              jumpToPrevChapter = false;
              jumpToNextChapter = false;
              context.readerScaffold.setFloatingButton(-1);
              setState(() {
                prepareToPrevChapter = true;
              });
            }
          } else if (scrollController.position.pixels >=
                  scrollController.position.maxScrollExtent &&
              !reader.isLastChapterOfGroup) {
            if (!prepareToNextChapter) {
              jumpToPrevChapter = false;
              jumpToNextChapter = false;
              context.readerScaffold.setFloatingButton(1);
              setState(() {
                prepareToNextChapter = true;
              });
            }
          } else {
            context.readerScaffold.setFloatingButton(0);
            if (prepareToPrevChapter || prepareToNextChapter) {
              jumpToPrevChapter = false;
              jumpToNextChapter = false;
              setState(() {
                prepareToPrevChapter = false;
                prepareToNextChapter = false;
              });
            }
          }
        }

        return true;
      },
      child: widget,
    );
    return PhotoView.customChild(
      backgroundDecoration: BoxDecoration(color: appearance.background),
      childSize: viewport,
      minScale: 1.0,
      maxScale: 2.5,
      strictScale: true,
      controller: photoViewController,
      onScaleUpdate: onScaleUpdate,
      child: SizedBox.fromSize(size: viewport, child: widget),
    );
  }

  Widget buildBackground(BuildContext context) {
    return Column(
      children: [
        SizedBox(height: context.padding.top + 16),
        if (prepareToPrevChapter)
          _SwipeChangeChapterProgress(
            controller: scrollController,
            isPrev: true,
          ),
        const Spacer(),
        if (prepareToNextChapter)
          _SwipeChangeChapterProgress(
            controller: scrollController,
            isPrev: false,
          ),
        SizedBox(height: 36),
      ],
    );
  }

  @override
  Future<void> animateToPage(int page) {
    if (!itemScrollController.isAttached) return Future.value();
    return itemScrollController.scrollTo(
      index: listIndex(page),
      duration: const Duration(milliseconds: 200),
      curve: Curves.ease,
    );
  }

  @override
  void handleDoubleTap(Offset location) {
    if (appdata.settings['quickCollectImage'] == 'DoubleTap') {
      context.readerScaffold.addImageFavorite();
      return;
    }
    double target;
    if (photoViewController.scale !=
        photoViewController.getInitialScale?.call()) {
      target = photoViewController.getInitialScale!.call()!;
    } else {
      target = photoViewController.getInitialScale!.call()! * 1.75;
    }
    var size = MediaQuery.of(context).size;
    photoViewController.animateScale?.call(
      target,
      Offset(size.width / 2 - location.dx, size.height / 2 - location.dy),
    );
    onScaleUpdate(target);
  }

  @override
  void handleLongPressDown(Offset location) {
    if (!appdata.settings['enableLongPressToZoom'] || delayedIsScrolling) {
      return;
    }
    double target = photoViewController.getInitialScale!.call()! * 1.75;
    var size = reader.size;
    Offset zoomPosition;
    if (appdata.settings['longPressZoomPosition'] != 'center') {
      zoomPosition = Offset(
        size.width / 2 - location.dx,
        size.height / 2 - location.dy,
      );
    } else {
      zoomPosition = Offset(0, 0);
    }
    photoViewController.animateScale?.call(target, zoomPosition);
    onScaleUpdate(target);
    isLongPressing = true;
  }

  @override
  void handleLongPressUp(Offset location) {
    if (!appdata.settings['enableLongPressToZoom']) {
      return;
    }
    double target = photoViewController.getInitialScale!.call()!;
    photoViewController.animateScale?.call(target);
    onScaleUpdate(target);
    isLongPressing = false;
  }

  @override
  void toPage(int page) {
    if (!itemScrollController.isAttached) return;
    itemScrollController.jumpTo(index: listIndex(page));
    _futurePosition = null;
  }

  @override
  void handleKeyEvent(KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.controlLeft ||
        event.logicalKey == LogicalKeyboardKey.controlRight) {
      setState(() {
        if (event is KeyDownEvent) {
          isCTRLPressed = true;
        } else if (event is KeyUpEvent) {
          isCTRLPressed = false;
        }
      });
    }
    if (event is KeyUpEvent) {
      return;
    }
    bool? forward;
    if (reader.mode == ReaderMode.continuousLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = true;
    } else if (reader.mode == ReaderMode.continuousRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = true;
    } else if (reader.mode == ReaderMode.continuousTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      forward = true;
    } else if (reader.mode == ReaderMode.continuousTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      forward = false;
    } else if (reader.mode == ReaderMode.continuousLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = false;
    } else if (reader.mode == ReaderMode.continuousRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = false;
    }
    if (forward != null) {
      reader.turnPage(forward: forward);
    }
  }

  @override
  bool handleOnTap(Offset location) {
    if (delayedIsScrolling && !isAtStart && !isAtEnd) {
      return true;
    }
    return false;
  }

  @override
  Future<Uint8List?> getImageByOffset(Offset offset) async {
    final image = _imageByOffset(offset);
    if (image == null) return null;
    return ImageDownloader.loadOriginal(
      image.imageKey,
      image.sourceKey,
      image.cid,
      image.eid,
    );
  }

  ReaderImageProvider? _imageByOffset(Offset offset) {
    for (var imageState in imageStates) {
      if ((imageState as _ComicImageState).containsPoint(offset)) {
        return imageState.widget.image as ReaderImageProvider;
      }
    }
    return null;
  }
}

ImageProvider _createImageProviderFromKey(
  String imageKey,
  BuildContext context,
  int page,
) {
  var reader = context.reader;
  return ReaderImageProvider(
    imageKey,
    reader.type.comicSource?.key,
    reader.cid,
    reader.eid,
    page,
    enableResize: reader.mode.isContinuous, // For continuous mode, we need to resize the image to improve performance
  );
}

ImageProvider _createImageProvider(int page, BuildContext context) {
  var reader = context.reader;
  var imageKey = reader.images![page - 1];
  return _createImageProviderFromKey(imageKey, context, page);
}

/// [_precacheImage] is used to precache the image for the given page.
/// The image is cached using the flutter's [precacheImage] method.
/// The image will be downloaded and decoded into memory.
void _precacheImage(int page, BuildContext context) {
  if (page <= 0 || page > context.reader.images!.length) {
    return;
  }
  precacheImage(_createImageProvider(page, context), context);
}

class _SwipeChangeChapterProgress extends StatefulWidget {
  const _SwipeChangeChapterProgress({this.controller, required this.isPrev});

  final ScrollController? controller;

  final bool isPrev;

  @override
  State<_SwipeChangeChapterProgress> createState() =>
      _SwipeChangeChapterProgressState();
}

class _SwipeChangeChapterProgressState
    extends State<_SwipeChangeChapterProgress> {
  double value = 0;

  late final isPrev = widget.isPrev;

  ScrollController? controller;

  @override
  void initState() {
    super.initState();
    if (widget.controller != null) {
      controller = widget.controller;
      controller!.addListener(onScroll);
    }
  }

  @override
  void didUpdateWidget(covariant _SwipeChangeChapterProgress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      controller?.removeListener(onScroll);
      controller = widget.controller;
      controller?.addListener(onScroll);
      if (value != 0) {
        setState(() {
          value = 0;
        });
      }
    }
  }

  @override
  void dispose() {
    super.dispose();
    controller?.removeListener(onScroll);
  }

  void onScroll() {
    var position = controller!.position.pixels;
    var offset = isPrev
        ? controller!.position.minScrollExtent - position
        : position - controller!.position.maxScrollExtent;
    var newValue = offset / _kChangeChapterOffset;
    newValue = newValue.clamp(0.0, 1.0);
    if (newValue != value) {
      setState(() {
        value = newValue;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final msg = widget.isPrev
        ? "Swipe down for previous chapter".tl
        : "Swipe up for next chapter".tl;

    return CustomPaint(
      painter: _ProgressPainter(
        value: value,
        backgroundColor: context.colorScheme.surfaceContainerLow,
        color: context.colorScheme.surfaceContainerHighest,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            widget.isPrev ? Icons.arrow_downward : Icons.arrow_upward,
            color: context.colorScheme.onSurface,
            size: 16,
          ),
          const SizedBox(width: 4),
          Text(msg),
        ],
      ).paddingVertical(6).paddingHorizontal(16),
    );
  }
}

class _ProgressPainter extends CustomPainter {
  final double value;

  final Color backgroundColor;

  final Color color;

  const _ProgressPainter({
    required this.value,
    required this.backgroundColor,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = backgroundColor
      ..style = PaintingStyle.fill;
    canvas.drawRRect(
      RRect.fromLTRBR(0, 0, size.width, size.height, Radius.circular(16)),
      paint,
    );

    paint.color = color;
    canvas.drawRRect(
      RRect.fromLTRBR(
        0,
        0,
        size.width * value,
        size.height,
        Radius.circular(16),
      ),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return oldDelegate is! _ProgressPainter ||
        oldDelegate.value != value ||
        oldDelegate.backgroundColor != backgroundColor ||
        oldDelegate.color != color;
  }
}
