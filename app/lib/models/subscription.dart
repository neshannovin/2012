import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';
import 'dart:math' as math;

/// Validators and timestamps are local metadata, never sent with profile links.
class Subscription {
  Subscription(
      {required this.id,
      required this.url,
      this.name = '',
      this.group = '',
      this.limit = 400,
      this.etag = '',
      this.modified = '',
      this.refreshedAt,
      this.failures = 0,
      this.retryAt,
      this.lastSuccess,
      this.lastError = '',
      this.count = 0,
      this.via = ''});
  final String id;
  final String url;
  String name;
  String group;
  int limit;
  String etag;
  String modified;
  DateTime? refreshedAt;
  String lastError;
  DateTime? retryAt, lastSuccess;
  int failures;
  bool get cooling => retryAt?.isAfter(DateTime.now()) == true;
  int count;

  /// How the last successful refresh travelled: direct | tunnel | mirror.
  String via;
  String get label => name.isNotEmpty ? name : Uri.tryParse(url)?.host ?? url;

  Map<String, dynamic> toJson() => {
        'id': id,
        'url': url,
        'name': name,
        'group': group,
        'limit': limit,
        'etag': etag,
        'modified': modified,
        'refreshedAt': refreshedAt?.toIso8601String(),
        'count': count,
        'via': via,
        'failures': failures,
        'retryAt': retryAt?.toIso8601String(),
        'lastSuccess': lastSuccess?.toIso8601String(),
        if (lastError.isNotEmpty) 'lastError': lastError
      };
  factory Subscription.fromJson(Map<String, dynamic> j) => Subscription(
      id: '${j['id']}',
      url: '${j['url']}',
      name: '${j['name'] ?? ''}',
      group: '${j['group'] ?? ''}',
      limit: (j['limit'] as num?)?.toInt() ?? 400,
      etag: '${j['etag'] ?? ''}',
      modified: '${j['modified'] ?? ''}',
      refreshedAt: DateTime.tryParse('${j['refreshedAt']}'),
      lastError: '${j['lastError'] ?? ''}',
      count: (j['count'] as num?)?.toInt() ?? 0,
      failures: (j['failures'] as num?)?.toInt() ?? 0,
      retryAt: DateTime.tryParse('${j['retryAt']}'),
      lastSuccess: DateTime.tryParse('${j['lastSuccess']}'),
      via: '${j['via'] ?? ''}');
}

class SubscriptionDownload {
  const SubscriptionDownload(this.text, this.etag, this.modified, this.via);
  final String? text; // null = HTTP 304; preserve all existing profiles.
  final String etag;
  final String modified;
  final String via;
}

class FeedBackoff implements Exception {
  const FeedBackoff(this.until);
  final DateTime until;
}

class _Status implements Exception {
  const _Status(this.code);
  final int code;
  @override
  String toString() => 'Subscription HTTP $code';
}

/// HTTPS only, bounded redirects (HTTPS → HTTPS), hard byte ceiling and a
/// total deadline. Direct fetches pin the validated public DNS answer. When
/// connected it first travels through the local tunnel; GitHub raw files fall
/// back to the jsDelivr mirror. No certificate validation is bypassed.
class SubscriptionClient {
  SubscriptionClient({this.accept});
  bool _cancelled = false;
  HttpClient? _active;
  final _children = <SubscriptionClient>{};
  void cancel() {
    _cancelled = true;
    _active?.close(force: true);
    for (final child in _children) {
      child.cancel();
    }
  }

  void _checkActive() {
    if (_cancelled) throw const HttpException('Subscription request cancelled');
  }

  // A HTTP 200 alone does not prove a feed is usable. Run the native decoder
  // before accepting an endpoint, so broken mirror bodies can fall through.
  final Future<bool> Function(String)? accept;

  static String unwrap(String text) {
    var value = text.trim().replaceFirst(RegExp(r'^[\uFEFF\u200B]+'), '');
    final wrapper = RegExp(r'^(?:hiddify|v2rayng)://(?:import|install-config)/', caseSensitive: false);
    if (wrapper.hasMatch(value)) {
      value = value.replaceFirst(wrapper, '');
      if (value.toLowerCase().startsWith('https%3a')) value = Uri.decodeComponent(value);
    }
    return value;
  }

