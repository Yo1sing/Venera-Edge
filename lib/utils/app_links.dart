import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/foundation/log.dart';
import 'package:venera_edge/pages/comic_details_page/comic_page.dart';

import 'pending_app_links.dart';

StreamSubscription<Uri>? _subscription;
Future<void>? _sourcesReady;
bool _sourcesInitialized = false;
bool _navigationReady = false;
bool _navigatorMounted = false;
final _pending = PendingAppLinks((uri) {
  _openComicLink(uri);
}, (error, stack) => Log.error('App links', error, stack));

void setAppLinkNavigationReady(bool ready) {
  _navigationReady = ready;
  _updateReadiness();
}

void setAppLinkNavigatorMounted(bool mounted) {
  _navigatorMounted = mounted;
  _updateReadiness();
}

void _updateReadiness() => _pending.setReady(
  _sourcesInitialized && _navigationReady && _navigatorMounted,
);

void handleLinks(Future<void> sourcesReady) {
  _sourcesReady = sourcesReady;
  _sourcesInitialized = false;
  _updateReadiness();
  // The stream includes the cold-launch intent. A separate initial-link
  // lookup or a second subscription on retry would dispatch it twice.
  _subscription ??= AppLinks().uriLinkStream.listen(
    _pending.add,
    onDone: () => _subscription = null,
    onError: (Object error, StackTrace stack) =>
        Log.error('App links', error, stack),
  );
  unawaited(
    sourcesReady.then<void>(
      (_) {
        if (!identical(_sourcesReady, sourcesReady)) return;
        _sourcesInitialized = true;
        _updateReadiness();
      },
      onError: (Object error, StackTrace stack) =>
          Log.error('App link source initialization', error, stack),
    ),
  );
}

Future<bool> handleAppLink(Uri uri) async {
  // Links tapped in search and comments also need the initialized registry.
  final sources = _sourcesReady;
  if (sources != null && !_sourcesInitialized) {
    try {
      await sources;
    } catch (_) {
      return false;
    }
    if (!identical(sources, _sourcesReady)) return handleAppLink(uri);
  }
  return _openComicLink(uri);
}

bool _openComicLink(Uri uri) {
  if (uri.host.isEmpty) return false;
  final target = comicLinkTarget(uri);
  for (final source in ComicSource.all()) {
    final handler = source.linkHandler;
    if (handler == null || !handler.matchesHost(uri.host)) {
      continue;
    }
    final String? id;
    try {
      id = handler.linkToId(target.uri.toString());
    } catch (error, stack) {
      Log.error('App links (${source.key})', error, stack);
      continue;
    }
    if (id == null || id.trim().isEmpty) continue;
    final root = App.rootNavigatorKey.currentState;
    final navigator = root != null && root.canPop()
        ? root
        : App.mainNavigatorKey?.currentState;
    if (navigator == null || !navigator.mounted) return false;
    unawaited(
      navigator.context.to<void>(
        () => ComicPage(
          id: id!,
          sourceKey: source.key,
          initialReaderPage: target.page,
        ),
      ),
    );
    return true;
  }
  return false;
}
