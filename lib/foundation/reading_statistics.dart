import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:venera_edge/foundation/app.dart';
import 'package:venera_edge/foundation/appdata.dart';
import 'package:venera_edge/foundation/history.dart';
import 'package:venera_edge/src/rust/api/reading_statistics.dart' as backend;
import 'package:venera_edge/utils/data_sync.dart';
import 'package:venera_edge/utils/translations.dart';

String formatReadingDuration(int seconds) {
  if (seconds < 60) return "$seconds${'s'.tl}";
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final minuteText = "$minutes${'m'.tl}";
  return hours == 0 ? minuteText : "$hours${'h'.tl} $minuteText";
}

String _dayKey(DateTime date) =>
    '${date.year.toString().padLeft(4, '0')}-'
    '${date.month.toString().padLeft(2, '0')}-'
    '${date.day.toString().padLeft(2, '0')}';

class ReadingSummary {
  const ReadingSummary(this.days, this.total);
  final List<int> days;
  final int total;
  int get today => days.last;
  int get week => days.fold(0, (sum, seconds) => sum + seconds);
}

class ReadingStatistic {
  ReadingStatistic.fromJson(Map<String, dynamic> json)
    : comicId = json['id'],
      comicType = json['type'],
      title = json['title'],
      author = json['author'],
      day = json['day'],
      durationSeconds = json['seconds'],
      lastReadAt = json['last'];

  final String comicId, title, author, day;
  final int comicType, durationSeconds, lastReadAt;
}

class ReadingStatisticsManager with ChangeNotifier {
  ReadingStatisticsManager._();
  static final _instance = ReadingStatisticsManager._();
  factory ReadingStatisticsManager() => _instance;

  backend.ReadingStatisticsStore? _store;
  Timer? _dayChange;
  String? _summaryDay;
  ReadingSummary? _summary;
  List<ReadingStatistic>? _comics;

  Future<void> init() async {
    _store = await backend.ReadingStatisticsStore.open(
      path: '${App.dataPath}/reading_statistics.db',
    );
    _scheduleDayChange();
    refresh();
  }

  void _scheduleDayChange() {
    _dayChange?.cancel();
    final now = DateTime.now();
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    _dayChange = Timer(tomorrow.difference(now), () {
      _scheduleDayChange();
      refresh();
    });
  }

  bool get isInitialized => _store != null;
  bool get isRecordingEnabled =>
      appdata.settings['recordReadingStatistics'] != false;

  Future<void> setRecordingEnabled(bool enabled) async {
    appdata.settings['recordReadingStatistics'] = enabled;
    await appdata.saveData(false);
    notifyListeners();
  }

  ReadingSummary summary(DateTime date) {
    final today = _dayKey(date);
    if (_summaryDay == today && _summary != null) return _summary!;
    final keys = [
      for (var i = 6; i >= 0; i--)
        _dayKey(DateTime(date.year, date.month, date.day - i)),
    ];
    final json = _store?.summary(fromDay: keys.first, throughDay: today);
    final data = json == null ? const {} : jsonDecode(json) as Map;
    _summaryDay = today;
    return _summary = ReadingSummary([
      for (final key in keys) (data['days']?[key] as int?) ?? 0,
    ], (data['total'] as int?) ?? 0);
  }

  List<ReadingStatistic> get comics => _comics ??= [
    for (final row in jsonDecode(_store?.comics() ?? '[]'))
      ReadingStatistic.fromJson(row),
  ];

  // The tracker commits time already spent before a pause, even when the
  // preference has just been switched off.
  void recordSession(History comic, DateTime startedAt, DateTime endedAt) {
    final store = _store;
    if (store == null || !endedAt.isAfter(startedAt)) return;
    var cursor = startedAt.toLocal();
    final end = endedAt.toLocal();
    final slices = <backend.ReadingDaySlice>[];
    while (cursor.isBefore(end)) {
      final midnight = DateTime(cursor.year, cursor.month, cursor.day + 1);
      final until = end.isBefore(midnight) ? end : midnight;
      // Subtract rounded offsets from the same origin to retain the second
      // shared by two adjacent days.
      final seconds =
          until.difference(startedAt).inSeconds -
          cursor.difference(startedAt).inSeconds;
      if (seconds > 0) {
        slices.add(
          backend.ReadingDaySlice(
            day: _dayKey(cursor),
            seconds: seconds,
            endMs: until.millisecondsSinceEpoch,
          ),
        );
      }
      cursor = until;
    }
    if (slices.isEmpty) return;
    store.record(
      id: comic.id,
      comicType: comic.type.value,
      title: comic.title,
      author: comic.subtitle,
      cover: comic.cover,
      slices: slices,
    );
    // Route visibility may change during a frame; notify after the tree unlocks.
    _invalidate();
    scheduleMicrotask(notifyListeners);
  }

  void deleteComic(ReadingStatistic book) {
    _store!.deleteComic(id: book.comicId, comicType: book.comicType);
    refresh();
    DataSync().onDataChanged();
  }

  void clear() {
    _store!.clear();
    refresh();
    DataSync().onDataChanged();
  }

  void _invalidate() {
    _summary = null;
    _comics = null;
  }

  void refresh() {
    _invalidate();
    notifyListeners();
  }

  void close() {
    _dayChange?.cancel();
    _dayChange = null;
    _store?.close();
    _store?.dispose();
    _store = null;
    _invalidate();
  }
}