  static const maxBytes = 8 * 1024 * 1024;
  static const userAgent = 'v2rayNG/1.10.5';

  static Uri validateUrl(String text) {
    final uri = Uri.tryParse(text.trim())?.removeFragment();
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.host == 'localhost' ||
        uri.host.endsWith('.local')) {
      throw const FormatException('A public HTTPS subscription URL is required');
    }
    final literal = InternetAddress.tryParse(uri.host);
    if (literal != null && !_publicAddress(literal)) {
      throw const FormatException('Expected a public subscription address');
    }
    return uri;
  }

  /// raw.githubusercontent.com/u/r/[refs/heads/]branch/path → jsDelivr.
  static Uri? mirrorOf(Uri uri) {
    if (uri.host != 'raw.githubusercontent.com' || uri.hasQuery || uri.hasPort) return null;
    var s = uri.pathSegments.where((v) => v.isNotEmpty).toList();
    if (s.length < 4) return null;
    final user = s[0], repo = s[1];
    s = s.sublist(2);
    if (s.length > 2 && s[0] == 'refs' && s[1] == 'heads') s = s.sublist(2);
    if (s.length < 2 || s.any((part) => part.contains('/') || part == '..')) return null;
    final branch = s.first;
    return Uri(
        scheme: 'https', host: 'cdn.jsdelivr.net', pathSegments: ['gh', user, '$repo@$branch', ...s.skip(1)]);
  }

  /// Mirrors of a raw.githubusercontent.com URL on independent jsDelivr edges.
  static List<Uri> mirrorsOf(Uri uri) {
    final first = mirrorOf(uri);
    if (first == null) return const [];
    return [
      first,
      for (final host in const ['fastly.jsdelivr.net', 'gcore.jsdelivr.net', 'testingcf.jsdelivr.net'])
        first.replace(host: host),
    ];
  }

  Future<SubscriptionDownload> fetch(Subscription source,
      {String tunnelProxy = '',
      Duration maxDuration = const Duration(seconds: 50),
      Duration attemptTimeout = const Duration(seconds: 22)}) async {
    final uri = validateUrl(source.url);
    final mirrors = mirrorsOf(uri);
    _checkActive();
    final deadline = DateTime.now().add(maxDuration);
    final conditional = source.via != 'mirror' && (source.etag.isNotEmpty || source.modified.isNotEmpty);
    final winner = Completer<SubscriptionDownload>();
    final startBackup = Completer<void>();
    final workers = <SubscriptionClient>[];
    var left = mirrors.isEmpty ? 1 : 2;
    Object? failure;
    Future<void> lane(List<Uri> targets, bool backup) async {
      final worker = SubscriptionClient();
      _children.add(worker);
      workers.add(worker);
      try {
        if (backup)
          await startBackup.future
              .timeout(Duration(milliseconds: conditional ? 2800 : 1600), onTimeout: () {});
        for (final target in targets) {
          if (_cancelled || winner.isCompleted) return;
          final remaining = deadline.difference(DateTime.now());
          if (remaining.inMilliseconds < 350) break;
          var budget = remaining < attemptTimeout ? remaining : attemptTimeout;
          if (mirrors.isNotEmpty && budget > const Duration(seconds: 8)) budget = const Duration(seconds: 8);
          try {
            final result = await worker._fetchOnce(
                target,
                source,
                tunnelProxy,
                backup
                    ? 'mirror'
                    : tunnelProxy.isEmpty
                        ? 'direct'
                        : 'tunnel',
                conditional: !backup && conditional,
                timeout: budget);
            if (_cancelled || winner.isCompleted) return;
            if (backup && source.modified.isNotEmpty && result.modified.isNotEmpty) {
              try {
                if (HttpDate.parse(result.modified).isBefore(HttpDate.parse(source.modified))) continue;
              } on HttpException {/* validators from different servers may be absent */}
            }
            if (result.text != null && accept != null && !await accept!(result.text!)) {
              throw const FormatException('Invalid feed snapshot');
            }
            if (!_cancelled && !winner.isCompleted) winner.complete(result);
            return;
          } on FeedBackoff catch (e) {
            failure = e;
            if (!backup && !winner.isCompleted) winner.completeError(e);
            break;
          } catch (e) {
            if (failure is! FeedBackoff) failure = e;
          }
        }
      } finally {
        _children.remove(worker);
        if (!backup && !startBackup.isCompleted) startBackup.complete();
        if (--left == 0 && !winner.isCompleted)
          winner.completeError(failure ?? const HttpException('No valid subscription snapshot'));
      }
    }

    unawaited(lane([uri], false));
    if (mirrors.isNotEmpty) unawaited(lane(mirrors, true));
    try {
      final response = await winner.future.timeout(maxDuration);
      _checkActive();
      return response;
    } finally {
      for (final worker in workers) {
        worker.cancel();
      }
      if (!startBackup.isCompleted) startBackup.complete();
    }
  }

  // HttpClient uses a custom connectionFactory's socket verbatim for
  // direct requests, including HTTPS. Never return the raw TCP socket.
  static Future<ConnectionTask<Socket>> connectPublicHttps(
    Uri target,
    InternetAddress address,
  ) async {
    if (target.scheme != 'https' || !_publicAddress(address)) {
      throw const FormatException('Expected a public HTTPS endpoint');
    }
    final tcp = await Socket.startConnect(address, target.port);
    var cancelled = false;
    var connected = false;
    Future<Socket> handshake() async {
      final raw = await tcp.socket;
      connected = true;
      if (cancelled) {
        raw.destroy();
        throw const SocketException('Subscription request cancelled');
      }
      final secure =
          await SecureSocket.secure(raw, host: target.host, supportedProtocols: const ['http/1.1']);
      if (cancelled) {
        secure.destroy();
        throw const SocketException('Subscription request cancelled');
      }
      return secure;
    }

    return ConnectionTask.fromSocket<Socket>(handshake(), () {
      cancelled = true;
      if (!connected) tcp.cancel();
    });
  }

  Future<SubscriptionDownload> _fetchOnce(
    Uri start,
    Subscription source,
    String proxy,
    String via, {
    required bool conditional,
    required Duration timeout,
  }) async {
    var current = start;
    final deadline = DateTime.now().add(timeout);

    for (var hop = 0; hop < 4; hop++) {
      _checkActive();
      final leftForDns = deadline.difference(DateTime.now());
      if (leftForDns <= Duration.zero) {
        throw TimeoutException('Subscription request deadline expired');
      }

      // Android carrier DNS frequently returns IPv6/NAT64 first, and some
      // networks advertise an unusable IPv6 path alongside a healthy IPv4
      // path. Pin one validated public address at a time and retry the next
      // address instead of trusting the first DNS answer forever.
      final List<InternetAddress?> addresses;
      if (proxy.isNotEmpty) {
        addresses = <InternetAddress?>[null];
      } else {
        final dnsBudget = leftForDns < const Duration(seconds: 8) ? leftForDns : const Duration(seconds: 8);
        // System DNS first; if the carrier poisons it (private/loopback answers,
        // typical of filtering resolvers) fall back to DoH on literal-IP servers.
        final safe = await DnsResolver.resolvePublic(current.host, dnsBudget);
        if (safe.isEmpty) {
          throw const FormatException(
            'Subscription host did not resolve to a public address',
          );
        }
        addresses = safe.take(3).cast<InternetAddress?>().toList();
      }

      Object? lastConnectionError;
      Uri? redirect;
      for (var addressIndex = 0; addressIndex < addresses.length; addressIndex++) {
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) break;
        _checkActive();
        final address = addresses[addressIndex];
        final remainingAttempts = addresses.length - addressIndex;
        final fairShare = Duration(
          microseconds: remaining.inMicroseconds ~/ remainingAttempts,
        );
        // Do not split a successful download's remaining time across
        // addresses that may never be contacted. Bound connection time separately.
        final perAddressBudget = remaining;
        final client = HttpClient()
          ..connectionTimeout =
              fairShare < const Duration(seconds: 8) ? fairShare : const Duration(seconds: 8)
          ..idleTimeout = const Duration(seconds: 2)
          ..userAgent = userAgent;
        _active = client;
        final abortTimer = Timer(
          perAddressBudget,
          () => client.close(force: true),
        );
        try {
          if (proxy.isNotEmpty) {
            client.findProxy = (_) => 'PROXY $proxy';
          } else {
            // The URL hostname remains unchanged for TLS SNI and certificate
            // verification; only the TCP destination is pinned to this IP.
            client.findProxy = (_) => 'DIRECT';
            client.connectionFactory = (target, proxyHost, proxyPort) => connectPublicHttps(target, address!);
          }

          final req = await client.getUrl(current).timeout(fairShare);
          req.followRedirects = false;
          req.headers.set(
            HttpHeaders.acceptHeader,
            'text/plain, application/json, application/yaml, */*',
          );
          req.headers.set(HttpHeaders.acceptEncodingHeader, 'gzip');
          if (conditional && current.host == start.host && source.etag.isNotEmpty) {
            req.headers.set(HttpHeaders.ifNoneMatchHeader, source.etag);
          }
          if (conditional && current.host == start.host && source.modified.isNotEmpty) {
            req.headers.set(HttpHeaders.ifModifiedSinceHeader, source.modified);
          }

          final response = await req.close().timeout(perAddressBudget);
          if (const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
            final location = response.headers.value(HttpHeaders.locationHeader);
            await response.drain<void>().timeout(perAddressBudget);
            if (location == null) throw const _Status(502);
            redirect = validateUrl(current.resolve(location).toString());
            break;
          }

          final etag = response.headers.value(HttpHeaders.etagHeader) ??
              (response.statusCode == HttpStatus.notModified ? source.etag : '');
          final modified = response.headers.value(HttpHeaders.lastModifiedHeader) ??
              (response.statusCode == HttpStatus.notModified ? source.modified : '');
          if (response.statusCode == HttpStatus.notModified) {
            if (!conditional) throw const _Status(304);
            await response.drain<void>().timeout(perAddressBudget);
            return SubscriptionDownload(null, etag, modified, via);
          }
          if (response.statusCode == 429 || response.statusCode == 503) {
            final hint = response.headers.value('retry-after');
            final now = DateTime.now();
            final seconds = int.tryParse(hint ?? '');
            DateTime? until;
            if (seconds != null) {
              until = now.add(Duration(seconds: seconds.clamp(1, 86400).toInt()));
            } else if (hint != null) {
              try {
                until = HttpDate.parse(hint);
              } catch (_) {}
            }
            if (response.statusCode == 429 || until != null) {
              throw FeedBackoff(
                  until != null && until.isAfter(now) ? until : now.add(const Duration(minutes: 2)));
            }
          }
          if (response.statusCode != HttpStatus.ok) {
            await response.drain<void>().timeout(perAddressBudget);
            throw _Status(response.statusCode);
          }
          if (response.contentLength > maxBytes) {
            throw const FormatException('Subscription exceeds 8 MiB');
          }

          final type = response.headers.contentType?.mimeType;
          if (type == 'text/html' || type == 'application/xhtml+xml') {
            throw const FormatException('HTML instead of a subscription');
          }
          final builder = BytesBuilder(copy: false);
          await for (final chunk in response.timeout(perAddressBudget)) {
            if (builder.length + chunk.length > maxBytes) {
              throw const FormatException('Subscription exceeds 8 MiB');
            }
            builder.add(chunk);
          }
          if (builder.length == 0) throw const FormatException('Empty subscription');
          if (response.compressionState != HttpClientResponseCompressionState.decompressed &&
              response.contentLength >= 0 &&
              builder.length != response.contentLength) {
            throw const FormatException('Incomplete download');
          }
          return SubscriptionDownload(
            utf8.decode(builder.takeBytes(), allowMalformed: true),
            etag,
            modified,
            via,
          );
        } on FeedBackoff {
          rethrow;
        } on _Status {
          rethrow;
        } on FormatException {
          rethrow;
        } catch (error) {
          // A failed IPv6 route, TCP connect or TLS handshake should not stop
          // trying the remaining validated addresses for the same hostname.
          lastConnectionError = error;
        } finally {
          _active = null;
          abortTimer.cancel();
          client.close(force: true);
        }
      }

      if (redirect != null) {
        current = redirect;
        continue;
      }
      if (lastConnectionError != null) throw lastConnectionError;
      throw TimeoutException('No usable address for ${current.host}');
    }
    throw const _Status(310);
  }

  /// Returns only public DNS answers, ordered IPv4-first for networks where
  /// IPv6 DNS exists but the actual IPv6 route is unavailable. Private answers
  /// are discarded individually; one bad answer no longer poisons the whole
  /// public answer set.
  static List<InternetAddress> publicAddresses(Iterable<InternetAddress> addresses) {
    final unique = <String, InternetAddress>{};
    for (final address in addresses) {
      if (_publicAddress(address)) unique[address.address] = address;
    }
    final result = unique.values.toList();
    result.sort((a, b) {
      final aRank = a.type == InternetAddressType.IPv4 ? 0 : 1;
      final bRank = b.type == InternetAddressType.IPv4 ? 0 : 1;
      return aRank.compareTo(bRank);
    });
    return result;
  }

  static bool _publicAddress(InternetAddress address) {
    if (address.isLoopback || address.isLinkLocal || address.isMulticast) return false;
    final b = address.rawAddress;
    if (b.length == 4) return _publicV4Bytes(b);
    if (b.length != 16) return false;

    // IPv4-mapped IPv6 (::ffff:a.b.c.d).
    if (b.take(10).every((value) => value == 0) && b[10] == 0xff && b[11] == 0xff) {
      return _publicV4Bytes(b.sublist(12));
    }

    // RFC 6052 well-known NAT64 prefix 64:ff9b::/96. Android IPv6-only
    // carriers may synthesize these addresses from public A records.
    if (b[0] == 0x00 &&
        b[1] == 0x64 &&
        b[2] == 0xff &&
        b[3] == 0x9b &&
        b.sublist(4, 12).every((value) => value == 0)) {
      return _publicV4Bytes(b.sublist(12));
    }

    // 6to4 embeds an IPv4 endpoint; reject it if that endpoint is private.
    if (b[0] == 0x20 && b[1] == 0x02) {
      return _publicV4Bytes(b.sublist(2, 6));
    }
    // Teredo is an IPv4 tunnel with an obfuscated client endpoint; keep it
    // out of the public subscription allow-list.
    if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0 && b[3] == 0) {
      return false;
    }

    // Public IPv6 global-unicast only (2000::/3); exclude documentation space.
    final globalUnicast = (b[0] & 0xe0) == 0x20;
    final documentation = b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8;
    return globalUnicast && !documentation;
  }

  static bool _publicV4Bytes(List<int> b) {
    if (b.length != 4) return false;
    final a = b[0], second = b[1], third = b[2];
    if (a == 0 ||
        a == 10 ||
        a == 127 ||
        a >= 224 ||
        (a == 100 && second >= 64 && second <= 127) ||
        (a == 169 && second == 254) ||
        (a == 172 && second >= 16 && second <= 31) ||
        (a == 192 && (second == 168 || second == 0)) ||
        (a == 198 && (second == 18 || second == 19 || second == 51 && third == 100)) ||
        (a == 203 && second == 0 && third == 113)) {
      return false;
    }
    return true;
  }
}

