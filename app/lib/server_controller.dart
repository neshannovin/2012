import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'app_state.dart';
import 'models/profile.dart';
import 'models/insight.dart';
import 'models/radar.dart';

class ServerController extends ChangeNotifier {
  ServerController(this.app) : _api = RadarClient.automatic(app.radarOverride);
  final AppState app;
  RadarClient? _api;
  String get endpoint => _api?.endpoint ?? '';
  bool get canRead => !loading && !testing && !app.busy && !app.status.isBusy;
  bool webCompat = Platform.isWindows;
  bool checkingWeb = false;
  String? webResult;
  Future<void> checkWeb() async {
    if (checkingWeb || !app.status.isConnected || app.status.httpAddr.isEmpty)
      return;
    final proxy = app.status.httpAddr;
    final epoch = app.connectionEpoch;
    checkingWeb = true;
    webResult = null;
    _emit();
    Future<String> probe(String host) async {
      final client = HttpClient()..findProxy = (_) => 'PROXY $proxy';
      try {
        final timer = Stopwatch()..start();
        final req = await client
            .getUrl(Uri.https(host, '/'))
            .timeout(const Duration(seconds: 7));
        req.followRedirects = false;
        final response = await req.close().timeout(const Duration(seconds: 9));
        return '$host   HTTP ${response.statusCode}   ${timer.elapsedMilliseconds} ms';
      } on HandshakeException {
        return '$host   TLS error';
      } on TimeoutException {
        return '$host   timeout';
      } catch (_) {
        return '$host   connection error';
      } finally {
        client.close(force: true);
      }
    }

    final results = await Future.wait(
      ['www.google.com', 'www.youtube.com'].map(probe),
    );
    if (!_closed && epoch == app.connectionEpoch)
      webResult = results.join('\n');
    checkingWeb = false;
    _emit();
  }

  bool get public => _api?.public == true;
  RadarSnapshot? data;
  String? message, country, protocol;
  String query = '';
  bool testing = false, loading = false, _closed = false, _stop = false;
  int tried = 0, target = 0;
  int revision = 0;
  Object? _listKey;
  List<RadarRow> _cachedRows = const [];
  final local = <String, LocalCheck>{};
  String tr(String fa, String en) => app.tr(fa, en);
  int nextRead = 0;
  bool get ssh => _api?.ssh == true;
  bool get paired => _api != null;
  bool get blocked =>
      testing || loading || app.busy || app.scanning || app.status.isBusy;
  bool get visible => !_closed && app.visiblePage == 'server' && app.foreground;
  bool get fresh => data?.stale == false;
  String get _proxy {
    if (app.status.isConnected && app.status.httpAddr.isNotEmpty)
      return app.status.httpAddr;
    if (app.status.isActive || app.busy) throw const RadarException(409);
    return '';
  }

  void _emit() {
    revision++;
    if (!_closed) notifyListeners();
  }

  @override
  void dispose() {
    _closed = true;
    _stop = true;
    _api?.cancel();
    super.dispose();
  }

  void forget() {
    if (testing || loading) return;
    _api?.cancel();
    _api = null;
    data = null;
    message = null;
    local.clear();
    query = '';
    country = null;
    protocol = null;
    _emit();
  }

  String error(Object e) {
    if (public) {
      if (e is RadarException) {
        if (e.status == 410)
          return tr(
            'گزارش قدیمی است. ساعت دستگاه و زمان گزارش را بررسی کنید.',
            'Stale report. Check the device clock.',
          );
        if (e.status == 503)
          return tr(
            'سرور گزارش تازه ندارد. دریافت مجدد خودکار است.',
            'No fresh snapshot. Retrying automatically.',
          );
        if (e.status == 429)
          return tr(
            'درخواست‌ها زیاد است. یک دقیقه صبر کنید.',
            'Too many requests. Retry in a minute.',
          );
        if (e.status == 409)
          return tr('در انتظار آماده شدن اتصال…', 'Waiting for connection…');
        return tr(
          'گزارش دریافت نشد • HTTP ${e.status}، نشانی عمومی را بررسی کنید.',
          'Report unavailable • HTTP ${e.status}. Check public host.',
        );
      }
      if (e is TimeoutException)
        return tr('زمان دریافت گزارش تمام شد.', 'Report timed out.');
      if (e is SocketException)
        return tr(
          'نشانی سرور یا مسیر شبکه در دسترس نیست.',
          'Host lookup or network connection failed.',
        );
      if (e is HandshakeException)
        return tr(
          'گواهی HTTPS تأیید نشد. ساعت دستگاه را بررسی کنید.',
          'HTTPS verification failed. Check your clock.',
        );
      if (e is FormatException || e is TypeError)
        return tr('پاسخ سرور گزارش معتبر نیست.', 'Invalid report format.');
      return tr(
        'دریافت گزارش ناموفق بود. دوباره تلاش کنید.',
        'Report request failed. Retry.',
      );
    }
    if (e is HandshakeException)
      return tr(
        'گواهی سرور تأیید نشد. کد و ساعت دستگاه را بررسی کنید.',
        'Certificate rejected. Check pairing and clock.',
      );
    if (e is RadarException) {
      if (e.status == 401)
        return tr(
          'کد دسترسی معتبر نیست. دوباره جفت کنید.',
          'Access denied. Pair again.',
        );
      if (e.status == 503 || e.status == 410)
        return tr(
          'نتیجه قدیمی است یا سرور آماده نیست. دوباره تازه کنید.',
          'Results expired or server not ready. Refresh.',
        );
      if (e.status == 429)
        return tr(
          'سرور مشغول است. یک دقیقه صبر کنید.',
          'Server busy. Retry in a minute.',
        );
      if (e.status == 409)
        return tr(
          'منتظر آماده شدن مسیر اتصال بمانید.',
          'Wait for the current connection.',
        );
    }
    if (e is FormatException)
      return tr('کد یا پاسخ سرور معتبر نیست.', 'Invalid code or response.');
    return tr(
      'دسترسی به سرور ممکن نشد. نشانی، پورت ۸۴۴۳ و مسیر فعلی را بررسی کنید.',
      'Check the address, port 8443 and current network path.',
    );
  }

