import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'subscription.dart';

const radarKinds = {
  'vmess',
  'vless',
  'ss',
  'ssr',
  'trojan',
  'socks',
  'tuic',
  'hysteria',
  'hysteria2',
  'wireguard',
  'anytls',
};
int get radarNow => DateTime.now().millisecondsSinceEpoch ~/ 1000;

class RadarRow {
  final String id, protocol, country;
  final int measured, delay, jitter, reliability, score;
  RadarRow(Map r)
    : id = r['ID'] as String,
      protocol = r['Protocol'] as String,
      country = RegExp(r'^[A-Z]{2}$').hasMatch('${r['Country']}'.toUpperCase())
          ? '${r['Country']}'.toUpperCase()
          : 'XX',
      measured = r['Measured'] as int,
      delay = r['LatencyMS'] as int,
      jitter = r['JitterMS'] as int,
      reliability = r['Reliability'] as int,
      score = r['Score'] as int {
    if (!RegExp(r'^[a-f0-9]{32}$').hasMatch(id) ||
        !radarKinds.contains(protocol) ||
        !RegExp(r'^[A-Z]{2}$').hasMatch(country) ||
        delay <= 0 ||
        jitter < 0 ||
        score < 0 ||
        reliability < 0 ||
        reliability > 100)
      throw const FormatException();
  }
  bool get fresh => radarNow - measured <= 3600 && measured <= radarNow + 60;
  bool matches(String link) =>
      link.length <= 16384 &&
      link.startsWith('$protocol://') &&
      !link.contains(RegExp(r'[\r\n\x00]')) &&
      sha256
              .convert(utf8.encode(link.split('#').first))
              .toString()
              .substring(0, 32) ==
          id;
}