/// Resolves a host to PUBLIC addresses even when the carrier's DNS lies.
///
/// 1. the system resolver (fast, usually right);
/// 2. DNS-over-HTTPS to literal-IP providers, raced, so no DNS is needed to
///    reach them and a poisoned local resolver cannot interfere;
/// 3. a short pinned list for the one host the app cannot work without.
class DnsResolver {
  static final Map<String, (DateTime, List<InternetAddress>)> _cache = {};
  static const _ttl = Duration(minutes: 10);

  static const _dohEndpoints = <String>[
    'https://1.1.1.1/dns-query?name={h}&type=A',
    'https://8.8.8.8/resolve?name={h}&type=A',
    'https://1.0.0.1/dns-query?name={h}&type=A',
    'https://223.5.5.5/resolve?name={h}&type=1',
    'https://8.8.4.4/resolve?name={h}&type=A',
  ];

  static const _pinned = <String, List<String>>{
    'raw.githubusercontent.com': [
      '185.199.108.133',
      '185.199.109.133',
      '185.199.110.133',
      '185.199.111.133',
    ],
  };

  static final _lookups = <String, Future<List<InternetAddress>>>{};
  static Future<List<InternetAddress>> resolvePublic(String host, Duration budget) => _lookups
      .putIfAbsent(
          host,
          () => _resolve(host, budget).whenComplete(() {
                _lookups.remove(host);
              }))
      .timeout(budget);