  Future<void> refresh([String? code]) async {
    if (!canRead || !visible || (!paired && code == null)) return;
    loading = true;
    message = null;
    _emit();
    try {
      final editing = code != null && !code.contains('|');
      if (editing && code.isNotEmpty && RadarClient.normalize(code).isEmpty)
        throw const FormatException();
      final api = code == null
          ? _api!
          : editing
          ? RadarClient.automatic(code)
          : RadarClient.pair(code, reader: app.bridge.radarRead);
      final d = await api.fetch(_proxy);
      if (_closed) return;
      if (editing) {
        await app.saveRadarHost(code.isEmpty ? '' : api.endpoint);
        query = '';
        country = null;
        protocol = null;
        local.clear();
      }
      _api = api;
      nextRead = radarNow + (d.timestamp + 31 - radarNow).clamp(6, 31).toInt();
      if (!identical(d, data)) {
        data = d;
        final ids = d.rows.map((r) => r.id).toSet();
        local.removeWhere((k, v) => !ids.contains(k) || !v.fresh);
        if (!d.rows.any((r) => r.country == country)) country = null;
        if (!d.rows.any((r) => r.protocol == protocol)) protocol = null;
      }
    } catch (e) {
      nextRead = radarNow + (e is RadarException && e.status == 429 ? 60 : 15);
      message =
          (ssh || code?.trim().startsWith('SR2|') == true) &&
              e is! RadarException &&
              e is! FormatException
          ? tr(
              'ارتباط SSH برقرار نشد. نشانی، کد و دسترسی شبکه را بررسی کنید.',
              'SSH unavailable. Check address, pairing and network.',
            )
          : error(e);
    } finally {
      loading = false;
      _emit();
    }
  }

  LocalCheck? check(RadarRow r) {
    final result = local[r.id];
    return result != null && result.fresh ? result : null;
  }

  List<RadarRow> filtered(String Function(String) label) {
    final q = query.trim().toLowerCase();
    final cacheKey = (
      revision,
      country,
      protocol,
      q,
      app.s.isFa,
      radarNow ~/ 10,
    );
    if (_listKey == cacheKey) return _cachedRows;
    final list = (data?.rows ?? const <RadarRow>[])
        .where(
          (r) =>
              r.fresh &&
              (country == null || r.country == country) &&
              (protocol == null || r.protocol == protocol) &&
              (q.isEmpty ||
                  '${r.country} ${label(r.country)} ${r.protocol} ${r.id}'
                      .toLowerCase()
                      .contains(q)),
        )
        .toList();
    final marks = <String, int>{
      for (final r in list) r.id: check(r)?.rank(r) ?? (1 << 29) + r.score,
    };
    list.sort((a, b) {
      final byScore = marks[a.id]!.compareTo(marks[b.id]!);
      return byScore != 0 ? byScore : a.id.compareTo(b.id);
    });
    _listKey = cacheKey;
    return _cachedRows = list;
  }

  Future<void> direct(
    String raw,
    void Function() onHome, {
    bool remember = true,
  }) async {
    if (testing || app.busy || app.scanning || !visible || app.status.isActive)
      return;
    webResult = null;
    raw = raw.replaceAll(RegExp(r'[\s\u200b-\u200f\ufeff]'), '');
    final u = Uri.tryParse(raw);
    if (u == null ||
        u.scheme != 'sohrabissh' ||
        u.host.isEmpty ||
        !u.hasPort ||
        !RegExp(r'^[a-zA-Z0-9_-]{200,1600}$')
            .hasMatch(u.queryParameters['key'] ?? '') ||
        !RegExp(r'^[a-zA-Z0-9_-]{68}$')
            .hasMatch(u.queryParameters['pin'] ?? '')) {
      message = tr('مجوز خصوصی معتبر نیست.', 'Invalid private pass.');
      _emit();
      return;
    }
    final p = Profile(
      id: Platform.isWindows && webCompat
          ? 'radar-private-web'
          : 'radar-private',
      name: 'Sohrabi · SSH',
      kind: 'sohrabissh',
      domains: [],
      key: '',
      shareLink: raw.trim(),
      killSwitch: app.selected?.killSwitch ?? false,
    );
    testing = true;
    _stop = false;
    app.serverProbing = true;
    message = null;
    _emit();
    try {
      await app.connect(only: p, rememberDirect: remember);
      if (!_closed &&
          !_stop &&
          (app.status.isActive || app.status.state == 'error'))
        onHome();
    } catch (_) {
      message = tr(
        'راه‌اندازی اتصال مستقیم انجام نشد.',
        'Could not start the private exit.',
      );
    } finally {
      if (_stop) message = null;
      app.serverProbing = false;
      testing = false;
      _emit();
    }
  }

