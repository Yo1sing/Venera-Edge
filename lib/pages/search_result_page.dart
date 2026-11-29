import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/components/components.dart';
import 'package:venera_edge/components/search_results_list.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/global_state.dart';
import 'package:venera_edge/foundation/search_history.dart';
import 'package:venera_edge/pages/search_page.dart';
import 'package:venera_edge/utils/ext.dart';
import 'package:venera_edge/utils/search_options.dart';
import 'package:venera_edge/utils/tags_translation.dart';
import 'package:venera_edge/utils/translations.dart';

class SearchResultPage extends StatefulWidget {
  const SearchResultPage({
    super.key,
    required this.text,
    required this.sourceKey,
    this.options,
    this.historyEntry,
  });

  final String text;

  final String sourceKey;

  final List<String>? options;

  final SearchHistoryEntry? historyEntry;

  @override
  State<SearchResultPage> createState() => _SearchResultPageState();
}

class _SearchResultPageState extends State<SearchResultPage> {
  late SearchBarController controller;

  late String sourceKey;

  late List<String> options;

  late String text;
  int _initialPage = 1;
  int _revision = 0;
  String? _identity;

  void _remember() {
    final source = ComicSource.find(sourceKey);
    if (source?.searchPageData == null) return;
    final definitions = source!.searchPageData!.searchOptions ?? [];
    final entry = SearchHistoryEntry(
      keyword: text,
      sourceKey: sourceKey,
      sourceName: source.name,
      options: options,
      labels: searchOptionLabels(definitions, options, sourceKey),
      schema: searchOptionsSchema(definitions),
      page: _initialPage,
    );
    _identity = entry.identity;
    appdata.rememberSearch(entry);
  }

  OverlayEntry? get suggestionOverlay => suggestionsController.entry;

  late _SuggestionsController suggestionsController;

  void search(String keyword) {
    if (keyword.trim().isEmpty) return;
    suggestionsController.remove();
    setState(() {
      text = checkAutoLanguage(keyword.trim());
      controller.currentText = text;
      _initialPage = 1;
      _revision++;
      _remember();
    });
  }

  void onChanged(String s) {
    if (ComicSource.find(sourceKey)?.enableTagsSuggestions != true) {
      return;
    }
    suggestionsController.findSuggestions();
    if (suggestionOverlay != null) {
      if (suggestionsController.suggestions.isEmpty) {
        suggestionsController.remove();
      } else {
        suggestionsController.updateWidget();
      }
    } else if (suggestionsController.suggestions.isNotEmpty) {
      suggestionsController.entry = OverlayEntry(
        builder: (context) {
          return Positioned(
            top: context.padding.top + 56,
            left: 0,
            right: 0,
            bottom: 0,
            child: Material(
              child: _Suggestions(controller: suggestionsController),
            ),
          );
        },
      );
      Overlay.of(context).insert(suggestionOverlay!);
    }
  }

  @override
  void dispose() {
    Future.microtask(() {
      suggestionsController.remove();
    });
    unawaited(appdata.flushSearchProgress());
    super.dispose();
  }

  String checkAutoLanguage(String text) {
    var setting = appdata.settings["autoAddLanguageFilter"] ?? 'none';
    if (setting == 'none') {
      return text;
    }
    var searchSource = sourceKey;
    // TODO: Move it to a better place
    const enabledSources = ['nhentai', 'ehentai'];
    if (!enabledSources.contains(searchSource)) {
      return text;
    }
    if (!text.contains('language:')) {
      return '$text language:$setting';
    }
    return text;
  }

