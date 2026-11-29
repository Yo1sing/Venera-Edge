part of 'reader.dart';

class _ReaderScaffold extends StatefulWidget {
  const _ReaderScaffold({required this.child});

  final Widget child;

  @override
  State<_ReaderScaffold> createState() => _ReaderScaffoldState();
}

class _ReaderScaffoldState extends State<_ReaderScaffold> {
  Color get _toolbarColor =>
      (Theme.of(context).popupMenuTheme.color ?? Theme.of(context).cardColor)
          .toOpacity(0.92);

  bool _isOpen = false;
  bool _showPageMargin = false;
  double get _bottomBarHeight => kBottomBarHeight + (_showPageMargin ? 56 : 0);

  Timer? _flashTimer;

  void flashOnPageTurn() {
    final reader = context.reader;
    if (!reader.mode.isGallery ||
        appdata.settings.getReaderSetting(
          reader.cid, reader.type.sourceKey, 'flashWhiteScreenOnPageTurn',
        ) != true) {
      return;
    }
    _flashTimer?.cancel();
    setState(() {
      _flashTimer = Timer(const Duration(milliseconds: 90), () {
        if (mounted) setState(() => _flashTimer = null);
      });
    });
  }

  static const kTopBarHeight = 56.0;

  static const kBottomBarHeight = 105.0;

  bool get isOpen => _isOpen;

  bool get isReversed =>
      context.reader.mode == ReaderMode.galleryRightToLeft ||
      context.reader.mode == ReaderMode.continuousRightToLeft;

  int showFloatingButtonValue = 0;

  var lastValue = 0;

  _ReaderGestureDetectorState? _gestureDetectorState;

  void setFloatingButton(int value) {
    lastValue = showFloatingButtonValue;
    if (value == 0) {
      if (showFloatingButtonValue != 0) {
        showFloatingButtonValue = 0;
        update();
      }
    }
    if (value == 1 && showFloatingButtonValue == 0) {
      showFloatingButtonValue = 1;
      update();
    } else if (value == -1 && showFloatingButtonValue == 0) {
      showFloatingButtonValue = -1;
      update();
    }
  }

  _DragListener? _imageFavoriteDragListener;

  void addDragListener() async {
    if (!mounted) return;
    var readerMode = context.reader.mode;

    // 横向阅读的时候, 如果纵向滑就触发收藏, 纵向阅读的时候, 如果横向滑动就触发收藏
    if (appdata.settings['quickCollectImage'] == 'Swipe') {
      if (_imageFavoriteDragListener == null) {
        double distance = 0;
        _imageFavoriteDragListener = _DragListener(
          onMove: (offset) {
            switch (readerMode) {
              case ReaderMode.continuousTopToBottom:
              case ReaderMode.galleryTopToBottom:
                distance += offset.dx;
              case ReaderMode.continuousLeftToRight:
              case ReaderMode.galleryLeftToRight:
              case ReaderMode.galleryRightToLeft:
              case ReaderMode.continuousRightToLeft:
                distance += offset.dy;
            }
          },
          onEnd: () {
            if (distance.abs() > 150) {
              addImageFavorite();
            }
            distance = 0;
          },
        );
      }
      _gestureDetectorState!.addDragListener(_imageFavoriteDragListener!);
    } else if (_imageFavoriteDragListener != null) {
      _gestureDetectorState!.removeDragListener(_imageFavoriteDragListener!);
    }
  }

  @override
  void initState() {
    sliderFocus.canRequestFocus = false;
    sliderFocus.addListener(() {
      if (sliderFocus.hasFocus) {
        sliderFocus.nextFocus();
      }
    });
    super.initState();
    Future.delayed(const Duration(milliseconds: 200), addDragListener);
  }

  ReaderOrientationSession? _orientation;
  static _ReaderScaffoldState? _systemUiOwner;

  void _applySystemUi() {
    final reader = context.reader;
    final showBars = _isOpen || appdata.settings.getReaderSetting(
      reader.cid, reader.type.sourceKey, 'showSystemStatusBar',
    ) == true;
    SystemChrome.setEnabledSystemUIMode(
      showBars ? SystemUiMode.edgeToEdge : SystemUiMode.immersive,
    );
  }