  void stop() {
    _stop = true;
    _api?.cancel();
    _emit();
  }

  bool get stopping => _stop;
  Future<void> run(
    List<RadarRow> batch, {
    required bool connect,
    required void Function() onHome,
  }) async {
    if (blocked || !fresh || !paired || !visible || batch.isEmpty) return;
    final epoch = app.connectionEpoch;
    final from = app.status.profileId;
    final connected = app.status.isConnected;
    bool valid() =>
        visible &&
        !_stop &&
        epoch == app.connectionEpoch &&
        !app.busy &&
        !app.status.isBusy &&
        connected == app.status.isConnected &&
        from == app.status.profileId &&
        !app.scanning;
    testing = true;
    _stop = false;
    app.serverProbing = true;
    message = null;
    tried = 0;
    target = batch.length;
    _emit();
    Profile? winner;
    try {
      if (!app.capabilitiesLoaded) await app.refreshCapabilities();
      if (!valid()) return;
      final links = await _api!.links(_proxy, batch);
      if (!valid()) return;
      final work = <(RadarRow, Profile)>[];
      for (final r in batch) {
        final link = links[r.id];
        if (link == null) {
          tried++;
          local.remove(r.id);
          continue;
        }
        final p = Profile(
          id: 'radar-${r.id}',
          name:
              '${r.country} · ${r.protocol.toUpperCase()} · ${r.id.substring(0, 6)}',
          domains: [],
          key: '',
          kind: r.protocol,
          shareLink: link,
        );
        final facts = ProfileInsight.of(p);
        ProfileInsight.forget(p.id);
        if (!app.available(p) || facts.insecure || p.protocol != r.protocol) {
          tried++;
          local.remove(r.id);
          continue;
        }
        work.add((r, p));
      }
      if (work.isEmpty) {
        message = tr(
          'لینک معتبر و سازگار پیدا نشد. فهرست را تازه کنید.',
          'No eligible links available. Refresh results.',
        );
        return;
      }
      final until = DateTime.now().add(const Duration(seconds: 35));
      while (valid() &&
          app.pinging.isNotEmpty &&
          DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      if (!valid()) return;
      if (app.pinging.isNotEmpty) {
        message = tr(
          'آزمون قبلی هنوز تمام نشده است.',
          'Previous test still running.',
        );
        return;
      }
      int cursor = 0;
      int best = 1 << 30;
      int good = 0;
      Future<void> worker(int index) async {
        while (valid() && cursor < work.length) {
          if (index >= app.probeSlots) break;
          final (r, p) = work[cursor++];
          try {
            final v = await app.bridge
                .pingInfo(p, geo: true)
                .timeout(const Duration(seconds: 34));
            if (!valid()) return;
            final ms = (v['delayMs'] as num).toInt();
            if (ms < 1) throw const FormatException();
            final iso = (v['country'] as String? ?? '').toUpperCase();
            final sample = LocalCheck(
              ms,
              RegExp(r'^[A-Z]{2}$').hasMatch(iso) ? iso : 'XX',
            );
            local[r.id] = sample;
            good++;
            if (sample.rank(r) < best) {
              best = sample.rank(r);
              winner = p;
            }
          } catch (_) {
            if (valid()) local[r.id] = LocalCheck(null, 'XX');
          }
          tried++;
          _emit();
        }
      }

      await Future.wait(List.generate(math.min(2, app.probeSlots), worker));
      if (!valid()) return;
      message = tr(
        '$good مسیر از $target انتخاب روی دستگاه پاسخ داد.',
        'Device verified $good of $target selected paths.',
      );
      if (connect && (!fresh || !batch.first.fresh)) {
        message = error(const RadarException(410));
        return;
      }
      if (connect && winner != null) {
        // The old path remains active until this explicit request passes a local probe.
        final p = winner!;
        final current = app.selected;
        if (current != null) {
          p
            ..fragment = current.fragment
            ..network = current.network
            ..routing = current.routing
            ..customRules = List.of(current.customRules)
            ..killSwitch = current.killSwitch;
        }
        onHome();
        await app.connect(only: p);
      }
    } catch (e) {
      if (!_stop) message = error(e);
    } finally {
      if (_stop) message = tr('آزمون متوقف شد.', 'Testing stopped.');
      app.serverProbing = false;
      testing = false;
      _emit();
    }
  }
}