class RadarSnapshot {
  RadarSnapshot(Map data)
    : sources = (data['Sources'] as List? ?? const [])
          .whereType<Map>()
          .where(
            (s) => s['OK'] is int && s['Fails'] is int && s['Host'] is String,
          )
          .toList(growable: false),
      failed = data['Failed'] as int? ?? 0,
      timestamp = data['Timestamp'] as int,
      feeds = data['Feeds'] as int,
      freshFeeds = data['FreshFeeds'] as int,
      failures = data['FailingFeeds'] as int,
      total = data['Total'] as int,
      pending = data['Pending'] as int,
      overflow = data['Overflow'] as int,
      rows = _rows(data['Best']) {
    if (timestamp > radarNow + 60) throw const RadarException(410);
    rejected = (data['Best'] as List).length - rows.length;
  }
  late final int rejected;
  static List<RadarRow> _rows(dynamic raw) {
    if (raw is! List || raw.length > 20000) throw const FormatException();
    final unique = <String, RadarRow>{};
    for (final item in raw.whereType<Map>()) {
      try {
        final row = RadarRow(item);
        if ((unique[row.id]?.measured ?? -1) < row.measured)
          unique[row.id] = row;
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    return unique.values.toList(growable: false);
  }

  final List<Map> sources;
  final int failed;
  final int timestamp, feeds, freshFeeds, failures, total, pending, overflow;
  final List<RadarRow> rows;
  bool get stale => radarNow - timestamp > 180 || timestamp > radarNow + 60;
}

class RadarException implements Exception {
  final int status;
  const RadarException(this.status);
}

class RadarClient {
  RadarClient._(this.host, this._pin, this._token);
  final String host, _pin, _token;
  static const branch = String.fromEnvironment(
    'RADAR_BRANCH',
    defaultValue: 'main',
  );
  static const repository = String.fromEnvironment('RADAR_REPO');
  static const bundled = 'online-junior-cayman-pontiac.trycloudflare.com';
  static const defaultHost = String.fromEnvironment('RADAR_HOST');
  static String normalize(String value) {
    final raw = value.replaceFirst('\uFEFF', '').trim().toLowerCase();
    if (raw.isEmpty || raw.contains(RegExp(r'[\?#@]'))) return '';
    final uri = Uri.tryParse(raw.contains('://') ? raw : 'https://$raw');
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        uri.port != 443 ||
        !const {'', '/', '/v1/best', '/v1/best/'}.contains(uri.path))
      return '';
    final h = uri.host;
    if (h.length > 253 ||
        !h.contains('.') ||
        InternetAddress.tryParse(h) != null ||
        h
            .split('.')
            .any(
              (v) =>
                  !RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$')
                      .hasMatch(v),
            ))
      return '';
    return h;
  }

  static RadarClient automatic([String override = '']) {
    final names = [
      override,
      defaultHost,
      bundled,
    ].map(normalize).where((h) => h.isNotEmpty);
    return RadarClient._(names.first, '', '')..public = true;
  }

  String get endpoint => _updated ?? host;

  bool public = false;
  String? _updated;
  int _discovery = 0;
  Future<void> discover(String proxy) async {
    if (!public || repository.isEmpty || radarNow < _discovery) return;
    _discovery = radarNow + 120;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    client.findProxy = (_) => proxy.isEmpty ? 'DIRECT' : 'PROXY $proxy';
    try {
      final request = await client.getUrl(
        Uri.https(
          'raw.githubusercontent.com',
          '/$repository/$branch/server-url.txt',
        ),
      );
      request.followRedirects = false;
      final res = await request.close();
      if (res.statusCode != 200) return;
      final b = BytesBuilder();
      await for (final chunk in res) {
        if (b.length + chunk.length > 300) return;
        b.add(chunk);
      }
      final candidate = normalize(utf8.decode(b.takeBytes()));
      if (candidate.isNotEmpty && candidate != endpoint) {
        _updated = candidate;
        _etag = null;
      }
    } finally {
      client.close(force: true);
    }
  }

  String? _sshCode;
  Future<dynamic> Function(Map<String, dynamic>)? _reader;
  bool get ssh => _sshCode != null;
  factory RadarClient.pair(
    String raw, {
    Future<dynamic> Function(Map<String, dynamic>)? reader,
  }) {
    final parts = raw.trim().split('|');
    if (parts.length == 6 &&
        parts.first == 'SR2' &&
        reader != null &&
        RegExp(r'^[a-zA-Z0-9.-]{1,253}$').hasMatch(parts[1]) &&
        (int.tryParse(parts[2]) ?? 0) > 0 &&
        int.parse(parts[2]) <= 65535 &&
        RegExp(r'^SHA256:[a-zA-Z0-9+/]{43}$').hasMatch(parts[3]) &&
        parts.skip(4).every(RegExp(r'^[a-f0-9]{64}$').hasMatch)) {
      return RadarClient._(parts[1], '', '')
        .._sshCode = raw.trim()
        .._reader = reader;
    }
    if (parts.length != 4 ||
        parts[0] != 'SR1' ||
        !RegExp(r'^[a-zA-Z0-9.-]{1,253}$').hasMatch(parts[1]) ||
        !parts.skip(2).every(RegExp(r'^[a-f0-9]{64}$').hasMatch))
      throw const FormatException();
    return RadarClient._(parts[1], parts[2], parts[3]);
  }
  HttpClient? _active;
  String? _etag;
  RadarSnapshot? _last;
  void cancel() => _active?.close(force: true);
  Future<dynamic> _read(String proxy, List<String>? ids) async {
    if (ssh) {
      final response = await _reader!({
        'code': _sshCode,
        'proxy': proxy,
        'ids': ids,
        'tag': _last?.stale == false ? _etag : null,
      }).timeout(const Duration(seconds: 24)) as Map;
      final status = response['status'] as int;
      if (status == 304 && ids == null && _last?.stale == false) return _last;
      if (status != 200) throw RadarException(status);
      final doc = response['data'] as Map;
      if (ids != null) return doc;
      final fresh = RadarSnapshot(doc);
      if (fresh.stale) throw const RadarException(410);
      _etag = response['tag'] as String?;
      return _last = fresh;
    }
    final c = public
        ? HttpClient()
        : HttpClient(context: SecurityContext(withTrustedRoots: false));
    _active = c;
    c.connectionTimeout = const Duration(seconds: 8);
    c.findProxy = (_) => proxy.isEmpty ? 'DIRECT' : 'PROXY $proxy';
    if (public && proxy.isEmpty) {
      c.connectionFactory = (target, proxyHost, proxyPort) async {
        final addresses = await DnsResolver.resolvePublic(
          target.host,
          const Duration(seconds: 6),
        );
        if (addresses.isEmpty) throw const SocketException('No public address');
        return SubscriptionClient.connectPublicHttps(target, addresses.first);
      };
    }
    if (!public)
      c.badCertificateCallback = (cert, h, p) {
        final now = DateTime.now();
        return h.toLowerCase() == host.toLowerCase() &&
            p == 8443 &&
            !now.isBefore(cert.startValidity) &&
            now.isBefore(cert.endValidity) &&
            sha256.convert(cert.der).toString() == _pin;
      };
    Future<dynamic> request() async {
      final req = await c.openUrl(
        ids == null ? 'GET' : 'POST',
        Uri.https(
          public ? (_updated ?? host) : '$host:8443',
          ids == null ? '/v1/best' : '/v1/links',
        ),
      );
      req.followRedirects = false;
      req.headers.set('Accept', 'application/json');
      if (ids == null) req.headers.set('Cache-Control', 'no-cache');
      if (!public)
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      if (ids != null) {
        final body = utf8.encode(jsonEncode(ids));
        req.headers.contentType = ContentType.json;
        req.contentLength = body.length;
        req.add(body);
      } else if (_etag != null && _last?.stale == false) {
        req.headers.set('If-None-Match', _etag!);
      }
      final response = await req.close();
      if (response.statusCode == 304 && ids == null && _last?.stale == false)
        return _last;
      if (response.statusCode != 200) {
        await response.drain<void>().timeout(const Duration(seconds: 3));
        throw RadarException(response.statusCode);
      }
      final b = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (b.length + chunk.length > (ids == null ? 4 << 20 : 512 << 10))
          throw const FormatException();
        b.add(chunk);
      }
      final bytes = b.takeBytes();
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) throw const FormatException();
      final doc = decoded;
      if (ids != null) return doc;
      final fresh = RadarSnapshot(doc);
      if (fresh.stale) throw const RadarException(410);
      _etag = response.headers.value('etag');
      return _last = fresh;
    }

