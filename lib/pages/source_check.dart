import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:venera_edge/foundation/comic_source/availability.dart';
import 'package:venera_edge/foundation/comic_source/comic_source.dart';
import 'package:venera_edge/utils/opencc.dart';
import 'package:venera_edge/utils/translations.dart';

String _status(SourceCheckManager checks, ComicSource source) {
  if (checks.isChecking(source.key)) {
    final stage = checks.stageFor(source.key)?.label;
    return ['Checking readability…'.tl, ?stage].join(' · ');
  }
  if (checks.wasCancelled(source.key)) return 'Cancelled'.tl;
  final result = checks.resultFor(source);
  if (result == null) return 'Not checked'.tl;
  if (result.readable) return 'Readable'.tl;
  return 'Check failed at @stage'.tlParams({'stage': result.stage.label});
}

class SourceCheckTile extends StatelessWidget {
  const SourceCheckTile({super.key, required this.source});

  final ComicSource source;

  @override
  Widget build(BuildContext context) {
    final checks = SourceCheckManager.instance;
    return ListenableBuilder(
      listenable: checks,
      builder: (context, _) => ListTile(
        leading: const Icon(Icons.fact_check_outlined),
        title: Text('Check readability'.tl),
        subtitle: Text(_status(checks, source)),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => showDialog<void>(
          context: context,
          builder: (_) => _SourceCheckDialog(sourceKey: source.key),
        ),
      ),
    );
  }
}

class _SourceCheckDialog extends StatefulWidget {
  const _SourceCheckDialog({required this.sourceKey});

  final String sourceKey;

  @override
  State<_SourceCheckDialog> createState() => _SourceCheckDialogState();
}

class _SourceCheckDialogState extends State<_SourceCheckDialog> {
  final _id = TextEditingController();
  final _checks = SourceCheckManager.instance;
  late final _changes = Listenable.merge([_checks, ComicSourceManager()]);

  @override
  void dispose() {
    _id.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _changes,
      builder: (context, _) {
        final source = ComicSource.find(widget.sourceKey);
        final running = source != null && _checks.isChecking(source.key);
        final result = source == null ? null : _checks.resultFor(source);
        final cancelled = _checks.wasCancelled(widget.sourceKey);
        return AlertDialog(
          scrollable: true,
          title: Text(
            source == null
                ? 'Check readability'.tl
                : '${'Check readability'.tl} · ${source.name}',
          ),
          content: source == null
              ? Text('This source is no longer installed.'.tl)
              : SizedBox(
                  width: 420,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TextField(
                        controller: _id,
                        enabled: !running,
                        decoration: InputDecoration(
                          labelText: 'Comic ID (optional)'.tl,
                          helperText:
                              'Leave blank to try a sample from the comic list.'
                                  .tl,
                          helperMaxLines: 2,
                        ),
                      ),
                      if (running || result != null || cancelled) ...[
                        const SizedBox(height: 16),
                        if (running) ...[
                          const LinearProgressIndicator(),
                          const SizedBox(height: 8),
                        ],
                        Semantics(
                          liveRegion: true,
                          child: Text(_status(_checks, source)),
                        ),
                      ],
                      if (!running && !cancelled && result != null) ...[
                        if (result.comic case final comic?)
                          Text(comic.title.isEmpty ? comic.id : context.comicText(comic.title)),
                        if (result.error case final error?)
                          SelectableText(error.tl),
                        if (result.previewBytes case final preview?)
                          Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: Image.memory(
                              preview,
                              height: 200,
                              width: double.infinity,
                              fit: BoxFit.contain,
                              semanticLabel: 'Sample image'.tl,
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text((running ? 'Continue in background' : 'Close').tl),
            ),
            if (source != null)
              FilledButton(
                onPressed: running
                    ? () => _checks.cancel(source.key)
                    : () => unawaited(_checks.check(source, comicId: _id.text)),
                child: Text(
                  (running
                          ? 'Cancel'
                          : result == null && !cancelled
                          ? 'Check'
                          : 'Check again')
                      .tl,
                ),
              ),
          ],
        );
      },
    );
  }
}