  @override
  void initState() {
    super.initState();
    sourceKey = widget.sourceKey;
    text = widget.historyEntry == null
        ? checkAutoLanguage(widget.text)
        : widget.text;
    controller = SearchBarController(currentText: text, onSearch: search);
    options = List.of(
      widget.historyEntry?.options ?? widget.options ?? const [],
    );
    _initialPage = widget.historyEntry?.page ?? 1;
    final changed = validateOptions();
    if (changed && widget.historyEntry != null) {
      _initialPage = 1;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          context.showMessage(
            message:
                'Search options have changed. Using current defaults from page 1.'
                    .tl,
          );
        }
      });
    }
    _remember();
    suggestionsController = _SuggestionsController(controller, sourceKey);
  }

  bool validateOptions() {
    final source = ComicSource.find(sourceKey);
    if (source?.searchPageData == null) return false;
    final definitions = source!.searchPageData!.searchOptions ?? [];
    final valid = validatedSearchOptions(definitions, options);
    final changed =
        valid == null ||
        (widget.historyEntry != null &&
            widget.historyEntry!.schema != searchOptionsSchema(definitions));
    options = changed ? defaultSearchOptions(definitions) : valid;
    return changed;
  }

  @override
  Widget build(BuildContext context) {
    final source = ComicSource.find(sourceKey)?.searchPageData;
    final identity = _identity;
    if (source == null || identity == null) {
      return Scaffold(
        appBar: AppBar(title: Text(text)),
        body: Center(
          child: Text(
            'This search source is unavailable. Choose another source.'.tl,
          ),
        ),
      );
    }
    final keyword = text;
    final selectedOptions = List<String>.of(options);
    final loadPage = source.loadPage;
    final loadNext = source.loadNext;
    return Scaffold(
      body: SearchResultsList(
        key: ValueKey((_revision, appdata.settings['comicListDisplayMode'])),
        initialPage: _initialPage,
        onVisiblePage: (page) {
          _initialPage = page;
          appdata.updateSearchPage(identity, page);
        },
        header: AppSearchBar(
          controller: controller,
          onChanged: onChanged,
          action: buildAction(),
        ),
        loadPage: loadPage == null
            ? null
            : (page) => loadPage(keyword, page, selectedOptions),
        loadNext: loadNext == null
            ? null
            : (next) => loadNext(keyword, next, selectedOptions),
      ),
    );
  }

  Widget buildAction() {
    return Tooltip(
      message: "Settings".tl,
      child: IconButton(
        icon: const Icon(Icons.tune),
        onPressed: () async {
          if (suggestionOverlay != null) {
            suggestionsController.remove();
          }

          final selection = await showDialog<(String, List<String>)>(
            context: context,
            useRootNavigator: true,
            builder: (context) {
              return _SearchSettingsDialog(state: this);
            },
          );
          if (!mounted || selection == null) return;
          final (target, selectedOptions) = selection;
          if (sourceKey == target && options.isEqualTo(selectedOptions)) return;
          sourceKey = target;
          options = selectedOptions;
          suggestionsController = _SuggestionsController(controller, target);
          search(controller.text.trim().isEmpty ? text : controller.text);
        },
      ),
    );
  }
}

class _SuggestionsController {
  _SuggestionsState? _state;

  final SearchBarController controller;

  final String sourceKey;

  OverlayEntry? entry;

  void updateWidget() {
    _state?.update();
  }

  void remove() {
    entry?.remove();
    entry = null;
  }

  var suggestions = <Pair<String, TranslationType>>[];

  void findSuggestions() {
    var text = controller.text.split(" ").last;
    var suggestions = this.suggestions;

    suggestions.clear();

    suggestions.addAll(TagsTranslation.suggestions(text, 200));
  }

  _SuggestionsController(this.controller, this.sourceKey);
}

class _Suggestions extends StatefulWidget {
  const _Suggestions({required this.controller});

  final _SuggestionsController controller;

  @override
  State<_Suggestions> createState() => _SuggestionsState();
}

class _SuggestionsState extends State<_Suggestions> {
  void update() {
    setState(() {});
  }

  @override
  void initState() {
    widget.controller._state = this;
    super.initState();
  }