  void _releaseSystemUi() {
    if (_systemUiOwner != this) return;
    _systemUiOwner = null;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.isCurrentOf(context) ?? true) {
      if (_systemUiOwner != this) {
        _systemUiOwner = this;
        _applySystemUi();
      }
    } else {
      _releaseSystemUi();
    }
    if (App.isAndroid && _orientation == null) {
      final reader = context.reader;
      final session = _orientation = ReaderOrientationSession(
        reader.type.sourceKey,
        reader.cid,
      );
      unawaited(session.open().then((_) {
        if (mounted) update();
      }));
    }
  }

  @override
  void dispose() {
    _releaseSystemUi();
    unawaited(_orientation?.close());
    _flashTimer?.cancel();
    sliderFocus.dispose();
    super.dispose();
  }

  void openOrClose() {
    setState(() {
      _isOpen = !_isOpen;
    });
    if (_systemUiOwner == this) _applySystemUi();
  }

  void update() {
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final isOnChapterCommentsPage = context.reader.isOnChapterCommentsPage;
    final appearance = ReaderAppearance.of(context);
    return Stack(
      children: [
        Positioned.fill(
          child: AbsorbPointer(
            absorbing: context.reader.isPageAnimating,
            child: ColoredBox(color: appearance.background, child: widget.child),
          ),
        ),
        if (appearance.nightOverlay case final color?)
          Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(key: const Key('reader-night-overlay'), color: color),
            ),
          ),
        if (appdata.settings['showPageNumberInReader'] == true && !isOnChapterCommentsPage)
          buildPageInfoText(),
        if (!isOnChapterCommentsPage)
          buildStatusInfo(),
        AnimatedPositioned(
          duration: const Duration(milliseconds: 180),
          right: 16,
          bottom: showFloatingButtonValue == 0 ? -58 : 36,
          child: buildEpChangeButton(),
        ),
        AnimatedPositioned(
          duration: const Duration(milliseconds: 180),
          top: _isOpen ? 0 : -(kTopBarHeight + context.padding.top),
          left: 0,
          right: 0,
          height: kTopBarHeight + context.padding.top,
          child: buildTop(),
        ),
        AnimatedPositioned(
          duration: const Duration(milliseconds: 180),
          bottom: _isOpen
              ? 0
              : -(_bottomBarHeight + MediaQuery.of(context).padding.bottom),
          left: 0,
          right: 0,
          child: buildBottom(),
        ),
        if (_flashTimer != null)
          const Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(key: Key('reader-page-flash'), color: Colors.white),
            ),
          ),
      ],
    );
  }

  Widget buildTop() {
    final epName =
      context.reader.widget.chapters?.titles.elementAtOrNull(
        context.reader.chapter - 1,
      );

    return BlurEffect(
      child: Container(
        padding: EdgeInsets.only(top: context.padding.top),
        decoration: BoxDecoration(
          color: _toolbarColor,
          border: Border(
            bottom: BorderSide(
              color: context.colorScheme.outlineVariant,
              width: 0.5,
            ),
          ),
        ),
        child: Padding(
          padding: EdgeInsets.only(
            left: context.padding.left,
            right: context.padding.right,
          ),
          child: Row(
            children: [
              const SizedBox(width: 8),
              const BackButton(),
              const SizedBox(width: 8),
              Expanded(
                child: epName == null ? Text(
                  context.comicText(context.reader.widget.name),
                  style: ts.s18,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ) : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      context.comicText(context.reader.widget.name),
                      style: ts.s16,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      context.comicText(epName),
                      style: ts.s12,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (shouldShowChapterComments())
                Tooltip(
                  message: "Chapter Comments".tl,
                  child: IconButton(
                    icon: const Icon(Icons.comment),
                    onPressed: openChapterComments,
                  ),
                ),
              IconButton(
                tooltip: 'Reload'.tl,
                icon: const Icon(Icons.refresh),
                onPressed: context.reader.isLoading || context.reader.isOnChapterCommentsPage
                    ? null
                    : context.reader.reloadVisibleImages,
              ),
              Tooltip(
                message: "Settings".tl,
                child: IconButton(
                  icon: const Icon(Icons.settings),
                  onPressed: openSetting,
                ),
              ),
              const SizedBox(width: 8),
            ],
          ),
        ),
      ),
    );
  }

  bool isLiked() {
    return ImageFavoriteManager().has(
      context.reader.cid,
      context.reader.type.sourceKey,
      context.reader.eid,
      context.reader.currentSourcePage,
      context.reader.chapter,
    );
  }

  void addImageFavorite() async {
    try {
      final reader = context.reader;
      final images = reader.images;
      if (images == null || images.isEmpty || reader.isOnChapterCommentsPage) {
        return;
      }
      final ep = reader.chapter;
      final index = await selectImage();
      if (!mounted ||
          index == null ||
          reader.chapter != ep ||
          !identical(reader.images, images) ||
          index < 0 ||
          index >= images.length) {
        return;
      }
      final page = index + 1;
      final id = reader.cid;
      final eid = reader.eid;
      final sourceKey = reader.type.sourceKey;
      final title = reader.history!.title;
      final subTitle = reader.history!.subtitle;
      final maxPage = images.length;
      // Local paths change when a library moves. Rust resolves these pages by
      // source, comic, chapter ID and the one-based source page.
      String keyFor(int i) => images[i].startsWith('file://') ? '' : images[i];
      final imageKey = keyFor(index);
      final tags = reader.widget.tags;
      final author = reader.widget.author;

      final epName =
          reader.widget.chapters?.titles.elementAtOrNull(ep - 1) ?? '';
      var translatedTags = tags.map((e) => e.translateTagsToCN).toList();

      if (ImageFavoriteManager().has(id, sourceKey, eid, page, ep)) {
        if (page == firstPage) {
          showToast(
            message: "The cover cannot be uncollected here".tl,
            context: context,
          );
          return;
        }
        ImageFavoriteManager().deleteImageFavorite([
          ImageFavorite(page, imageKey, null, eid, id, ep, sourceKey, epName),
        ]);
        showToast(
          message: "Uncollected the image".tl,
          context: context,
          seconds: 1,
        );
      } else {
        var imageFavoritesComic =
            ImageFavoriteManager().find(id, sourceKey) ??
            ImageFavoritesComic(
              id,
              [],
              title,
              sourceKey,
              tags,
              translatedTags,
              DateTime.now(),
              author,
              {},
              subTitle,
              maxPage,
            );
        ImageFavorite imageFavorite = ImageFavorite(
          page,
          imageKey,
          null,
          eid,
          id,
          ep,
          sourceKey,
          epName,
        );
        ImageFavoritesEp? imageFavoritesEp = imageFavoritesComic
            .imageFavoritesEp
            .firstWhereOrNull((e) {
              return e.ep == ep;
            });
        if (imageFavoritesEp == null) {
          if (page != firstPage) {
            var copy = imageFavorite.copyWith(
              page: firstPage,
              isAutoFavorite: true,
              imageKey: keyFor(0),
            );
            // 不是第一页的话, 自动塞一个封面进去
            imageFavoritesEp = ImageFavoritesEp(
              eid,
              ep,
              [copy, imageFavorite],
              epName,
              maxPage,
            );
          } else {
            imageFavoritesEp = ImageFavoritesEp(
              eid,
              ep,
              [imageFavorite],
              epName,
              maxPage,
            );
          }
          imageFavoritesComic.imageFavoritesEp.add(imageFavoritesEp);
        } else {
          if (imageFavoritesEp.eid != eid) {
            // 空字符串说明是从pica导入的, 那我们就手动刷一遍保证一致
            if (imageFavoritesEp.eid == "") {
              imageFavoritesEp.eid = eid;
            } else {
              // 避免多章节漫画源的章节顺序发生变化, 如果情况比较多, 做一个以eid为准更新ep的功能
              showToast(
                message:
                    "The chapter order of the comic may have changed, temporarily not supported for collection"
                        .tl,
                context: context,
              );
              return;
            }
          }
          imageFavoritesEp.imageFavorites.add(imageFavorite);
        }

        ImageFavoriteManager().addOrUpdateOrDelete(imageFavoritesComic);
        showToast(
          message: "Successfully collected".tl,
          context: context,
          seconds: 1,
        );
      }
      update();
    } catch (e, stackTrace) {
      Log.error("Image Favorite", e, stackTrace);
      showToast(message: e.toString(), context: context, seconds: 1);
    }
  }

  Widget _spreadOptions(_ReaderState reader) {
    return PopupMenuButton<VoidCallback>(
      key: const Key('reader-spread-options'),
      tooltip: 'Spread layout'.tl,
      icon: const Icon(Icons.menu_book_outlined),
      enabled: reader.canShiftImages,
      onSelected: (apply) => apply(),
      itemBuilder: (_) {
        final chapter = reader.chapter;
        final range = reader.imageLayout.range(reader.page);
        final (start, end) = range;
        VoidCallback apply(String? kind, [int? index]) => () {
          if (!mounted ||
              chapter != reader.chapter ||
              !reader.canShiftImages ||
              range != reader.imageLayout.range(reader.page)) {
            return;
          }
          reader.setSpreadOverride(kind, imageIndex: index);
        };
        return [
          if (end - start == 2)
            CheckedPopupMenuItem(
              value: apply('pair'),
              checked: reader.joinedSpreadPairs.contains(start),
              child: Text('Keep these pages as a spread'.tl),
            ),
          for (var index = start; index < end; index++) ...[
            PopupMenuItem(
              value: apply('spread', index),
              child: Text('${"P@page".tlParams({"page": index + 1})} · '
                  '${"Show image across both pages".tl}'),
            ),
            PopupMenuItem(
              value: apply('page', index),
              child: Text('${"P@page".tlParams({"page": index + 1})} · '
                  '${"Treat image as one page".tl}'),
            ),
          ],
          PopupMenuItem(
            value: apply(null),
            child: Text('Reset spread layout'.tl),
          ),
        ];
      },
    );
  }

  Widget _shiftImageButton(_ReaderState reader, {required bool forward}) {
    final start = reader.imageLayout.range(reader.page).$1;
    final enabled = reader.canShiftImages &&
        (forward ? start < reader.images!.length - 1 : start > 0);
    final vertical = reader.mode == ReaderMode.galleryTopToBottom;
    final icon = vertical
        ? (forward ? Icons.arrow_downward : Icons.arrow_upward)
        : (forward != isReversed ? Icons.arrow_forward : Icons.arrow_back);
    return IconButton(
      key: Key(forward ? 'reader-next-image' : 'reader-previous-image'),
      tooltip: forward ? 'Next image'.tl : 'Previous image'.tl,
      icon: Icon(icon),
      onPressed: enabled ? () => reader.shiftImage(forward ? 1 : -1) : null,
    );
  }

  Widget buildBottom() {
    final reader = context.reader;
    final hasChapterBefore =
        reader.adjacentChapter(reader.chapter, forward: false) != null;
    final hasChapterAfter =
        reader.adjacentChapter(reader.chapter, forward: true) != null;
    // Use maxPage for display (excluding chapter comments page)
    final displayPage = context.reader.page.clamp(1, context.reader.maxPage);
    final pageLabel = 'P@page'.tlParams({'page': displayPage});
    final text = reader.widget.chapters == null
        ? pageLabel
        : '${"E@ep".tlParams({"ep": reader.chapter})} : $pageLabel';

    final buttons = [
      if (reader.twoPageSpread) _spreadOptions(reader),
      if (reader.imagesPerPage > 1) ...[
        _shiftImageButton(reader, forward: false),
        _shiftImageButton(reader, forward: true),
      ],
      IconButton(
        key: const Key('reader-page-margin-button'),
        tooltip: 'Page margin'.tl,
        isSelected: _showPageMargin,
        icon: const Icon(Icons.horizontal_distribute),
        onPressed: () => setState(() => _showPageMargin = !_showPageMargin),
      ),
      Tooltip(
        message: "Collect the image".tl,
        child: IconButton(
          icon: Icon(isLiked() ? Icons.favorite : Icons.favorite_border),
          onPressed: addImageFavorite,
        ),
      ),
      if (App.isDesktop)
        Tooltip(
          message: "${"Full Screen".tl}(F12)",
          child: IconButton(
            icon: const Icon(Icons.fullscreen),
            onPressed: () {
              context.reader.fullscreen();
            },
          ),
        ),
      if (App.isAndroid)
        Tooltip(
          message: "Screen Rotation".tl,
          child: IconButton(
            icon: Icon(switch (_orientation?.mode) {
              ReaderOrientationMode.portrait => Icons.screen_lock_portrait,
              ReaderOrientationMode.landscape => Icons.screen_lock_landscape,
              _ => Icons.screen_rotation,
            }),
            onPressed: () async {
              await _orientation?.rotate();
              if (mounted) update();
            },
          ),
        ),
      Tooltip(
        message: "Auto Page Turning".tl,
        child: IconButton(
          icon: context.reader.autoPageTurningTimer != null
              ? const Icon(Icons.timer)
              : const Icon(Icons.timer_sharp),
          onPressed: () {
            context.reader.autoPageTurning(
              context.reader.cid,
              context.reader.type,
            );
            update();
          },
        ),
      ),
      if (context.reader.widget.chapters != null)
        Tooltip(
          message: "Chapters".tl,
          child: IconButton(
            icon: const Icon(Icons.library_books),
            onPressed: openChapterDrawer,
          ),
        ),
      Tooltip(
        message: "Save Image".tl,
        child: IconButton(
          icon: const Icon(Icons.download),
          onPressed: saveCurrentImage,
        ),
      ),
      Tooltip(
        message: "Share".tl,
        child: IconButton(icon: const Icon(Icons.share), onPressed: share),
      ),
    ];

    Widget child = SizedBox(
      height: _bottomBarHeight,
      child: Column(
        children: [
          if (_showPageMargin) _buildPageMargin(),
          const SizedBox(height: 8),
          Row(
            children: [
              const SizedBox(width: 8),
              IconButton.filledTonal(
                onPressed: () => !isReversed
                    ? hasChapterBefore
                          ? context.reader.toPrevChapter()
                          : context.reader.toPage(1)
                    : hasChapterAfter
                    ? context.reader.toNextChapter()
                    : context.reader.toPage(context.reader.maxPage),
                icon: const Icon(Icons.first_page),
              ),
              Expanded(child: buildSlider()),
              IconButton.filledTonal(
                onPressed: () => !isReversed
                    ? hasChapterAfter
                          ? context.reader.toNextChapter()
                          : context.reader.toPage(context.reader.maxPage)
                    : hasChapterBefore
                    ? context.reader.toPrevChapter()
                    : context.reader.toPage(1),
                icon: const Icon(Icons.last_page),
              ),
              const SizedBox(width: 8),
            ],
          ),
          LayoutBuilder(
            builder: (context, constrains) {
              if (constrains.maxWidth < buttons.length * kMinInteractiveDimension) {
                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(children: buttons),
                );
              }
              final small = (constrains.maxWidth - buttons.length * 50) < 120;
              return Row(
                children: [
                  if (!small)
                    Expanded(
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Container(
                          height: 24,
                          padding: const EdgeInsets.fromLTRB(6, 2, 6, 0),
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.tertiaryContainer,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            text,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ).paddingLeft(16),
                      ),
                    )
                  else
                    const Spacer(),
                  for (var button in buttons)
                    if (!small)
                      button.paddingHorizontal(4)
                    else
                      ...[button, const Spacer()],
                  if (!small)
                    const SizedBox(width: 4),
                ],
              );
            },
          ),
        ],
      ),
    );

    return BlurEffect(
      child: Container(
        decoration: BoxDecoration(
          color: _toolbarColor,
          border: isOpen
              ? Border(
                  top: BorderSide(
                    color: context.colorScheme.outlineVariant,
                    width: 0.5,
                  ),
                )
              : null,
        ),
        padding: EdgeInsets.only(bottom: context.padding.bottom),
        child: Padding(
          padding: EdgeInsets.only(
            left: context.padding.left,
            right: context.padding.right,
          ),
          child: child,
        ),
      ),
    );
  }

  var sliderFocus = FocusNode();

  Widget _buildPageMargin() {
    final reader = context.reader;
    final source = reader.type.sourceKey;
    final specific = appdata.settings.isComicSpecificSettingsEnabled(reader.cid, source);
    final device = !specific && appdata.settings.isDeviceSpecificSettingsEnabled();
    final enabled = ReaderAppearance.of(context).margin != null;
    void setEnabled(bool value) {
      const key = 'readerPageMarginEnabled';
      if (specific) {
        appdata.settings.setReaderSetting(reader.cid, source, key, value);
      } else if (device) {
        appdata.settings.setDeviceReaderSetting(key, value);
      } else {
        appdata.settings[key] = value;
      }
    }
    return SizedBox(
      key: const Key('reader-page-margin-controls'),
      height: 56,
      child: Row(
        children: [
          const SizedBox(width: 16),
          Tooltip(
            message: 'Page margin'.tl,
            child: Switch(
              value: enabled,
              onChanged: (value) {
                setEnabled(value);
                reader.update();
                unawaited(appdata.saveData());
              },
            ),
          ),
          Expanded(
            child: ReaderPageMarginSetting(
              comicId: specific ? reader.cid : null,
              comicSource: specific ? source : null,
              useDeviceSettings: device,
              compact: true,
              onChanged: () {
                if (!enabled) setEnabled(true);
                reader.update();
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget buildSlider() {
    // Clamp page to maxPage (excluding chapter comments page)
    final displayPage = context.reader.page.clamp(1, context.reader.maxPage);
    return CustomSlider(
      focusNode: sliderFocus,
      value: displayPage.toDouble(),
      min: 1,
      max: context.reader.maxPage
          .clamp(displayPage, 1 << 16)
          .toDouble(),
      reversed: isReversed,
      divisions: (context.reader.maxPage - 1).clamp(2, 1 << 16),
      onChanged: (i) {
        context.reader.toPage(i.toInt());
      },
    );
  }

  Widget buildPageInfoText() {
    final chapter = context.reader.chapter;
    final title = context.reader.widget.chapters?.titles.elementAtOrNull(chapter - 1);
    var epName = title == null
        ? 'E@ep'.tlParams({'ep': chapter})
        : context.comicText(title);
    if (epName.length > 8) {
      epName = "${epName.substring(0, 8)}...";
    }
    var pageText = "${context.reader.page}/${context.reader.maxPage}";
    var text = context.reader.widget.chapters != null
        ? "$epName : $pageText"
        : pageText;

    return Positioned(bottom: 13, left: 25, child: _ReaderStatusText(text));
  }

  Widget buildStatusInfo() {
    if (appdata.settings['enableClockAndBatteryInfoInReader']) {
      return Positioned(
        bottom: 13,
        right: 25,
        child: Row(
          children: [
            _ClockWidget(),
            const SizedBox(width: 10),
            _BatteryWidget(),
          ],
        ),
      );
    } else {
      return const SizedBox.shrink();
    }
  }

  void openChapterDrawer() {
    _openSideBar(
      _ChaptersView(context.reader),
      width: 400,
    );
  }

  void saveCurrentImage() async {
    var result = await selectImageToData();
    if (result == null) {
      return;
    }
    var (chapter, imageIndex, data) = result;
    var fileType = detectFileType(data);
    // Save file name: ComicName_EP{chapter}_P{page}.{ext} to avoid conflict.
    // The chapter index of different group is continuous, so we use chapter number is enough.
    var filename =
        "${context.reader.widget.name}_EP${chapter}_P${imageIndex + 1}${fileType.ext}";
    saveFile(data: data, filename: filename);
  }

  void share() async {
    var result = await selectImageToData();
    if (result == null) {
      return;
    }
    var (chapter, imageIndex, data) = result;
    var fileType = detectFileType(data);
    var filename =
        "${context.reader.widget.name}_EP${chapter}_P${imageIndex + 1}${fileType.ext}";
    Share.shareFile(data: data, filename: filename, mime: fileType.mime);
  }

  void openSetting() {
    _openSideBar(
      ReaderSettings(
        comicId: context.reader.cid,
        comicSource: context.reader.type.sourceKey,
        onChanged: (key) {
          if (!mounted) return;
          if (key == "readerMode") {
            context.reader.mode = ReaderMode.fromKey(
              appdata.settings.getReaderSetting(
                context.reader.cid,
                context.reader.type.sourceKey,
                key,
              ),
            );
          }
          if (key == 'readerMode' || key == 'readerWaterfall') {
            setFloatingButton(0);
          }
          if (key == "enableTurnPageByVolumeKey" && context.reader.isCurrentReader) {
            if (appdata.settings.getReaderSetting(
              context.reader.cid,
              context.reader.type.sourceKey,
              key,
            )) {
              context.reader.handleVolumeEvent();
            } else {
              context.reader.stopVolumeEvent();
            }
          }
          if (key == "quickCollectImage") {
            addDragListener();
          }
          if (key == ReaderOrientationBehavior.settingKey) {
            unawaited(_orientation?.changeBehavior());
          }
          if (key == "showChapterComments" || key == "showChapterCommentsAtEnd") {
            update();
          }
          context.reader.update();
        },
      ),
      width: 400,
    );
  }

  void _openSideBar(Widget widget, {double width = 400}) {
    _gestureDetectorState?.ignoreNextTap();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showSideBar(
        context,
        widget,
        width: width,
        dismissible: true,
      ).whenComplete(() {
        _gestureDetectorState?.clearIgnoreNextTap();
      });
    });
  }

  bool shouldShowChapterComments() {
    // Check if chapters exist
    if (context.reader.widget.chapters == null ||
        context.reader.offlineChapters != null) {
      return false;
    }

    // Check if setting is enabled
    var showChapterComments = appdata.settings.getReaderSetting(
      context.reader.cid,
      context.reader.type.sourceKey,
      'showChapterComments',
    );
    if (showChapterComments != true) return false;

    // Check if comic source supports chapter comments
    var source = ComicSource.find(context.reader.type.sourceKey);
    if (source == null || source.chapterCommentsLoader == null) return false;

    return true;
  }

  void openChapterComments() {
    var source = ComicSource.find(context.reader.type.sourceKey);
    if (source == null) return;

    var chapters = context.reader.widget.chapters;
    if (chapters == null) return;

    var chapterIndex = context.reader.chapter - 1;
    var epId = chapters.ids.elementAt(chapterIndex);
    var chapterTitle = chapters.titles.elementAt(chapterIndex);

    showSideBar(
      context,
      ChapterCommentsPage(
        comicId: context.reader.cid,
        epId: epId,
        source: source,
        comicTitle: context.reader.widget.name,
        chapterTitle: chapterTitle,
      ),
    );
  }

  Widget buildEpChangeButton() {
    final extraWidth = context.padding.left + context.padding.right;
    if (context.reader.widget.chapters == null) return const SizedBox();
    switch (showFloatingButtonValue) {
      case 0:
        return Container(
          width: 58 + extraWidth,
          height: 58,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Icon(
            lastValue == 1
                ? Icons.arrow_forward_ios
                : Icons.arrow_back_ios_outlined,
            size: 24,
            color: Theme.of(context).colorScheme.onPrimaryContainer,
          ),
        );
      case -1:
      case 1:
        return SizedBox(
          width: 58 + extraWidth,
          height: 58,
          child: Material(
            color: Theme.of(context).colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(16),
            elevation: 2,
            child: InkWell(
              onTap: () {
                if (showFloatingButtonValue == 1) {
                  context.reader.toNextChapter();
                } else if (showFloatingButtonValue == -1) {
                  context.reader.toPrevChapter();
                }
                setFloatingButton(0);
              },
              borderRadius: BorderRadius.circular(16),
              child: Center(
                child: Icon(
                  _getArrowIcon(
                    isReversed,
                    showFloatingButtonValue,
                  ),
                  size: 24,
                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                ),
              ),
            ),
          ),
        );
    }
    return const SizedBox();
  }

  IconData _getArrowIcon(bool reversed, int value) {
    if (reversed) {
      return value == 1 ? Icons.arrow_back_ios_outlined : Icons.arrow_forward_ios;
    } else {
      return value == 1 ? Icons.arrow_forward_ios : Icons.arrow_back_ios_outlined;
    }
  }

  /// If there is only one image on screen, return it.
  ///
  /// If there are multiple images on screen,
  /// show an overlay to let the user select an image.
  ///
  /// The return value is the index of the selected image.
  Future<int?> selectImage() async {
    final reader = context.reader;
    final controller = reader._imageViewController;
    if (controller is _ContinuousModeState) return reader.page - 1;
    if (controller is! _GalleryModeState) return null;
    final range = controller.getCurrentPageImageRange();
    if (range == null) return null;
    final (start, end) = range;
    if (end - start == 1) return start;
    final location = await _showSelectImageOverlay();
    if (!mounted || location == null || reader._imageViewController != controller) {
      return null;
    }
    return controller.imageIndexAt(location);
  }

  /// Returns the selected image data with its chapter and index.
  Future<(int, int, Uint8List)?> selectImageToData() async {
    var i = await selectImage();
    if (i == null || !mounted) {
      return null;
    }
    final reader = context.reader;
    final chapter = reader.chapter;
    final data = await ImageDownloader.loadOriginal(
      reader.images![i],
      reader.type.comicSource?.key,
      reader.cid,
      reader.eid,
    );
    return mounted ? (chapter, i, data) : null;
  }

  Future<Offset?> _showSelectImageOverlay() {
    if (_isOpen) {
      openOrClose();
    }

    var completer = Completer<Offset?>();

    var overlay = Overlay.of(context);
    OverlayEntry? entry;
    entry = OverlayEntry(
      builder: (context) {
        return Positioned.fill(
          child: _SelectImageOverlayContent(
            onTap: (offset) {
              completer.complete(offset);
              entry!.remove();
            },
            onDispose: () {
              if (!completer.isCompleted) {
                completer.complete(null);
              }
            },
          ),
        );
      },
    );
    overlay.insert(entry);

    return completer.future;
  }
}

class _ReaderStatusText extends StatelessWidget {
  const _ReaderStatusText(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final style = DefaultTextStyle.of(context).style.copyWith(fontSize: 14);
    return Stack(
      children: [
        Text(
          text,
          style: style.copyWith(
            foreground: Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1.4
              ..color = context.colorScheme.onInverseSurface,
          ),
        ),
        Text(text, style: style),
      ],
    );
  }
}

class _BatteryWidget extends StatefulWidget {
  @override
  _BatteryWidgetState createState() => _BatteryWidgetState();
}

class _BatteryWidgetState extends State<_BatteryWidget> {
  late Battery _battery;
  late int _batteryLevel = 100;
  Timer? _timer;
  bool _hasBattery = false;
  BatteryState state = BatteryState.unknown;

  @override
  void initState() {
    super.initState();
    _battery = Battery();
    _checkBatteryAvailability();
  }

  void _checkBatteryAvailability() async {
    try {
      _batteryLevel = await _battery.batteryLevel;
      state = await _battery.batteryState;
      if (_batteryLevel > 0 && state != BatteryState.unknown) {
        setState(() {
          _hasBattery = true;
        });
        _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
          _battery.batteryLevel.then((level) {
            if (_batteryLevel != level) {
              setState(() {
                _batteryLevel = level;
              });
            }
          });
        });
      }
    } catch (_) {
      // ignore
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_hasBattery) {
      return const SizedBox.shrink(); //Empty Widget
    }
    return _batteryInfo(_batteryLevel);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Widget _batteryInfo(int batteryLevel) {
    IconData batteryIcon;
    Color batteryColor = context.colorScheme.onSurface;

    if (state == BatteryState.charging) {
      batteryIcon = Icons.battery_charging_full;
    } else if (batteryLevel >= 96) {
      batteryIcon = Icons.battery_full_sharp;
    } else if (batteryLevel >= 84) {
      batteryIcon = Icons.battery_6_bar_sharp;
    } else if (batteryLevel >= 72) {
      batteryIcon = Icons.battery_5_bar_sharp;
    } else if (batteryLevel >= 60) {
      batteryIcon = Icons.battery_4_bar_sharp;
    } else if (batteryLevel >= 48) {
      batteryIcon = Icons.battery_3_bar_sharp;
    } else if (batteryLevel >= 36) {
      batteryIcon = Icons.battery_2_bar_sharp;
    } else if (batteryLevel >= 24) {
      batteryIcon = Icons.battery_1_bar_sharp;
    } else if (batteryLevel >= 12) {
      batteryIcon = Icons.battery_0_bar_sharp;
    } else {
      batteryIcon = Icons.battery_alert_sharp;
      batteryColor = Colors.red;
    }

    return Row(
      children: [
        Icon(
          batteryIcon,
          size: 16,
          color: batteryColor,
          // Stroke
          shadows: List.generate(9, (index) {
            if (index == 4) {
              return null;
            }
            double offsetX = (index % 3 - 1) * 0.8;
            double offsetY = ((index / 3).floor() - 1) * 0.8;
            return Shadow(
              color: context.colorScheme.onInverseSurface,
              offset: Offset(offsetX, offsetY),
            );
          }).whereType<Shadow>().toList(),
        ),
        _ReaderStatusText('$batteryLevel%'),
      ],
    );
  }
}

class _ClockWidget extends StatefulWidget {
  @override
  _ClockWidgetState createState() => _ClockWidgetState();
}

class _ClockWidgetState extends State<_ClockWidget> {
  late String _currentTime;
  late Timer _timer;

  @override
  void initState() {
    super.initState();
    _currentTime = _getCurrentTime();
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final time = _getCurrentTime();
      if (_currentTime != time) {
        setState(() {
          _currentTime = time;
        });
      }
    });
  }

  String _getCurrentTime() {
    final now = DateTime.now();
    return "${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}";
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _ReaderStatusText(_currentTime);
  }
}

class _SelectImageOverlayContent extends StatefulWidget {
  const _SelectImageOverlayContent({
    required this.onTap,
    required this.onDispose,
  });

  final void Function(Offset) onTap;

  final void Function() onDispose;

  @override
  State<_SelectImageOverlayContent> createState() =>
      _SelectImageOverlayContentState();
}

class _SelectImageOverlayContentState
    extends State<_SelectImageOverlayContent> {
  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) {
        widget.onTap(details.globalPosition);
      },
      child: Container(
        color: Colors.black.withAlpha(50),
        child: Align(
          alignment: Alignment(0, -0.8),
          child: Container(
            width: 232,
            height: 42,
            decoration: BoxDecoration(
              color: Theme.of(context).popupMenuTheme.color ?? Theme.of(context).cardColor,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: context.colorScheme.outlineVariant),
            ),
            child: Row(
              children: [
                const SizedBox(width: 8),
                const Icon(Icons.info_outline),
                const SizedBox(width: 16),
                Text(
                  "Click to select an image".tl,
                  style: TextStyle(
                    fontSize: 16,
                    color: context.colorScheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
