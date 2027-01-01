// Offline integration fixture started by server-api/test_pair.py
import 'dart:io';

import 'package:sohrabi/models/radar.dart';

Future<void> main() async {
  final host = File('../server-url.txt').readAsStringSync().trim();
  if (RadarClient.normalize('https://example.org/v1/best') != 'example.org' ||
      RadarClient.normalize('http://example.org').isNotEmpty ||
      RadarClient.normalize('https://user:pass@example.org/').isNotEmpty ||
      RadarClient.normalize(RadarClient.automatic().endpoint).isEmpty ||
      (host == RadarClient.bundled && RadarClient.automatic().endpoint != host))
    throw StateError('automatic host');
  final item = {
    'ID': 'f' * 32,
    'Country': 'us',
    'Protocol': 'ss',
    'LatencyMS': 12,
    'Measured': radarNow,
    'Score': 33,
    'JitterMS': 4,
    'Reliability': 99,
  };
  final snap = RadarSnapshot({
    'Timestamp': radarNow,
    'Best': [item, null, {}, item],
    'Feeds': 131,
    'FreshFeeds': 126,
    'FailingFeeds': 0,
    'Total': 7400,
    'Overflow': 0,
    'Pending': 6500,
  });
  if (snap.rows.single.country != 'US' || snap.rejected != 3)
    throw StateError('isolating invalid row');
  final code = Platform.environment['RADAR_TEST_CODE']!;
  final api = RadarClient.pair(code);
  final data = await api.fetch('');
  if (data.rows.length != 1 || data.rows.first.country != 'DE' || data.stale)
    throw StateError('snapshot');
  if (!identical(data, await api.fetch(''))) throw StateError('304');
  final links = await api.links('', shortlist(data.rows));
  if (links.length != 1 || !links.values.single.startsWith('trojan://'))
    throw StateError('links');
  final parts = code.split('|');
  try {
    await RadarClient.pair([parts[0], parts[1], parts[2], '1' * 64].join('|'))
        .fetch('');
    throw StateError('wrong token accepted');
  } on RadarException catch (e) {
    if (e.status != 401) rethrow;
  }
  try {
    await RadarClient.pair([parts[0], parts[1], '0' * 64, parts[3]].join('|'))
        .fetch('');
    throw StateError('wrong certificate accepted');
  } on HandshakeException catch (_) {}
  stdout.writeln(
    'PASS HTTPS, country, 304, link verification, unauthorized client and wrong fingerprint',
  );
}
