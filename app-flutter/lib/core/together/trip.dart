import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../api/api_client.dart' as api;
import '../sse/sse_client.dart';

typedef TripData = Map<String, dynamic>;

String tripDate(DateTime day) => day.toIso8601String().split('T').first;

int? tripCents(String value) {
  final raw = value.trim();
  if (raw.isEmpty) return 0;
  if (!RegExp(r'^\d{1,9}(\.\d{1,2})?$').hasMatch(raw)) return null;
  final parts = raw.split('.');
  final cents =
      int.parse(parts.first) * 100 +
      (parts.length == 2 ? int.parse(parts.last.padRight(2, '0')) : 0);
  return cents <= 10000000000 ? cents : null;
}

String tripMoney(int amount) =>
    '${amount ~/ 100}.${(amount % 100).toString().padLeft(2, '0')}';

int netCost(TripData cost) =>
    (cost['cents'] as int) - (cost['refund'] as int? ?? 0);

class Trip {
  Trip.fromRecord(TripData record, {this.offline = false})
    : id = record['id'] as String,
      body = {
        ...record['body'] as TripData,
        'entries': [
          // 旧旅记不带编号。相同版本在两台设备上得到相同的临时编号，保存时一并固化。
          for (final (index, e)
              in ((record['body']['entries'] as List?) ?? const [])
                  .cast<TripData>()
                  .indexed)
            if (e['uid'] == null)
              {...e, 'uid': 'legacy_${record['body']['revision'] ?? 0}_$index'}
            else
              e,
        ],
      };
  final bool offline;
  final String id;
  final TripData body;
  String get title => body['title'];
  int get days => body['days'];
  int get budget => body['budget'];
  DateTime get start => DateTime.parse(body['date']);
  DateTime date(int day) =>
      DateTime(start.year, start.month, start.day + day - 1);
  String get range => '${tripDate(start)}   ·   $days 天';
  List<TripData> get entries => (body['entries'] as List).cast<TripData>();
  List<TripData> ofType(String type) =>
      entries.where((e) => e['type'] == type).toList();
  int get spent => ofType('cost').fold<int>(0, (a, e) => a + netCost(e));
  String get cover => ofType('stop')
      .map((e) => e['photo'] as String)
      .firstWhere((p) => p.isNotEmpty, orElse: () => '');
  List<int> indices(String type, int day) {
    final list = entries;
    final ids = [
      for (var i = 0; i < list.length; i++)
        if (list[i]['type'] == type &&
            (type != 'stop' || list[i]['day'] == day))
          i,
    ];
    if (type == 'pack') return ids;
    ids.sort((a, b) {
      final left = list[a], right = list[b];
      final byDay = (left['day'] as int).compareTo(right['day']);
      if (byDay != 0) return byDay;
      if (type == 'stop' && (left['rank'] != null || right['rank'] != null)) {
        final order = ((left['rank'] ?? 2501) as int).compareTo(
          right['rank'] ?? 2501,
        );
        if (order != 0) return order;
      }
      String time(TripData e) => e['time'] == '' ? '99:99' : e['time'];
      final byTime = time(left).compareTo(time(right));
      return byTime == 0 ? a.compareTo(b) : byTime;
    });
    return ids;
  }

  String itinerary() {
    final lines = [title, range];
    for (var day = 1; day <= days; day++) {
      final stops = indices('stop', day);
      if (stops.isEmpty) continue;
      lines.add('\n第 $day 天  ${tripDate(date(day))}');
      for (final i in stops) {
        final entry = entries[i];
        lines.add('${entry['time']} ${entry['name']}'.trim());
      }
    }
    return lines.join('\n');
  }
}

final tripsProvider = FutureProvider.autoDispose<List<Trip>>((ref) async {
  ref.watch(api.sessionScopeProvider);
  ref.listen(sseEventsProvider, (_, next) {
    if (next.value?.other == true || next.value?.refresh == true) {
      ref.invalidateSelf();
    }
  });
  final dio = await ref.watch(api.dioProvider.future);
  final response = await api.allRecordPages(
    dio,
    queryParameters: {'kind': 'trip', 'limit': 1000},
  );
  final list = api
      .readPayload<List>(response)
      .whereType<TripData>()
      .where((r) => r['kind'] == 'trip')
      .map(
        (r) => Trip.fromRecord(r, offline: response.extra['offline'] == true),
      )
      .toList();
  list.sort((a, b) => b.start.compareTo(a.start));
  return list;
});