    try {
      return await request().timeout(const Duration(seconds: 24));
    } catch (e) {
      if (public &&
          ids == null &&
          (e is! RadarException ||
              e.status == 404 ||
              e.status == 410 ||
              e.status >= 500)) {
        final before = _updated ?? host;
        try {
          await discover(proxy).timeout(const Duration(seconds: 6));
        } catch (_) {}
        if (before != (_updated ?? host))
          return await request().timeout(const Duration(seconds: 20));
      }
      rethrow;
    } finally {
      c.close(force: true);
      if (identical(c, _active)) _active = null;
    }
  }

  Future<RadarSnapshot> fetch(String proxy) async =>
      await _read(proxy, null) as RadarSnapshot;
  Future<Map<String, String>> links(String proxy, List<RadarRow> rows) async {
    if (rows.isEmpty || rows.length > 12 || rows.any((r) => !r.fresh))
      throw const RadarException(410);
    final data = await _read(proxy, rows.map((r) => r.id).toList()) as Map;
    final out = <String, String>{};
    for (final r in rows) {
      final raw = data[r.id];
      if (raw is String && r.matches(raw)) out[r.id] = raw;
    }
    return out;
  }
}

class LocalCheck {
  LocalCheck(this.ms, this.iso) : at = radarNow;
  final int? ms;
  final String iso;
  final int at;
  bool get fresh => radarNow - at < 600;
  int rank(RadarRow r) => ms == null ? 1 << 30 : ms! * 7 + r.score * 3;
}

// Include fast paths across distinct countries, then fill unused slots.
List<RadarRow> shortlist(List<RadarRow> rows) {
  final seen = <String>{};
  final first = <RadarRow>[], rest = <RadarRow>[];
  for (final r in rows) {
    if (!r.fresh) continue;
    if (seen.add(r.country) && first.length < 8) {
      first.add(r);
    } else {
      rest.add(r);
    }
  }
  return first.followedBy(rest).take(12).toList();
}
