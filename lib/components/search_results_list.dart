import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/res.dart';
import 'package:venera_edge/utils/translations.dart';

/// Search-specific paging keeps restoration isolated from other comic lists.
class SearchResultsList extends StatefulWidget {
  const SearchResultsList({
    super.key,
    required this.header,
    required this.onVisiblePage,
    this.loadPage,
    this.loadNext,
    this.initialPage = 1,
  });
  final Widget header;
  final Future<Res<List<Comic>>> Function(int)? loadPage;
  final Future<Res<List<Comic>>> Function(String?)? loadNext;
  final int initialPage;
  final ValueChanged<int> onVisiblePage;
  @override
  State<SearchResultsList> createState() => _SearchResultsListState();
}

class _SearchResultsListState extends State<SearchResultsList> {
  final _scroll = ScrollController(keepScrollOffset: false);
  final _data = <int, List<Comic>>{};
  final _sections = <int, GlobalKey>{};
  late int _page = math.max(1, widget.initialPage);
  late int _firstPage = _page;
  int? _maxPage;
  String? _next;
  final _seenCursors = <String>{};
  String? _error;
  String? _notice;
  bool _loading = false;
  int _generation = 0;
  int? _reported;
  bool _reportScheduled = false;
  bool _active = true;
  bool get _continuous => appdata.settings['comicListDisplayMode'] != 'paging';
  int _lastPage = 0;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_scheduleReport);
    unawaited(_load(_page));
  }

  @override
  void dispose() {
    _generation++;
    _scroll.dispose();
    super.dispose();
  }

  void _scheduleReport() {
    if (_reportScheduled || !_active) return;
    _reportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reportScheduled = false;
      if (!mounted || !_active) return;
      int? visible;
      if (!_continuous) {
        if (_data.containsKey(_page)) visible = _page;
      } else {
        for (var page = _firstPage; page <= _lastPage; page++) {
          final section = _sections[page]?.currentContext?.findRenderObject();
          if (section is RenderSliver &&
              (section.geometry?.paintExtent ?? 0) > 0) {
            visible = page;
            break;
          }
        }
      }
      if (visible != null && visible != _reported) {
        _reported = visible;
        widget.onVisiblePage(visible);
      }
    });
  }

  Future<void> _load(int requested) async {
    if (_loading || !mounted || _data.containsKey(requested)) return;
    final generation = _generation;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (widget.loadPage != null) {
        var target = requested;
        var result = await widget.loadPage!(target);
        if (!mounted || generation != _generation) return;
        if (result.error) throw result.errorMessage ?? 'Unknown error'.tl;
        final max = result.subData;
        if (max is int && max >= 0) _maxPage = math.max(1, max);
        if (_maxPage != null && target > _maxPage!) {
          target = _maxPage!;
          result = await widget.loadPage!(target);
          if (!mounted || generation != _generation) return;
          if (result.error) throw result.errorMessage ?? 'Unknown error'.tl;
          _notice =
              'The saved page is no longer available. Showing the last page.'
                  .tl;
          if (requested == _page) _page = _firstPage = target;
        }
        _data[target] = result.data;
        _lastPage = math.max(_lastPage, target);
        if (result.data.isEmpty) {
          _maxPage ??= target;
          if (requested > 1) {
            _notice ??= 'No results on this page. Try an earlier page.'.tl;
          }
        }
      } else if (widget.loadNext != null) {
        while (_data[requested] == null &&
            (_maxPage == null || _lastPage < _maxPage!)) {
          final previous = _next;
          final result = await widget.loadNext!(previous);
          if (!mounted || generation != _generation) return;
          if (result.error) throw result.errorMessage ?? 'Unknown error'.tl;
          final next = result.subData;
          if (next != null && next is! String) {
            throw 'Invalid search cursor'.tl;
          }
          if (next != null && _seenCursors.contains(next)) {
            throw 'Search cursor did not advance'.tl;
          }
          _data[++_lastPage] = result.data;
          _next = next as String?;
          if (_next != null) _seenCursors.add(_next!);
          if (next == null) _maxPage = _lastPage;
          if (_lastPage < requested && next != null) setState(() {});
        }
        if (!_data.containsKey(requested)) {
          _page = _firstPage = math.max(1, _lastPage);
          _notice =
              'The saved page is no longer available. Showing the last page.'
                  .tl;
        }
      } else {
        throw 'Search is unavailable'.tl;
      }
    } catch (error) {
      if (!mounted || generation != _generation) return;
      _error = error.toString();
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
        _scheduleReport();
      }
    }
  }

  void _go(int page) {
    if (_loading || page < 1 || (_maxPage != null && page > _maxPage!)) return;
    setState(() {
      _page = page;
      _error = null;
      _notice = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    unawaited(_load(page));
    _scheduleReport();
  }

  Future<void> _jump() async {
    var value = '$_page';
    final page = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Jump to page'.tl),
        content: TextFormField(
          initialValue: value,
          onChanged: (text) => value = text,
          keyboardType: TextInputType.number,
          autofocus: true,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text('Cancel'.tl),
          ),
          FilledButton(
            onPressed: () {
              final page = int.tryParse(value);
              if (page != null &&
                  page > 0 &&
                  (_maxPage == null || page <= _maxPage!)) {
                Navigator.pop(context, page);
              }
            },
            child: Text('Jump'.tl),
          ),
        ],
      ),
    );
    if (mounted && page != null) _go(page);
  }

  Widget _selector() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    child: Row(
      children: [
        OutlinedButton(
          onPressed: !_loading && _page > 1 ? () => _go(_page - 1) : null,
          child: Text('Back'.tl),
        ),
        Expanded(
          child: TextButton(
            onPressed: _loading ? null : _jump,
            child: Text('P@page / @total'.tlParams({
              'page': _page,
              'total': _maxPage ?? '?',
            })),
          ),
        ),
        OutlinedButton(
          onPressed: !_loading && (_maxPage == null || _page < _maxPage!)
              ? () => _go(_page + 1)
              : null,
          child: Text('Next'.tl),
        ),
      ],
    ),
  );

  void _cancel() {
    _generation++;
    setState(() {
      _loading = false;
      _error = 'Restoration cancelled'.tl;
    });
  }

  Widget _pendingPage(int target) {
    if (_error case final String error) {
      return NetworkError(
        withAppbar: false,
        message: error,
        retry: () => _load(target),
        action: target > 1
            ? TextButton(
                onPressed: () {
                  _firstPage = 1;
                  _go(1);
                },
                child: Text('Start from first page'.tl),
              )
            : null,
      );
    }
    final replaying = widget.loadPage == null && target > 1;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const CircularProgressIndicator(),
          if (replaying) ...[
            const SizedBox(height: 16),
            Text(
              'Restoring page @page (@loaded loaded)'.tlParams({
                'page': target,
                'loaded': _lastPage,
              }),
            ),
            TextButton(onPressed: _cancel, child: Text('Cancel'.tl)),
          ],
        ],
      ),
    );
  }

  Widget _pageSection(int page, bool continuous, bool hasMore) {
    return SliverMainAxisGroup(
      key: _sections.putIfAbsent(page, GlobalKey.new),
      slivers: [
        if (continuous)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Row(
                children: [
                  const Expanded(child: Divider()),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Text(
                      'P@page'.tlParams({'page': page}),
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ),
                  const Expanded(child: Divider()),
                ],
              ),
            ),
          ),
        SliverGridComics(
          comics: _data[page]!,
          onLastItemBuild: !hasMore || page != _lastPage || !continuous
              ? null
              : () {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted &&
                        !_loading &&
                        _error == null &&
                        page == _lastPage) {
                      unawaited(_load(page + 1));
                    }
                  });
                },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    _active = ModalRoute.isCurrentOf(context) != false;
    if (!_active) _reported = null;
    _scheduleReport();
    final continuous = _continuous;
    final target = continuous ? _firstPage : _page;
    final ready = _data.containsKey(target);
    final hasMore = _maxPage == null || _lastPage < _maxPage!;
    final showSelector = !continuous && _maxPage != 1;
    return Column(
      children: [
        widget.header,
        if (!ready && showSelector) _selector(),
        if (_notice != null)
          Padding(padding: const EdgeInsets.all(12), child: Text(_notice!)),
        Expanded(
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (_) {
              _scheduleReport();
              return false;
            },
            child: !ready
                ? _pendingPage(target)
                : SmoothCustomScrollView(
                    controller: _scroll,
                    slivers: [
                      if (showSelector) SliverToBoxAdapter(child: _selector()),
                      if (continuous && _firstPage > 1)
                        SliverToBoxAdapter(
                          child: TextButton(
                            onPressed: _loading
                                ? null
                                : () {
                                    _firstPage--;
                                    _go(_firstPage);
                                  },
                            child: Text('Load previous page'.tl),
                          ),
                        ),
                      for (
                        var page = target;
                        page <= (continuous ? _lastPage : target);
                        page++
                      )
                        _pageSection(page, continuous, hasMore),
                      if (showSelector && _data[target]!.length > 6)
                        SliverToBoxAdapter(child: _selector()),
                      if (_loading)
                        const SliverListLoadingIndicator()
                      else if (_error case final String error)
                        SliverToBoxAdapter(
                          child: NetworkError(
                            withAppbar: false,
                            message: error,
                            retry: () => _load(_lastPage + 1),
                          ),
                        )
                      else if (continuous && hasMore)
                        // Also reachable when every comic on this page was filtered.
                        SliverToBoxAdapter(
                          child: TextButton(
                            onPressed: () => _load(_lastPage + 1),
                            child: Text('Next'.tl),
                          ),
                        ),
                    ],
                  ),
          ),
        ),
      ],
    );
  }
}
