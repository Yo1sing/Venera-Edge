import 'dart:async';
import 'dart:collection';

/// Serializes incoming intents while the source registry or navigation is busy.
class PendingAppLinks {
  PendingAppLinks(this.open, this.onError);

  final FutureOr<void> Function(Uri) open;
  final void Function(Object, StackTrace) onError;
  final _pending = Queue<Uri>();
  bool _ready = false;
  Uri? _opening;

  void add(Uri uri) {
    // Coalesce duplicate delivery during startup, but allow the same link to
    // be opened again after dispatch (or after a different queued intent).
    if ((_pending.isEmpty ? _opening : _pending.last) == uri) return;
    _pending.addLast(uri);
    unawaited(_drain());
  }

  void setReady(bool ready) {
    _ready = ready;
    if (ready) unawaited(_drain());
  }

  Future<void> _drain() async {
    if (_opening != null) return;
    while (_ready && _pending.isNotEmpty) {
      final uri = _opening = _pending.removeFirst();
      try {
        await open(uri);
      } catch (error, stack) {
        onError(error, stack);
      } finally {
        _opening = null;
      }
    }
  }
}

final _nhentaiPage = RegExp(r'^(/g/[0-9]+/)([0-9]+)/?$');
final _ehentaiPage = RegExp(r'^(/g/[0-9]+/[^/]+/)([0-9]+)/?$');

/// Strip only the one-based page suffix of recognized gallery links before
/// asking the installed source to resolve its canonical gallery URL.
({Uri uri, int? page}) comicLinkTarget(Uri uri) {
  if (uri.scheme == 'https' || uri.scheme == 'http') {
    final pattern = switch (uri.host) {
      'nhentai.net' => _nhentaiPage,
      'e-hentai.org' || 'exhentai.org' => _ehentaiPage,
      _ => null,
    };
    final match = pattern?.firstMatch(uri.path);
    if (match != null) {
      final page = int.tryParse(match[2]!);
      if (page != null && page > 0) {
        return (uri: uri.replace(path: match[1]!), page: page);
      }
    }
  }
  return (uri: uri, page: null);
}