  @override
  void didUpdateWidget(covariant _Suggestions oldWidget) {
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller._state = null;
      widget.controller._state = this;
    }
    super.didUpdateWidget(oldWidget);
  }

  @override
  Widget build(BuildContext context) {
    return buildSuggestions(context);
  }

  Widget buildSuggestions(BuildContext context) {
    bool showMethod = MediaQuery.of(context).size.width < 600;
    bool showTranslation = App.locale.languageCode == "zh";

    Widget buildItem(Pair<String, TranslationType> value) {
      var subTitle = TagsTranslation.translationTagWithNamespace(
          value.left, value.right.name);
      return ListTile(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Expanded(
              child: Text(
                value.left,
                maxLines: 2,
              ),
            ),
            if (!showMethod)
              const SizedBox(
                width: 12,
              ),
            if (!showMethod && showTranslation)
              Text(
                subTitle,
                style: TextStyle(
                    fontSize: 14, color: Theme.of(context).colorScheme.outline),
              )
          ],
        ),
        subtitle: (showMethod && showTranslation) ? Text(subTitle) : null,
        trailing: Text(
          value.right.name,
          style: const TextStyle(fontSize: 13),
        ),
        onTap: () => onSelected(value.left, value.right),
      );
    }

    return Column(
      children: [
        ListTile(
          leading: const Icon(Icons.hub_outlined),
          title: Text("Suggestions".tl),
          trailing: Tooltip(
            message: "Clear".tl,
            child: IconButton(
              icon: const Icon(Icons.clear_all),
              onPressed: () {
                widget.controller.suggestions.clear();
                widget.controller.remove();
              },
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: widget.controller.suggestions.length,
            itemBuilder: (context, index) =>
                buildItem(widget.controller.suggestions[index]),
          ),
        )
      ],
    );
  }

  bool check(String text, String key, String value) {
    if (text.removeAllBlank == "") {
      return false;
    }
    if (key.length >= text.length && key.substring(0, text.length) == text ||
        (key.contains(" ") &&
            key.split(" ").last.length >= text.length &&
            key.split(" ").last.substring(0, text.length) == text)) {
      return true;
    } else if (value.length >= text.length && value.contains(text)) {
      return true;
    }
    return false;
  }

  void onSelected(String text, TranslationType? type) {
    var controller = widget.controller.controller;
    var words = controller.text.split(" ");
    if (words.length >= 2 &&
        check("${words[words.length - 2]} ${words[words.length - 1]}", text,
            text.translateTagsToCN)) {
      controller.text = controller.text.replaceLast(
          "${words[words.length - 2]} ${words[words.length - 1]}", "");
    } else {
      controller.text =
          controller.text.replaceLast(words[words.length - 1], "");
    }
    final source = ComicSource.find(widget.controller.sourceKey);
    String insert;
    if (source?.onTagSuggestionSelected != null) {
      insert = source!.onTagSuggestionSelected!(type?.name ?? '', text);
    } else {
      var t = text;
      if (t.contains(' ')) t = "'$t'";
      insert = type != null ? "${type.name}:$t" : t;
    }
    controller.text += "$insert ";
    widget.controller.suggestions.clear();
    widget.controller.remove();
  }
}

class _SearchSettingsDialog extends StatefulWidget {
  const _SearchSettingsDialog({required this.state});

  final _SearchResultPageState state;

  @override
  State<_SearchSettingsDialog> createState() => _SearchSettingsDialogState();
}

class _SearchSettingsDialogState extends State<_SearchSettingsDialog> {
  late String searchTarget;

  late List<String> options;

  @override
  void initState() {
    searchTarget = widget.state.sourceKey;
    options = List.of(widget.state.options);
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    final sources = enabledSearchSources();
    return ContentDialog(
      title: "Settings".tl,
      content: Column(
        children: [
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16),
            title: Text("Search in".tl),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: sources.map((e) {
              return OptionChip(
                text: e.name.tl,
                isSelected: searchTarget == e.key,
                onTap: () {
                  setState(() {
                    searchTarget = e.key;
                    final searchOptions =
                        ComicSource.find(
                          searchTarget,
                        )!.searchPageData!.searchOptions ??
                        <SearchOptions>[];
                    options = defaultSearchOptions(searchOptions);
                  });
                },
              );
            }).toList(),
          ).fixWidth(double.infinity).paddingHorizontal(16),
          buildSearchOptions(),
          const SizedBox(height: 24),
          FilledButton(
            child: Text("Confirm".tl),
            onPressed: () {
              final definitions =
                  ComicSource.find(
                    searchTarget,
                  )?.searchPageData?.searchOptions ??
                  [];
              final values =
                  validatedSearchOptions(definitions, options) ??
                  defaultSearchOptions(definitions);
              Navigator.pop(context, (searchTarget, values));
            },
          ),
        ],
      ).fixWidth(double.infinity),
    );
  }

  Widget buildSearchOptions() {
    var children = <Widget>[];

    final searchOptions =
        ComicSource.find(searchTarget)!.searchPageData!.searchOptions ??
        <SearchOptions>[];
    if (searchOptions.length != options.length) {
      options = defaultSearchOptions(searchOptions);
    }
    if (searchOptions.isEmpty) {
      return const SizedBox();
    }
    for (int i = 0; i < searchOptions.length; i++) {
      final option = searchOptions[i];
      children.add(
        SearchOptionWidget(
          option: option,
          value: options[i],
          onChanged: (value) {
            setState(() {
              options[i] = value;
            });
          },
          sourceKey: searchTarget,
        ),
      );
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }
}