  static Future<List<InternetAddress>> _resolve(String host, Duration budget) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return SubscriptionClient.publicAddresses([literal]);
    final cached = _cache[host];
    if (cached != null && DateTime.now().difference(cached.$1) < _ttl) return cached.$2;

    final started = DateTime.now();
    Duration left() => budget - DateTime.now().difference(started);
    try {
      final system = await InternetAddress.lookup(host)
          .timeout(Duration(milliseconds: math.min(3500, math.max(800, budget.inMilliseconds ~/ 3))));
      final safe = SubscriptionClient.publicAddresses(system);
      if (safe.isNotEmpty) return _remember(host, safe);
    } catch (_) {
      // fall through to DoH
    }
    if (left() > const Duration(milliseconds: 600)) {
      final viaDoh = await _doh(host, left());
      if (viaDoh.isNotEmpty) return _remember(host, viaDoh);
    }
    final pinned = _pinned[host];
    if (pinned != null) {
      return SubscriptionClient.publicAddresses(pinned.map(InternetAddress.new));
    }
    return const [];
  }

  static List<InternetAddress> _remember(String host, List<InternetAddress> list) {
    if (_cache.length > 64) _cache.clear();
    _cache[host] = (DateTime.now(), list);
    return list;
  }

  /// Races every DoH endpoint; the first public answer wins.
  static Future<List<InternetAddress>> _doh(String host, Duration budget) {
    final done = Completer<List<InternetAddress>>();
    var pending = _dohEndpoints.length;
    void finish(List<InternetAddress> v) {
      if (!done.isCompleted) done.complete(v);
    }

    for (final template in _dohEndpoints) {
      () async {
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 4)
          ..userAgent = SubscriptionClient.userAgent;
        try {
          final uri = Uri.parse(template.replaceFirst('{h}', Uri.encodeComponent(host)));
          final req = await client.getUrl(uri).timeout(const Duration(seconds: 4));
          req.headers.set(HttpHeaders.acceptHeader, 'application/dns-json');
          final res = await req.close().timeout(const Duration(seconds: 4));
          if (res.statusCode != 200) throw const HttpException('DoH status');
          final body = await utf8.decoder.bind(res).join().timeout(const Duration(seconds: 4));
          final answers = (jsonDecode(body) as Map)['Answer'];
          final found = <InternetAddress>[];
          if (answers is List) {
            for (final a in answers) {
              if (a is Map && a['type'] == 1) {
                final ip = InternetAddress.tryParse('${a['data']}');
                if (ip != null) found.add(ip);
              }
            }
          }
          final safe = SubscriptionClient.publicAddresses(found);
          if (safe.isNotEmpty) finish(safe);
        } catch (_) {
          // another provider may still answer
        } finally {
          client.close(force: true);
          pending--;
          if (pending == 0) finish(const []);
        }
      }();
    }
    return done.future.timeout(budget, onTimeout: () => const []);
  }
}
