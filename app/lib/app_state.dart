import 'core/private_store.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/bridge.dart';
import 'core/status.dart';
import 'data/geo.dart';
import 'data/presets.dart';
import 'data/source_catalog.dart';
import 'i18n/strings.dart';
import 'models/insight.dart';
import 'models/profile.dart';
import 'models/profile_health.dart';
import 'models/subscription.dart';
import 'models/startup.dart';
import 'models/source_merge.dart';
import 'theme/themes.dart';

/// Per-country aggregate for the globe and the country sheet.
class CountryStat {
  CountryStat(this.iso);
  final String iso;
  int total = 0, catalogued = 0, measured = 0, alive = 0, cdn = 0, leakSafe = 0;
  int _securitySum = 0, _reliabilitySum = 0;
  double _delaySum = 0;
  int bestDelay = 0;
  final Map<String, int> protocols = {};
  final List<Profile> members = [];
  int get avgDelay => alive == 0 ? 0 : (_delaySum / alive).round();
  int get security => total == 0 ? 0 : (_securitySum / total).round();
  int get reliability => measured == 0 ? 0 : (_reliabilitySum / measured).round();
  int get leakSafePct => total == 0 ? 0 : (leakSafe * 100 / total).round();

  /// 0..100 blend shown as the country's "confidence" ring.
  int get confidence {
    if (measured == 0) return 0;
    final speed = avgDelay == 0 ? 0.0 : (1 - (avgDelay - 150) / 2500).clamp(0.0, 1.0);
    return (100 * (0.45 * reliability / 100 + 0.30 * speed + 0.25 * security / 100)).round();
  }
}

class Suggestion {
  const Suggestion(this.id, this.titleFa, this.titleEn, this.bodyFa, this.bodyEn, this.action);
  final String id, titleFa, titleEn, bodyFa, bodyEn;
  final Future<void> Function() action;
}

class AppState extends ChangeNotifier {
  AppState(this.bridge, {SubscriptionClient? client}) : _client = client;
  final SubscriptionClient? _client;
  final CoreBridge bridge;
  late SharedPreferences _prefs;
  String get radarOverride => _prefs.getString('radarPublicHost') ?? '';
  Future<bool> saveRadarHost(String name) => name.isEmpty
      ? _prefs.remove('radarPublicHost') : _prefs.setString('radarPublicHost',name);
  List<Profile> profiles = [];
  String? selectedId;
  String themeId = 'earth';
  String lang = 'fa';
  String mode = Platform.isAndroid ? 'vpn' : 'proxy';
  bool systemProxy = true;
  String splitMode = 'off';
  Set<String> splitApps = {};
  bool haptics = true;
  bool motion = true;
  bool batterySaver = false;
  bool _dueRunning = false;
  bool autoRefresh = true;

  /// Connect button picks the fastest healthy path by default.
  bool autoBest = true;
  bool autoSwitch = false;
  bool routeUpdating = false;
  String? _countryLock;
  String _sentFor = '';
  DateTime _lastPlan = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _routeSerial = Future.value();
  bool _specialPath = false;
  bool get carryingTraffic => status.isConnected && status.upRate + status.downRate > 96 * 1024;
  int get sourceSlots => batterySaver || carryingTraffic
      ? 1
      : Platform.isAndroid
      ? 3
      : 4;

  /// Race Cloudflare clean-IP edges for CDN-fronted configs.
  bool cleanIp = true;

  /// Quietly measure untested profiles while the app is open and DISCONNECTED.
  /// Off by default: a stopped client must cost nothing.
  bool scout = false;
  String operator = 'auto';
  Set<String> favorites = {};
  final Map<String, ProfileHealth> health = {};
  final Map<String, String> profileSources = {};
  final List<Subscription> subscriptions = [];
  final Set<String> pinging = {};
  final Set<String> refreshing = {};
  Map<String, dynamic> coreCapabilities = {};
  bool capabilitiesLoaded = false;
  Map<String, dynamic>? privacyResult;
  bool checkingPrivacy = false;
  String visiblePage = 'home';
  String? focusCountry;

  /// Suggestions the user already declined in this session.
  final Set<String> _dismissedSuggest = {};

  /// True when, after Disconnect, every local port is verifiably closed.
  bool idleSealed = false;
  DateTime? idleSealedAt;
  List<int> _lastPorts = const [10808, 10809];
  bool discovering = false;

  /// Local SOCKS port (HTTP bridge uses port+1). User-editable in Settings.
  int socksPort = 10078;

  /// Cheap TCP reachability radar: id → ms (-1 = unreachable). Memory only.
  final Map<String, int> tcpMs = {};
  bool _warming = false;
  int _epoch = 0;
  bool _manualStop = false;
  bool _pauseAutomaticProbes = false;
  void _rememberStop(bool stopped) {
    _manualStop = stopped;
    _pauseAutomaticProbes = stopped;
    unawaited(_prefs.setBool('pauseAutomaticProbes', stopped).then<void>((_) {}));
  }

  bool _startingNative = false;
  final _downloads = <SubscriptionClient>{};
  void _cancelDownloads() {
    for (final download in _downloads.toList()) {
      download.cancel();
    }
  }

  int? _atlasEpoch;
  int atlasTotal = 0;
  bool _atlasPaused = false;
  bool autoAtlas = true;
  void setAutoAtlas(bool enabled) {
    autoAtlas = enabled;
    _atlasPending = enabled;
    _atlasPaused = false;
    if (enabled) unawaited(_checkCountries());
    unawaited(_save());
    notifyListeners();
  }

  bool _atlasPending = true;
  Timer? _atlasRefresh;
  DateTime _atlasRound = DateTime.now();
  final _atlasTried = <String>{};
  bool get atlasPaused => _atlasPaused;
  int get probeSlots => batterySaver || carryingTraffic
      ? 1
      : Platform.isAndroid
      ? 3
      : 4;
  void toggleAtlas() {
    _atlasPaused = !_atlasPaused;
    _atlasPending = true;
    if (!_atlasPaused) unawaited(_checkCountries());
    notifyListeners();
  }

  bool fastestCountries = false;
  void orderCountries(bool fastest) {
    fastestCountries = fastest;
    _rankedAt = -1;
    notifyListeners();
  }

  int atlasChecked = 0;
  bool get checkingCountries => _atlasEpoch == _epoch;
  bool get fullDevice => mode == 'vpn' && splitMode == 'off';
  bool get tunAttached => status.raw['tunAttached'] == true;
  bool loadingCatalog = false;
  int catalogDone = 0, catalogTotal = 0;
  int _warmBudget = 18;

  EngineStatus status = EngineStatus.idle();
  static const historyLength = 90;
  final List<double> downHistory = List.filled(historyLength, 0, growable: true);
  final List<double> upHistory = List.filled(historyLength, 0, growable: true);
  final List<LogLine> logs = [];
  int _logSeq = 0;
  ScanStatus scan = ScanStatus({});
  String? lastMessage;
  String? _stickyStartError;
  bool busy = false;
  bool importing = false;
  bool bootstrappingSubscriptions = false;
  int bootstrapCompleted = 0;
  int bootstrapTotal = 0;
  String bootstrapSource = '';
  bool _bootstrapStarted = false;
  String? lastHealthyId;
  DateTime _lastActiveSample = DateTime.fromMillisecondsSinceEpoch(0);
  bool _foreground = true;
  bool _polling = false;
  bool _disposed = false;
  int _tick = 0;
  Timer? _timer;
  Duration _pollEvery = const Duration(seconds: 1);
  StreamSubscription<String>? _linkSub;
  Profile? _deleted;
  int _deletedIndex = 0;
  String? _deletedSource;
  bool _deletedFavorite = false;
  DateTime _lastScout = DateTime.fromMillisecondsSinceEpoch(0);
  int _scoutBudget = 400;
  int _version = 0;
  int _statsVersion = -1;
  Map<String, CountryStat> _stats = {};
  final Set<String> _dedupe = {};
  Timer? _saveTimer;
  bool _dirtyProfiles = false, _dirtyMeta = false, _flushing = false;
  bool _wasConnected = false;

  S get s => S(lang);
  SohrabiTheme get theme => themeById(themeId);
  bool get animate => motion && _foreground;
  bool get foreground => _foreground;
  String tr(String fa, String en) => s.isFa ? fa : en;
  bool available(Profile p) {
    if (p.isDns) return true;
    if (p.isAether) {
      final chain = Uri.tryParse(p.shareLink)?.queryParameters['psiphon'];
      return coreCapabilities['aether'] == true &&
          (chain == null || chain == 'off' || coreCapabilities['psiphon'] == true);
    }
    final protocol = p.protocol == 'hy2' ? 'hysteria2' : p.protocol;
    return coreCapabilities[protocol] == true ||
        (coreCapabilities[protocol] == null &&
            coreCapabilities['xray'] == true &&
            protocol != 'serverless' &&
            protocol != 'warp');
  }

  int _inventory = 0;
  int _availableAt = -1;
  List<Profile> _available = const [];
  List<Profile> get availableProfiles {
    if (_availableAt != _inventory) {
      _available = profiles.where(available).toList(growable: false);
      _availableAt = _inventory;
    }
    return _available;
  }

  Profile? get selected {
    if (status.isActive && _remote?.id == status.profileId) return _remote;
    final list = availableProfiles;
    if (status.isActive && status.profileId.isNotEmpty) {
      for (final p in list) {
        if (p.id == status.profileId) return p;
      }
    }
    for (final p in list) {
      if (p.id == selectedId) return p;
    }
    // Aether needs minutes to start: never the implicit default.
    return list.where((p) => !p.isAether).firstOrNull ?? (list.isEmpty ? null : list.first);
  }

  // Radar links live only for the selected connection, outside saved feeds.
  Profile? _remote;
  (int,String)? _pendingExit;
  Future<void> _rememberExit(String link) async {
    try {
      await PrivateStore.write(link);
    } catch (_) {
      if (_disposed) return;
      lastMessage=tr('اتصال برقرار است. تغییر کلید ذخیره‌شده انجام نشد.','Connected. Could not update the stored pass.');
      notifyListeners();
    }
  }
  int get connectionEpoch => _epoch;
  bool serverProbing = false;
  Profile? byId(String id) {
    if (_remote?.id == id) return _remote;
    for (final p in profiles) {
      if (p.id == id) return p;
    }
    return null;
  }

  ProfileInsight insight(Profile p) => ProfileInsight.of(p);

  /// Measured exit country first, then the name hint.
  String countryCodeOf(Profile p) {
    final measured = health[p.id]?.country ?? '';
    final code = measured.toUpperCase().trim();
    if (code == 'UK') return 'GB';
    if (countries.containsKey(code)) return code;
    return insight(p).nameCountry ?? 'XX';
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  void _changed() {
    _inventory++;
    _version++;
  }

  Future<void> load() async {
    _prefs = await SharedPreferences.getInstance();
    var catalogMigrationPending = false;
    try {
      profiles=[];
      for(final row in (jsonDecode(_prefs.getString('profiles')??'[]') as List).whereType<Map>()){
        final p=Profile.fromJson(Map<String,dynamic>.from(row));
        if(p.id.startsWith('cf-') && p.key.startsWith('vault1:')){
          final blob=p.key;
          try { p.key=await PrivateStore.transform(p.id,blob.substring(7),false); }
          catch(_){p.key='';p.name+=' 🔒';}
          _sealed[p.id]=(p.key,blob);
        }
        profiles.add(p);
      }
      final meta = jsonDecode(_prefs.getString('observatory') ?? '{}') as Map;
      for (final e in (meta['health'] as Map? ?? {}).entries) {
        if (e.value is Map)
          health['${e.key}'] = ProfileHealth.fromJson(Map<String, dynamic>.from(e.value as Map));
      }
      for (final e in (meta['sources'] as Map? ?? {}).entries) {
        profileSources['${e.key}'] = '${e.value}';
      }
      subscriptions.addAll(
        (meta['subscriptions'] as List? ?? []).whereType<Map>().map(
          (j) => Subscription.fromJson(Map<String, dynamic>.from(j)),
        ),
      );
    } catch (_) {
      lastMessage = tr(
        'بخشی از داده‌های ذخیره‌شده خوانده نشد؛ قبل از تغییر، نسخه پشتیبان بگیرید.',
        'Some saved data could not be read. Back it up before making changes.',
      );
    }
    if (_prefs.getBool('aetherSeeded') != true) {
      final existing = profiles.where((p) => p.shareLink == Profile.defaultAetherLink).toList();
      if (existing.isEmpty) {
        profiles.insert(0, Profile.aether());
      } else {
        profiles.remove(existing.first);
        profiles.insert(0, existing.first);
      }
      await _prefs.setBool('aetherSeeded', true);
      _dirtyProfiles = true;
    }
    // Catalog seed v3 reconciles defaults for existing Android installs too.
    // Earlier builds could persist the seed marker before the subscription list
    // was fully written; checking only the marker left those installs empty.
    if ((_prefs.getInt('catalogSeeded') ?? 0) < 3 ||
        (subscriptions.isEmpty &&
            !profiles.any((p) => !p.isAether) &&
            (_prefs.getInt('catalogSeeded') ?? 0) < 4)) {
      seedDefaultSubscriptions(subscriptions);
      catalogMigrationPending = true;
      _dirtyMeta = true;
    }
    final seed = _prefs.getInt('catalogSeeded') ?? 0;
    if (seed < 6 && !catalogMigrationPending && subscriptions.length < 200) {
      for (final c in catalogSources.where((v) => v.expandedDefault)) {
        if (seed >= 5 && !const {'Hysteria2', 'ShadowSocksR', 'Tuic'}.contains(c.name)) continue;
        if (subscriptions.length >= 200 || isSubscribed(c.url)) continue;
        subscriptions.add(
          Subscription(id: Profile.newId(), url: c.url, name: c.name, group: c.group, limit: c.limit),
        );
      }
      catalogMigrationPending = true;
      _dirtyMeta = true;
    }
    _pauseAutomaticProbes = _prefs.getBool('pauseAutomaticProbes') ?? false;
    selectedId = _prefs.getString('selected');
    lastHealthyId = _prefs.getString('lastHealthy');
    themeId = _prefs.getString('theme') ?? themeId;
    lang = _prefs.getString('lang') ?? lang;
    mode = _prefs.getString('mode') ?? mode;
    systemProxy = _prefs.getBool('systemProxy') ?? systemProxy;
    splitMode = _prefs.getString('splitMode') ?? splitMode;
    splitApps = (_prefs.getStringList('splitApps') ?? <String>[]).toSet();
    favorites = (_prefs.getStringList('favorites') ?? <String>[]).toSet();
    haptics = _prefs.getBool('haptics') ?? haptics;
    motion = _prefs.getBool('motion') ?? motion;
    batterySaver = _prefs.getBool('batterySaver') ?? batterySaver;
    autoRefresh = _prefs.getBool('autoRefresh') ?? autoRefresh;
    autoBest = _prefs.getBool('autoBest') ?? autoBest;
    autoSwitch = _prefs.getBool('switchVerifiedV1') ?? false;
    cleanIp = _prefs.getBool('cleanIp') ?? cleanIp;
    autoAtlas = _prefs.getBool('autoAtlas') ?? true;
    scout = _prefs.getBool('scoutV2') ?? scout;
    socksPort = (_prefs.getInt('socksPortV2') ?? socksPort).clamp(1024, 65534);
    operator = _prefs.getString('operator') ?? operator;
    if (!bridge.supportsVpn) mode = 'proxy';
    if (!bridge.supportsSplitTunnel) splitMode = 'off';
    for (final p in profiles) {
      _dedupe.add(insight(p).dedupe);
    }
    try {
      await bridge.init();
      await refreshCapabilities();
      final link = await bridge.takeIncomingLink();
      if (link != null && link.isNotEmpty) await importText(link);
    } catch (e) {
      lastMessage = '$e';
    }
    _linkSub = bridge.incomingLinks.listen((text) => unawaited(importText(text)));
    await _save();
    // Commit the migration marker only after the reconciled source list has
    // reached SharedPreferences; a process death cannot strand a half-seed.
    if (catalogMigrationPending && !_dirtyMeta) await _prefs.setInt('catalogSeeded', 6);
    _restartTimer();
    // Start catalog hydration after local state and capabilities are ready.
    // The UI is already mounted by the time the first network result arrives.
    unawaited(_bootstrapInitialSubscriptions());
    notifyListeners();
  }

  /// First-run catalog hydration. It deliberately runs even when periodic
  /// auto-refresh is disabled: a fresh install otherwise has no usable nodes
  /// and cannot establish the tunnel needed to fetch blocked subscriptions.
  Future<void> _bootstrapInitialSubscriptions() async {
    await _refreshDefaultCatalog(force: false);
  }

  /// Manual recovery action used by the empty-state card.
  Future<void> refreshDefaultCatalog() async {
    await _refreshDefaultCatalog(force: true);
  }

  Future<void> _refreshDefaultCatalog({required bool force}) async {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    if (bootstrappingSubscriptions || (_bootstrapStarted && !force) || _disposed) return;
    _bootstrapStarted = true;
    final builtIns = catalogSources.where((c) => c.defaultOn).toList()
      ..sort((a, b) {
        int priority(CatalogSource c) {
          if (c.url.endsWith('/top100.txt')) return 1;
          if (c.url.endsWith('/verified/configs.txt')) return 5;
          if (c.url.endsWith('/fast/configs.txt')) return 3;
          if (c.name.toLowerCase().contains('super subscription')) return 4;
          if (c.name.toLowerCase() == 'vless') return 2;
          return 6;
        }

        return priority(a).compareTo(priority(b));
      });
    final empty = !profiles.any((p) => !p.isAether && available(p));
    final targets = <Subscription>[];
    for (final item in builtIns) {
      final source = subscriptions.where((v) => v.url == item.url).firstOrNull;
      if (source == null || source.cooling) continue;
      final now = DateTime.now();
      final stale =
          source.refreshedAt == null ||
          now.difference(source.refreshedAt!) >= _refreshInterval(source) ||
          (source.lastError.isNotEmpty && now.difference(source.refreshedAt!) >= const Duration(minutes: 2));
      if (force || empty || (autoRefresh && stale)) targets.add(source);
    }
    // Include personal sources in the same queue. A fresh install must not
    // wait for every public provider before trying the user's subscription.
    if (autoRefresh && empty) {
      final personal = subscriptions.where((s) => !targets.contains(s)).toList();
      targets.insertAll(0, personal.take(2));
      targets.addAll(personal.skip(2));
    }
    if (targets.isEmpty) {
      unawaited(_fastWarmup());
      if (autoRefresh) unawaited(refreshDueSubscriptions());
      return;
    }
    bootstrappingSubscriptions = true;
    bootstrapCompleted = 0;
    bootstrapTotal = targets.length;
    bootstrapSource = '';
    notifyListeners();
    await runPool(targets, sourceSlots, (source) async {
      if (_disposed || (_manualStop && !force) || !subscriptions.contains(source)) return;
      if (!force &&
          profiles.any((p) => !p.isAether) &&
          source.refreshedAt != null &&
          source.count > 0 &&
          DateTime.now().difference(source.refreshedAt!) < const Duration(minutes: 1)) {
        bootstrapCompleted++;
        return;
      }
      bootstrapSource = source.label;
      notifyListeners();
      final ok = await refreshSubscription(source, timeout: const Duration(seconds: 28));
      bootstrapCompleted++;
      notifyListeners();
      if (ok) unawaited(_fastWarmup());
    });
    bootstrappingSubscriptions = false;
    bootstrapSource = '';
    if (!profiles.any((p) => !p.isAether && available(p))) {
      lastMessage = tr(
        'منابع بررسی شدند اما هنوز کانفیگ قابل استفاده دریافت نشده؛ اتصال اینترنت را بررسی و دوباره تلاش کنید.',
        'Sources were checked but no usable configs were received. Check the network and retry.',
      );
    }
    _schedule(meta: true);
    notifyListeners();
    if (autoRefresh) unawaited(refreshDueSubscriptions());
    // One-time, bounded warm-up so the atlas is not empty on first launch.
    unawaited(_fastWarmup());
  }

  static bool _tcpCapable(Profile p) =>
      !p.isDns &&
      !p.isAether &&
      !const {'tuic', 'hysteria', 'hysteria2', 'hy2', 'wireguard', 'warp', 'serverless'}.contains(p.protocol);

  final _inFlight = <String, Future<bool>>{};

  Future<bool> _tcpProbe(Profile p) =>
      _inFlight.putIfAbsent(p.id, () => _measure(p).whenComplete(() => _inFlight.remove(p.id)));

  Future<bool> _measure(Profile p) async {
    final ins = insight(p);
    if (ins.host.isEmpty || ins.port <= 0) return false;
    final sw = Stopwatch()..start();
    var delay = -1;
    try {
      final socket = await Socket.connect(ins.host, ins.port, timeout: const Duration(milliseconds: 1800));
      socket.destroy();
      delay = math.max(1, sw.elapsedMilliseconds);
    } catch (_) {}
    if (!_disposed && profiles.contains(p)) tcpMs[p.id] = delay;
    return delay > 0;
  }

  Future<void> _quickRadar(String? country) async {
    final list = availableProfiles.where(
      (p) => _tcpCapable(p) && (country == null || countryCodeOf(p) == country),
    );
    if (list.any((p) => (tcpMs[p.id] ?? 0) > 0)) return;
    final targets = list.where((p) => !tcpMs.containsKey(p.id)).take(batterySaver ? 12 : 32);
    await waitForCandidates(targets.map(_tcpProbe));
    _changed();
  }

  Future<void> _radar(List<Profile> list) async {
    final targets = list
        .where((p) => _tcpCapable(p) && !tcpMs.containsKey(p.id))
        .take(batterySaver ? 12 : 32)
        .toList();
    await waitForCandidates(targets.map(_tcpProbe));
    if (targets.isNotEmpty) _changed();
  }

  /// Runs while sources are still downloading: radar → a few real probes of the
  /// best candidates, so countries and a proven fast path exist by the time the
  /// user taps Connect. Never connects by itself.
  Future<void> _fastWarmup() async {
    if (serverProbing ||
        !autoAtlas ||
        checkingCountries ||
        scanning ||
        _atlasPaused ||
        _pauseAutomaticProbes ||
        _manualStop ||
        _warming ||
        _disposed ||
        busy ||
        status.isActive ||
        !_foreground)
      return;
    final generation = _epoch;
    _warming = true;
    try {
      await _radar(availableProfiles);
      if (_manualStop || generation != _epoch || status.isActive || busy || !_foreground) return;
      final alive = availableProfiles.where((p) => health[p.id]?.alive == true).length;
      if (alive >= 6 || _warmBudget <= 0) return;
      final picks = ranked()
          .where((p) => health[p.id] == null && (tcpMs[p.id] ?? 0) >= 0)
          .take(math.min(6, _warmBudget))
          .toList();
      _warmBudget -= picks.length;
      final width = Platform.isAndroid ? 2 : 3;
      for (
        var i = 0;
        i < picks.length && generation == _epoch && !_manualStop && !_disposed && !status.isActive && !busy;
        i += width
      ) {
        await Future.wait(picks.skip(i).take(width).map((p) => ping(p)));
      }
    } finally {
      _warming = false;
      if (_atlasPending && !_disposed) unawaited(_checkCountries());
    }
  }

  Future<void> refreshCapabilities() async {
    try {
      coreCapabilities = await bridge.capabilities();
      capabilitiesLoaded = true;
    } catch (_) {
      // Fail closed for optional engines; a missing Aether never connects.
      coreCapabilities = {};
      capabilitiesLoaded = false;
    }
    _changed();
    _atlasPending = true;
    notifyListeners();
  }

  // ------------------------------------------------------------ persistence

  /// Profiles and health are large; they are written debounced and only
  /// when changed, so a probe never re-serialises thousands of profiles.
  void _schedule({bool profiles = false, bool meta = false, Duration delay = const Duration(seconds: 2)}) {
    if (profiles) _atlasPending = true;
    _dirtyProfiles |= profiles;
    _dirtyMeta |= meta;
    if (_saveTimer?.isActive == true) return;
    _saveTimer = Timer(delay, () => unawaited(_flush()));
  }

  final _sealed=<String,(String,String)>{};
  Future<void> protectDns(Profile p) async {
    if(_sealed[p.id]?.$1!=p.key) {
      final key=p.key;
      _sealed[p.id]=(key,'vault1:'+await PrivateStore.transform(p.id,key,true));
    }
  }
  Future<String> _profileJson() async {
    final rows=profiles.map((p)=>p.toJson()).toList();
    for(final row in rows){
      final id=row['id'] as String;
      if(!id.startsWith('cf-'))continue;
      final copy=Profile.fromJson(row);
      await protectDns(copy);
      row['key']=_sealed[id]!.$2;
    }
    return jsonEncode(rows);
  }
  Future<void> _flush() async {
    if (_flushing) {
      _schedule();
      return;
    }
    _flushing = true;
    try {
      if (_dirtyProfiles) {
        _dirtyProfiles = false;
        if (!await _prefs.setString('profiles', await _profileJson())) {
          throw StateError('Profile storage failed');
        }
      }
      // A refresh landed during the write. Save the newer profiles before
      // committing their validators, otherwise a restart can strand old data.
      if (_dirtyProfiles) {
        _schedule(meta: true);
        return;
      }
      if (_dirtyMeta) {
        _dirtyMeta = false;
        if (!await _prefs.setString(
          'observatory',
          jsonEncode({
            'health': health.map((k, v) => MapEntry(k, v.toJson())),
            'sources': profileSources,
            'subscriptions': subscriptions.map((v) => v.toJson()).toList(),
          }),
        ))
          throw StateError('Metadata storage failed');
      }
    } catch (_) {
      _dirtyProfiles = _dirtyMeta = true;
      lastMessage = tr(
        'ذخیره‌سازی انجام نشد؛ فضای دستگاه را بررسی کنید.',
        'Save failed. Check available device storage.',
      );
      notifyListeners();
    } finally {
      _flushing = false;
    }
  }

  Future<void> _save() async {
    _saveTimer?.cancel();
    if (selectedId != null) {
      await _prefs.setString('selected', selectedId!);
    } else {
      await _prefs.remove('selected');
    }
    for (final entry in {
      'theme': themeId,
      'lang': lang,
      'mode': mode,
      'splitMode': splitMode,
      'operator': operator,
    }.entries) {
      await _prefs.setString(entry.key, entry.value);
    }
    for (final entry in {
      'systemProxy': systemProxy,
      'haptics': haptics,
      'motion': motion,
      'batterySaver': batterySaver,
      'autoRefresh': autoRefresh,
      'autoBest': autoBest,
      'switchVerifiedV1': autoSwitch,
      'cleanIp': cleanIp,
      'autoAtlas': autoAtlas,
      'scoutV2': scout,
    }.entries) {
      await _prefs.setBool(entry.key, entry.value);
    }
    await _prefs.setInt('socksPortV2', socksPort);
    await _prefs.setStringList('splitApps', splitApps.toList());
    await _prefs.setStringList('favorites', favorites.toList());
    await _flush();
  }

  // ------------------------------------------------------------ polling

  void setForeground(bool value) {
    _foreground = value;
    _restartTimer();
    if (value) {
      _atlasPending = true;
      unawaited(_poll());
      unawaited(refreshDueSubscriptions());
    } else {
      unawaited(_flush());
    }
    notifyListeners();
  }

  void setVisiblePage(String page) {
    if (visiblePage == page) return;
    visiblePage = page;
    _restartTimer();
    if (page == 'logs') unawaited(_pullLogs());
  }

  /// 1 s only while the live dashboard/logs are visible; slower elsewhere.
  /// Android stops entirely in the background (the VPN service runs alone).
  void _restartTimer() {
    // Android in the background: the foreground service owns the tunnel and its
    // notification, so the app stops polling altogether (zero wakeups).
    if (!_foreground && Platform.isAndroid) {
      _timer?.cancel();
      _timer = null;
      _pollEvery = Duration.zero;
      return;
    }
    final Duration every;
    if (!_foreground) {
      every = const Duration(seconds: 8);
    } else if (visiblePage == 'home' || visiblePage == 'logs' || busy || status.isBusy) {
      every = batterySaver ? const Duration(seconds: 2) : const Duration(seconds: 1);
    } else if (!status.isActive) {
      every = const Duration(seconds: 5); // nothing is running: barely poll
    } else {
      every = const Duration(seconds: 3);
    }
    if (_timer != null && every == _pollEvery) return;
    _pollEvery = every;
    _timer?.cancel();
    _timer = Timer.periodic(every, (_) => _poll());
  }

  Future<void> _poll() async {
    if (_polling || _disposed || (!_foreground && Platform.isAndroid)) return;
    _polling = true;
    try {
      _tick++;
      final previous = status;
      final epoch = _epoch;
      final fresh = await bridge.status();
      // A poll that started before Connect/Disconnect must not overwrite the result.
      if (epoch != _epoch || _disposed || busy) return;
      if (fresh.raw['manualStop'] == true && previous.isActive) {
        _rememberStop(true);
        _cancelDownloads();
        _epoch++;
        _stickyStartError = null;
      }
      // Only a newly accepted native start (e.g. a user pressing the tile)
      // may supersede a confirmed stop.
      if ((_manualStop || _pauseAutomaticProbes) && fresh.isActive) {
        if (fresh.raw['userStarted'] != true) return;
        _rememberStop(false);
        _epoch++;
      }
      if (!fresh.isActive) _wasConnected = false;
      if (fresh.isActive && !previous.isActive) _cancelDownloads();
      if (fresh.isConnected && bridge.supportsVpn) {
        final nativeMode = fresh.raw['mode'];
        if (nativeMode == 'proxy' || nativeMode == 'vpn') mode = nativeMode as String;
      }
      status = fresh;
      final pending=_pendingExit;
      if (pending!=null) {
        if (pending.$1!=_epoch || status.state=='error' || _manualStop) {
          _pendingExit=null;
        } else if (status.isConnected && status.profileId==pending.$2 && _remote?.id==pending.$2) {
          _pendingExit=null;
          unawaited(_rememberExit(_remote!.shareLink));
        }
      }
      if (status.state=='error' && _remote?.kind=='sohrabissh') {
        final release = !_remote!.killSwitch;
        _remote=null;
        if (release) {
          busy=true;
          try {
            await bridge.stop();
            status=EngineStatus({'state':'error','error':fresh.error});
          } catch (_) {
            lastMessage=tr('قطع مسیر ناموفق بود. وضعیت پروکسی را بررسی کنید.','Could not release the connection. Check proxy settings.');
          } finally {
            busy=false;
          }
          if (_disposed || epoch!=_epoch) return;
        }
      }
      if (status.state == 'error' && status.error.isNotEmpty) _stickyStartError = status.error;
      if (status.state == 'idle' && _stickyStartError != null) {
        status = EngineStatus({'state': 'error', 'error': _stickyStartError});
      } else if (status.state != 'idle' && status.state != 'error') {
        _stickyStartError = null;
      }
      if (status.isConnected || previous.isConnected) {
        downHistory
          ..removeAt(0)
          ..add(status.downRate);
        upHistory
          ..removeAt(0)
          ..add(status.upRate);
      }
      if (status.isConnected) {
        _learnFromStatus();
        if (previous.profileId != status.profileId) {
          _dismissedSuggest.clear();
          _sentFor = '';
        }
      }
      if (_routeActive &&
          !serverProbing &&
          !routeUpdating &&
          (_sentFor != status.profileId ||
              DateTime.now().difference(_lastPlan) >= const Duration(seconds: 20))) {
        unawaited(_sendPlan());
      }
      if (_foreground &&
          status.isConnected &&
          !checkingCountries &&
          !atlasPaused &&
          DateTime.now().difference(_atlasRound) >= Duration(minutes: batterySaver ? 60 : 20)) {
        _atlasRound = DateTime.now();
        _atlasTried.clear();
        atlasChecked = 0;
        _atlasPending = true;
      }
      if (_atlasPending && pinging.isEmpty) unawaited(_checkCountries());
      if (status.logSeq != _logSeq && (visiblePage == 'logs' || status.state == 'error')) {
        await _pullLogs(reset: status.logSeq < _logSeq);
      }
      if (scan.running || (visiblePage == 'scanner' && _tick % 5 == 0)) scan = await bridge.scanStatus();
      if (_foreground && _tick % 30 == 0) unawaited(refreshDueSubscriptions());
      _maybeScout();
      if (previous.state != status.state) _restartTimer();
      if (_foreground) notifyListeners();
    } catch (_) {
      // Core owns network-change detection, reconnect, and health failover.
    } finally {
      _polling = false;
    }
  }

  void _learnFromStatus() {
    final id = status.profileId;
    final country = status.exitCountry;
    final now = DateTime.now();
    if (id.isNotEmpty && country.length == 2) {
      final h = health.putIfAbsent(id, () => ProfileHealth());
      if (h.country != country || h.exitIp != status.exitIp) {
        h.country = country;
        h.exitIp = status.exitIp;
        h.colo = status.exitColo;
        _changed();
        _schedule(meta: true, delay: const Duration(seconds: 10));
      }
    }
    if (id.isNotEmpty &&
        status.health > 0 &&
        status.avgRttMs > 0 &&
        (!_wasConnected ||
            lastHealthyId != id ||
            now.difference(_lastActiveSample) >= const Duration(seconds: 20))) {
      final h = health.putIfAbsent(id, () => ProfileHealth());
      h.success(
        status.avgRttMs.round(),
        now,
        country: country.length == 2 ? country : null,
        exitIp: status.exitIp.isEmpty ? null : status.exitIp,
        colo: status.exitColo.isEmpty ? null : status.exitColo,
      );
      lastHealthyId = id;
      _lastActiveSample = now;
      _changed();
      _schedule(meta: true, delay: const Duration(seconds: 8));
      unawaited(_prefs.setString('lastHealthy', id).then<void>((_) {}));
    }
    if (!_wasConnected) {
      _wasConnected = true;
      // Terminate outstanding direct downloads. Their completion handler
      // retries through the local HTTP listener of the new tunnel.
      _cancelDownloads();
      _atlasRound = now;
      _atlasTried.clear();
      atlasChecked = 0;
      _atlasPending = true;
      unawaited(_checkCountries());
      // A fresh tunnel is the best moment to fetch blocked subscriptions.
      unawaited(refreshDueSubscriptions(retryFailed: true));
    }
  }

  // A full pass without the old 8/36 cut-off. Interleave countries first,
  // then fill each free slot immediately. No new app connection is requested.
  Future<void> _checkCountries() async {
    bool allowed() =>
        autoAtlas &&
        !serverProbing &&
        !_manualStop &&
        !_pauseAutomaticProbes &&
        !_atlasPaused &&
        !_disposed &&
        _foreground &&
        !busy &&
        !scanning &&
        (status.isConnected || status.state == 'idle');
    if (!allowed() || _warming || _atlasEpoch != null || pinging.isNotEmpty) return;
    final generation = _epoch;
    _atlasEpoch = generation;
    bool current() => generation == _epoch && allowed();
    try {
      do {
        _atlasPending = false;
        final now = DateTime.now();
        final groups = <String, List<Profile>>{};
        final fresh = <Profile>[], old = <Profile>[];
        for (final p in ranked(excludeId: status.isConnected ? status.profileId : null)) {
          if (_atlasTried.contains(p.id) || p.protocol == 'serverless') continue;
          final h = health[p.id];
          if (h != null &&
              h.measuredAt != null &&
              now.difference(h.measuredAt!) < const Duration(minutes: 15) &&
              (h.alive && h.country.length == 2 || !status.isConnected))
            continue;
          (h == null ? fresh : old).add(p);
        }
        for (final p in fresh.followedBy(old)) {
          (groups[countryCodeOf(p)] ??= <Profile>[]).add(p);
        }
        final queue = <Profile>[];
        var round = groups.values.toList();
        for (var i = 0; round.isNotEmpty; i++) {
          final next = <List<Profile>>[];
          for (final group in round) {
            queue.add(group[i]);
            if (group.length > i + 1) next.add(group);
          }
          round = next;
        }
        atlasTotal = atlasChecked + queue.length;
        if (queue.isEmpty) break;
        notifyListeners();
        var cursor = 0;
        Future<void> worker(int slot) async {
          while (current() && cursor < queue.length) {
            if (slot >= probeSlots) {
              await Future<void>.delayed(const Duration(milliseconds: 500));
              continue;
            }
            if (_atlasPending && cursor >= 24) break;
            final p = queue[cursor++];
            if (!profiles.contains(p) ||
                pinging.contains(p.id) ||
                (status.isConnected && status.profileId == p.id))
              continue;
            if (pinging.length >= probeSlots) {
              _atlasPending = true;
              return;
            }
            _atlasTried.add(p.id);
            await ping(p, quiet: true);
            if (generation == _epoch) atlasChecked++;
          }
        }

        await Future.wait(List.generate(batterySaver ? 1 : (Platform.isAndroid ? 3 : 4), worker));
        if (cursor < queue.length || !current()) _atlasPending = true;
      } while (current() && _atlasPending && pinging.isEmpty);
    } finally {
      _atlasEpoch = null;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _pullLogs({bool reset = false}) async {
    if (reset) {
      logs.clear();
      _logSeq = 0;
    }
    final lines = await bridge.logs(_logSeq, max: 800);
    if (lines.isEmpty) return;
    logs.addAll(lines);
    _logSeq = lines.last.seq;
    if (logs.length > 2000) logs.removeRange(0, logs.length - 2000);
  }

  Future<void> clearLogs() async {
    try {
      await bridge.clearLogs();
      logs.clear();
      _logSeq = 0;
    } catch (e) {
      lastMessage = '$e';
    }
    notifyListeners();
  }

  void haptic() {
    if (haptics) unawaited(HapticFeedback.mediumImpact());
  }

  // ------------------------------------------------------------ connect

  Future<void> toggleConnect() async {
    if (busy) return;
    if (status.isActive) {
      await disconnect();
    } else {
      await connect();
    }
  }

  double _rank(Profile v) {
    final h = health[v.id];
    if (h == null || h.successes == 0) {
      final tcp = tcpMs[v.id];
      final base = tcp == null
          ? (v.id == lastHealthyId ? 4300.0 : 5000.0)
          : tcp < 0
          ? 9000.0
          : 700.0 + 2.2 * tcp; // a TCP RTT predicts tunnel RTT well
      return base + (h?.failures ?? 0) * 4000;
    }
    // A small tie-breaker for the last proven-good route; measured latency and
    // jitter still dominate, so a genuinely faster node wins.
    final age = h.measuredAt == null ? 90 : DateTime.now().difference(h.measuredAt!).inMinutes.clamp(0, 90);
    return h.score +
        age * 2 +
        (100 - h.reliability) * 4 +
        (100 - insight(v).securityScore) * 3 -
        (v.id == lastHealthyId && h.alive ? 35.0 : 0.0);
  }

  /// Best-first candidate list; unknown profiles follow measured ones.
  List<Profile> ranked({String? country, String? excludeId}) {
    final list = availableProfiles
        .where(
          (v) =>
              !v.isDns &&
              !v.isAether &&
              v.id != excludeId &&
              !(fullDevice && v.protocol == 'serverless') &&
              (country == null || countryCodeOf(v) == country),
        )
        .toList();
    final scores = {for (final v in list) v.id: _rank(v)};
    list.sort((a, b) => scores[a.id]!.compareTo(scores[b.id]!));
    return list;
  }

  Profile? bestProfile({String? country}) {
    final list = ranked(country: country);
    if (list.isNotEmpty) return list.first;
    return country == null ? selected : null;
  }

  // Only use previously verified paths on distinct servers. The two-hop
  // variant requires Xray-compatible endpoints and never downgrades to one.
  (Profile, Profile)? pathPair({required bool relay}) {
    final seen = <String>{};
    Profile? first;
    for (final p in ranked()) {
      if (health[p.id]?.alive != true ||
          p.advanced['chainVia'] != null ||
          p.protocol == 'serverless' ||
          (relay && !const {'ss', 'trojan', 'vless', 'vmess'}.contains(p.protocol)))
        continue;
      final host = insight(p).host.toLowerCase();
      if (host.isEmpty || !seen.add(host)) continue;
      if (first != null) return (first, p);
      first = p;
    }
    return null;
  }

  Future<void> connect({
    bool? fastest,
    String? country,
    Profile? only,
    Profile? challenger,
    bool? rememberDirect,
    Profile? entry,
  }) async {
    if (busy) return;
    // Double-tapping another profile is an explicit switch request. Stop the
    // current path cleanly before starting the requested profile.
    if (status.isActive) {
      if (only == null || status.profileId == only.id) return;
      await disconnect();
      if (busy || status.isActive) return;
    }
    _rememberStop(false);
    final request = ++_epoch;
    _pendingExit = null;
    final smart = only == null && (country != null || (fastest ?? autoBest));
    final cold = !profiles.any(
      (p) =>
          available(p) &&
          !p.isAether &&
          (country == null || countryCodeOf(p) == country) &&
          health[p.id]?.alive == true,
    );
    busy = true;
    notifyListeners();
    try {
      if (only == null && bootstrappingSubscriptions && !profiles.any((p) => !p.isAether && available(p))) {
        final first = Completer<void>();
        void check() {
          if (!first.isCompleted &&
              (!bootstrappingSubscriptions || profiles.any((p) => !p.isAether && available(p))))
            first.complete();
        }

        addListener(check);
        try {
          await first.future.timeout(const Duration(seconds: 28), onTimeout: () {});
        } finally {
          removeListener(check);
        }
      }
      if (_disposed) return;
      if (!capabilitiesLoaded) await refreshCapabilities();
      if (smart && cold && !_disposed) await _quickRadar(country);
    } finally {
      busy = false;
      notifyListeners();
    }
    if (_disposed || request != _epoch || _manualStop) return;
    Profile? p = only?.copy();
    if (p == null && smart) p = bestProfile(country: country)?.copy();
    if (p == null && country != null) {
      lastMessage = tr('برای این کشور مسیر قابل استفاده‌ای پیدا نشد.', 'No available path for this country.');
      notifyListeners();
      return;
    }
    p ??= selected?.copy();
    if (p != null && p.isAether && only == null && (smart || bootstrappingSubscriptions)) {
      lastMessage = tr(
        'هنوز مسیر آماده‌ای پیدا نشد؛ منابع را بررسی کنید',
        'No route ready yet. Check subscriptions.',
      );
      notifyListeners();
      return;
    }
    if (p == null) {
      lastMessage = s.t('noProfile');
      notifyListeners();
      return;
    }
    if (Platform.isWindows && fullDevice && p.isDns) {
      lastMessage = tr(
        'برای تونل ویندوز یک کانفیگ سروردار انتخاب کنید.',
        'Windows TUN requires a remote proxy profile.',
      );
      notifyListeners();
      return;
    }
    if (fullDevice && p.protocol == 'serverless') {
      lastMessage = tr(
        'این روش از خروجی مستقیم استفاده می‌کند. برای تونل کامل یک سرور انتخاب کنید.',
        'This method uses direct egress. Select a remote server for full tunnel.',
      );
      notifyListeners();
      return;
    }
    if (only != null && profiles.any((profile) => profile.id == only.id) && selectedId != only.id) {
      selectedId = only.id;
      unawaited(_save());
    }
    // An explicitly requested profile carries its own route/guard policy;
    // smart auto-connect keeps the user's currently selected policy.
    final policy = only ?? selected ?? p;
    p
      ..routing = policy.routing
      ..customRules = List.of(policy.customRules)
      ..fragment = policy.fragment
      ..network = policy.network
      ..blockIPv6 = policy.blockIPv6
      ..blockSTUN = policy.blockSTUN
      ..killSwitch = policy.killSwitch;
    // A full-device session must not inherit DIRECT domain exceptions.
    // Preserve explicit BLOCK rules without modifying the saved profile.
    if (fullDevice && !p.isDns) {
      final blocks = p.routing == 'custom'
          ? p.customRules.where((rule) => rule.trim().startsWith('block:')).toList()
          : <String>[];
      p
        ..routing = blocks.isEmpty ? 'global' : 'custom'
        ..customRules = blocks
        ..blockIPv6 = true
        ..blockSTUN = true;
    }
    p.advanced
      ..remove('raceProfiles')
      ..remove('suggestProfiles')
      ..['cleanIp'] = cleanIp && smart
      ..['batterySaver'] = batterySaver;
    p
      ..socksPort = socksPort
      ..httpPort = socksPort < 65534 ? socksPort + 1 : socksPort - 1;
    _lastPorts = [p.socksPort, p.httpPort];
    if (smart && !p.isDns) {
      final primaryId = p.id;
      var raceList = ranked(country: country, excludeId: primaryId);
      if (cold) {
        // Mix every protocol family: reachable TCP hosts first, plus a few
        // UDP-style engines (WARP, Hysteria2, WireGuard, Serverless) that a TCP
        // radar cannot see but that often work when TCP is filtered.
        // Local DNS or TCP preflight can fail when the native resolver succeeds.
        final tcp = raceList.where(_tcpCapable).toList();
        final udp = raceList.where((v) => !_tcpCapable(v)).take(4).toList();
        raceList = [...tcp.take(4), ...udp, ...tcp.skip(4)];
      }
      p.advanced['raceProfiles'] = raceList.take(batterySaver ? 10 : 24).map((v) {
        final copy = v.copy()..advanced.remove('raceProfiles');
        return copy.toJson();
      }).toList();
    }
    if (challenger != null || entry != null) {
      p.advanced
        ..remove('suggestProfiles')
        ..['cleanIp'] = false;
      if (entry != null) {
        p.advanced['chainVia'] = entry.shareLink;
      } else {
        p.advanced['pairRace'] = true;
        p.advanced['raceProfiles'] = [challenger!.toJson()];
      }
    }
    if (_remote != null && _remote!.id != p.id) {
      ProfileInsight.forget(_remote!.id);
    }
    _remote = p.id.startsWith('radar-') ? p.copy() : null;
    _countryLock = country;
    _specialPath = p.kind == 'sohrabissh' || entry != null || p.advanced['chainVia'] != null || p.isDns;
    _sentFor = '';
    _stickyStartError = null;
    upHistory.fillRange(0, upHistory.length, 0.0);
    downHistory.fillRange(0, downHistory.length, 0.0);
    idleSealed = false;
    haptic();
    busy = true;
    _restartTimer();
    notifyListeners();
    try {
      if (mode == 'vpn' && bridge.supportsVpn && !await bridge.prepareVpn()) {
        lastMessage = s.t('vpnDenied');
        return;
      }
      if (_disposed || _manualStop || request != _epoch) return;
      _startingNative = true;
      _cancelDownloads();
      final error = await bridge.start(
        p,
        mode: mode,
        systemProxy: mode == 'proxy' && systemProxy && bridge.supportsSystemProxy,
        splitMode: mode == 'vpn' ? splitMode : 'off',
        apps: mode == 'vpn' && splitMode != 'off' ? splitApps.toList() : const [],
      );
      if (_disposed || request != _epoch || _manualStop) return;
      if (error != null) {
        lastMessage = error;
        _stickyStartError = error;
        status = EngineStatus({'state': 'error', 'error': error});
      } else {
        _stickyStartError = null;
        if (p.kind=='sohrabissh' && rememberDirect==true) {
          _pendingExit=(request,p.id);
        }
        status = EngineStatus({'state': 'connecting', 'profile': p.id});
      }
    } catch (e) {
      lastMessage = '$e';
      _stickyStartError = '$e';
      status = EngineStatus({'state': 'error', 'error': '$e'});
    } finally {
      _startingNative = false;
      busy = false;
      _restartTimer();
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    if (busy) return;
    _pendingExit=null;
    _rememberStop(true);
    _cancelDownloads();
    _atlasTried.clear();
    _atlasPaused = false;
    atlasTotal = atlasChecked = 0;
    _atlasPending = false;
    _wasConnected = false;
    haptic();
    busy = true;
    _epoch++;
    status = EngineStatus({'state': 'stopping'});
    notifyListeners();
    try {
      await bridge.stop();
      if (_remote != null) ProfileInsight.forget(_remote!.id);
      _remote = null;
      status = EngineStatus.idle();
      _wasConnected = false;
      _stickyStartError = null;
      _dismissedSuggest.clear();
      for (var i = 0; i < downHistory.length; i++) {
        downHistory[i] = 0;
        upHistory[i] = 0;
      }
      unawaited(_verifyIdle());
    } catch (e) {
      lastMessage = '$e';
      status = EngineStatus({'state': 'error', 'error': '$e'});
    } finally {
      busy = false;
      _restartTimer();
      notifyListeners();
    }
  }

  /// "Zero-footprint seal": after Disconnect, prove that nothing is listening.
  Future<void> _verifyIdle() async {
    idleSealed = false;
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    if (_disposed || status.isActive || busy) return;
    var closed = true;
    for (final port in _lastPorts) {
      if (port <= 0) continue;
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(milliseconds: 500),
        );
        socket.destroy();
        closed = false;
      } catch (_) {}
    }
    idleSealed = closed;
    idleSealedAt = DateTime.now();
    notifyListeners();
  }

  bool get _routeActive =>
      !_disposed &&
      !busy &&
      !_manualStop &&
      !_specialPath &&
      (status.isConnected || status.state == 'reconnecting') &&
      status.profileId.isNotEmpty &&
      status.raw['startedAt'] is num;
  bool get hasPathSuggestion =>
      _routeActive &&
      status.suggestId.isNotEmpty &&
      !_dismissedSuggest.contains(status.suggestId) &&
      byId(status.suggestId) != null;

  // Keep policy updates ordered. An old delivery cannot turn automatic changes
  // back on after a newer request has disabled them.
  Future<bool> _sendPlan({String approve = '', String reject = '', bool? enabled}) {
    if (!_routeActive) return Future.value(false);
    final session = status.raw['startedAt'], from = status.profileId;
    final generation = _epoch;
    final result = Completer<bool>();
    _routeSerial = _routeSerial.then((_) async {
      try {
        if (!_routeActive ||
            session != status.raw['startedAt'] ||
            from != status.profileId ||
            generation != _epoch) {
          result.complete(false);
          return;
        }
        final current = byId(from);
        final floor = current == null ? 100 : math.min(96, insight(current).securityScore);
        final now = DateTime.now();
        final choices = <Profile>[];
        final scores = <String, double>{};
        final preferred = approve.isNotEmpty ? approve : status.suggestId;
        for (final q in availableProfiles) {
          final h = health[q.id];
          if (q.id == from ||
              q.isDns ||
              q.isAether ||
              q.advanced['chainVia'] != null ||
              q.id == reject ||
              _dismissedSuggest.contains(q.id) ||
              h == null ||
              !h.alive ||
              h.measuredAt == null ||
              now.difference(h.measuredAt!) > const Duration(minutes: 30) ||
              (_countryLock != null && countryCodeOf(q) != _countryLock))
            continue;
          final facts = insight(q);
          if (facts.insecure ||
              facts.securityScore < math.max(70, floor) ||
              !const {
                'tuic',
                'anytls',
                'hysteria',
                'hysteria2',
                'wireguard',
                'trojan',
                'vless',
                'vmess',
              }.contains(q.protocol))
            continue;
          if (h.successes + h.totalFailures >= 3 && h.reliability < 60) continue;
          scores[q.id] = q.id == preferred ? -1 : _rank(q);
          choices.add(q);
        }
        choices.sort((a, b) => scores[a.id]!.compareTo(scores[b.id]!));
        final hosts = <String>{};
        final picked = <Profile>[];
        for (final q in choices) {
          if (hosts.add(insight(q).host.toLowerCase())) picked.add(q);
          if (picked.length == 8) break;
        }
        if (approve.isNotEmpty && !picked.any((p) => p.id == approve)) {
          result.complete(false);
          return;
        }
        final payload = <Map<String, dynamic>>[];
        var bytes = 0;
        for (final q in picked) {
          final profile = q.toJson()..remove('advanced');
          bytes += utf8.encode(jsonEncode(profile)).length;
          if (bytes > 440000) break;
          payload.add(profile);
        }
        await bridge.updateRoutes({
          'session': session,
          'from': from,
          'choices': payload,
          'auto': enabled ?? autoSwitch,
          'approve': approve,
          'reject': reject,
        });
        _sentFor = from;
        _lastPlan = now;
        result.complete(true);
      } catch (_) {
        result.complete(false);
      }
    });
    return result.future;
  }

  Future<void> setAutoSwitch(bool value) async {
    if (routeUpdating || busy) return;
    routeUpdating = true;
    notifyListeners();
    try {
      if (_routeActive && !await _sendPlan(enabled: value)) {
        lastMessage = tr(
          'تغییر حالت در هسته تأیید نشد. دوباره تلاش کنید.',
          'Engine did not confirm the change. Retry.',
        );
        return;
      }
      autoSwitch = value;
      await _prefs.setBool('switchVerifiedV1', value);
    } finally {
      routeUpdating = false;
      notifyListeners();
    }
  }

  Future<void> acceptSuggestion() async {
    if (!hasPathSuggestion || routeUpdating) return;
    final id = status.suggestId;
    routeUpdating = true;
    notifyListeners();
    try {
      if (!await _sendPlan(approve: id)) lastMessage = tr('اعتبار پیشنهاد تمام شد.', 'Offer expired.');
    } finally {
      routeUpdating = false;
      notifyListeners();
    }
  }

  void dismissSuggestion() {
    final id = status.suggestId;
    if (id.isEmpty) return;
    _dismissedSuggest.add(id);
    unawaited(_sendPlan(reject: id));
    notifyListeners();
  }

  /// One bounded, user-triggered sweep that spreads probes over countries so
  /// the globe fills in. Runs only while disconnected.
  Future<void> discoverSample({int limit = 36}) async {
    if (discovering || status.isActive || busy) return;
    final generation = _epoch;
    discovering = true;
    notifyListeners();
    try {
      final picks = <Profile>[];
      final seen = <String>{};
      bool fresh(Profile p) {
        final h = health[p.id];
        return h == null || (h.successes == 0 && h.failures == 0);
      }

      for (final p in availableProfiles) {
        if (p.isDns || p.isAether || !fresh(p)) continue;
        if (seen.add(countryCodeOf(p))) picks.add(p);
        if (picks.length >= limit) break;
      }
      for (final p in availableProfiles) {
        if (picks.length >= limit) break;
        if (p.isDns || p.isAether || !fresh(p) || picks.contains(p)) continue;
        picks.add(p);
      }
      final width = Platform.isAndroid ? 2 : 3;
      for (
        var i = 0;
        i < picks.length && generation == _epoch && !_disposed && !status.isActive && _foreground;
        i += width
      ) {
        await Future.wait(picks.skip(i).take(width).map((p) => ping(p)));
      }
    } finally {
      discovering = false;
      notifyListeners();
    }
  }

  void select(String id) {
    if (status.isActive || busy || !availableProfiles.any((p) => p.id == id)) return;
    selectedId = id;
    unawaited(_save());
    notifyListeners();
  }

  void upsertProfile(Profile p) {
    final i = profiles.indexWhere((e) => e.id == p.id);
    if (i >= 0) {
      profiles[i] = p;
    } else {
      profiles.add(p);
    }
    ProfileInsight.forget(p.id);
    _dedupe.add(insight(p).dedupe);
    selectedId ??= p.id;
    _changed();
    _schedule(profiles: true);
    unawaited(_save());
    notifyListeners();
  }

  void deleteProfile(String id) {
    _sealed.remove(id);
    if (status.isActive || busy) return;
    final i = profiles.indexWhere((p) => p.id == id);
    if (i < 0) return;
    _deletedIndex = i;
    _deleted = profiles.removeAt(i);
    _dedupe.remove(insight(_deleted!).dedupe);
    _deletedSource = profileSources.remove(id);
    _deletedFavorite = favorites.remove(id);
    if (selectedId == id) selectedId = null;
    _changed();
    _schedule(profiles: true, meta: true);
    unawaited(_save());
    notifyListeners();
  }

  void undoDelete() {
    final p = _deleted;
    if (p == null || profiles.any((v) => v.id == p.id)) return;
    profiles.insert(_deletedIndex.clamp(0, profiles.length).toInt(), p);
    _dedupe.add(insight(p).dedupe);
    if (_deletedSource != null) profileSources[p.id] = _deletedSource!;
    if (_deletedFavorite) favorites.add(p.id);
    _deleted = null;
    _changed();
    _schedule(profiles: true, meta: true);
    unawaited(_save());
    notifyListeners();
  }

  void duplicateProfile(Profile p) => upsertProfile(
    p.copy()
      ..id = Profile.newId()
      ..name = '${p.name} ✦',
  );
  void toggleFavorite(String id) {
    if (!favorites.remove(id)) favorites.add(id);
    unawaited(_save());
    notifyListeners();
  }

  // ------------------------------------------------------------ import

  Future<bool> importText(String text) async {
    final trimmed = text.trim();
    final uri = Uri.tryParse(trimmed);
    if (!trimmed.contains('\n') && const {'https', 'hiddify', 'v2rayng'}.contains(uri?.scheme)) {
      return addSubscription(trimmed);
    }
    if (importing) return false;
    importing = true;
    notifyListeners();
    try {
      if (text.length > SubscriptionClient.maxBytes) throw const FormatException('Import exceeds 8 MiB');
      final imported = await _parse(text);
      if (imported.isEmpty) throw FormatException(s.t('importFail'));
      var count = 0;
      Profile? last;
      for (final p in imported) {
        if (profiles.length >= 6000) break;
        if (!_admit(p)) continue;
        profiles.add(p);
        count++;
        last = p;
      }
      if (last != null && available(last) && !status.isActive) selectedId = last.id;
      lastMessage = '${s.t('imported')}: ${s.n(count)}';
      _changed();
      _schedule(profiles: true);
      await _save();
      return true;
    } catch (e) {
      lastMessage = '$e';
      return false;
    } finally {
      importing = false;
      notifyListeners();
    }
  }

  /// Deduplicates by server identity (not by display name) and keeps ids unique.
  bool _admit(Profile p) {
    final key = insight(p).dedupe;
    if (_dedupe.contains(key) ||
        (p.shareLink.isNotEmpty && profiles.any((v) => v.shareLink == p.shareLink))) {
      ProfileInsight.forget(p.id);
      return false;
    }
    if (profiles.any((v) => v.id == p.id)) {
      ProfileInsight.forget(p.id);
      p.id = Profile.newId();
    }
    _dedupe.add(insight(p).dedupe);
    return true;
  }

  Future<List<Profile>> _parse(String text) async {
    Object? coreError;
    try {
      final list = await bridge.importLinks(text);
      if (list.isNotEmpty) return list;
    } catch (error) {
      coreError = error;
    }
    final local = Profile.tryImport(text);
    if (local != null &&
        (local.shareLink.isNotEmpty || (local.isDns && local.domains.isNotEmpty && local.key.isNotEmpty)))
      return [local];
    if (coreError != null) throw coreError;
    return [];
  }

  /// Adds a ready-made technique (Serverless, WARP, MASQUE…) as a profile.
  Future<Profile?> addLink(String link, {bool connectNow = false}) async {
    final generation = _epoch;
    try {
      final list = await bridge.importLinks(link);
      if (list.isEmpty) return null;
      final p = list.first;
      final existing = profiles.where((v) => v.shareLink == p.shareLink).toList();
      final target = existing.isNotEmpty ? existing.first : p;
      if (existing.isEmpty) {
        if (profiles.any((v) => v.id == p.id)) p.id = Profile.newId();
        profiles.add(p);
        _dedupe.add(insight(p).dedupe);
        _changed();
        _schedule(profiles: true);
      }
      if (connectNow && !_disposed && generation == _epoch) {
        if (status.isActive) await disconnect();
        await connect(only: target);
      }
      notifyListeners();
      return target;
    } catch (e) {
      lastMessage = '$e';
      notifyListeners();
      return null;
    }
  }

  bool presetAvailable(TechniquePreset t) => t.needs.isEmpty || coreCapabilities[t.needs] == true;
  List<TechniquePreset> get presetsForOperator => techniquePresets
      .where((t) => t.operators.isEmpty || operator == 'auto' || t.operators.contains(operator))
      .toList();

  /// Adds all usable presets of a group so the race can pick the winner.
  Future<int> addPresetGroup(String group) async {
    var added = 0;
    for (final t in presetsForOperator.where((t) => t.group == group && presetAvailable(t))) {
      if (profiles.any((v) => v.shareLink.split('#').first == t.link.split('#').first)) continue;
      if (await addLink(t.link) != null) added++;
    }
    return added;
  }

  Future<void> addWarpChain(Profile hop, {bool connectNow = true}) async {
    if (hop.isDns || hop.isAether || hop.protocol == 'warp' || hop.protocol == 'serverless') {
      lastMessage = tr(
        'زنجیرهٔ WARP به یک کانفیگ سرور‌دار نیاز دارد',
        'WARP chain needs a server-based config',
      );
      notifyListeners();
      return;
    }
    await addLink(warpChainLink(hop.shareLink, hop.name), connectNow: connectNow);
  }

  /// WireGuard (e.g. Proton VPN free) dialed through public WARP.
  void setChainViaWarp(Profile p, bool enabled) {
    final copy = p.copy();
    if (enabled) {
      copy.advanced['chainVia'] = warpHopLink;
    } else {
      copy.advanced.remove('chainVia');
    }
    upsertProfile(copy);
  }

  // ------------------------------------------------------------ probes

  Future<void> ping(Profile p, {bool geo = true, bool quiet = false}) async {
    final generation = _epoch;
    final limit = probeSlots;
    if (!available(p) || pinging.contains(p.id) || pinging.length >= limit) return;
    pinging.add(p.id);
    if (!quiet) notifyListeners();
    try {
      final info = await bridge
          .pingInfo(p, geo: geo)
          .timeout(p.isAether ? const Duration(minutes: 8, seconds: 10) : const Duration(seconds: 34));
      if (_disposed || generation != _epoch || (quiet && !profiles.contains(p))) return;
      health
          .putIfAbsent(p.id, () => ProfileHealth())
          .success(
            (info['delayMs'] as num).toInt(),
            DateTime.now(),
            country: info['country'] as String?,
            exitIp: info['exitIp'] as String?,
            colo: info['colo'] as String?,
          );
    } catch (e) {
      if (_disposed || generation != _epoch) return;
      // Missing bridge/plugin and malformed responses are not real probe evidence.
      if (e is TimeoutException ||
          (e is HttpException && e.message.contains('probe_failed:')) ||
          (e is PlatformException && e.code == 'PROBE_FAILED')) {
        health.putIfAbsent(p.id, () => ProfileHealth()).failure(DateTime.now());
      }
      if (!quiet && visiblePage != 'home') lastMessage = '${p.name}: $e';
    } finally {
      pinging.remove(p.id);
      _version++;
      if (!_disposed) _schedule(meta: true, delay: const Duration(seconds: 12));
      if (quiet) {
        _atlasRefresh ??= Timer(const Duration(milliseconds: 250), () {
          _atlasRefresh = null;
          if (!_disposed) notifyListeners();
        });
      } else {
        notifyListeners();
      }
    }
  }

  bool scanning = false;
  bool _stopScan = false;
  int scanDone = 0, scanSize = 0;
  void stopProfileScan() {
    _stopScan = true;
    notifyListeners();
  }

  Future<void> pingAll() => scanProfiles([
    ...availableProfiles.where((p) => !p.isAether),
    ...availableProfiles.where((p) => p.isAether),
  ]);
  Future<void> scanProfiles(Iterable<Profile> targets) async {
    if (scanning || busy || _disposed || checkingCountries || pinging.isNotEmpty) return;
    final list = targets.where((p) => !status.isConnected || p.id != status.profileId).toList();
    final generation = _epoch;
    scanning = true;
    _stopScan = false;
    scanSize = list.length;
    scanDone = 0;
    notifyListeners();
    var cursor = 0;
    final width = probeSlots;
    Future<void> worker() async {
      while (!_stopScan &&
          generation == _epoch &&
          !_disposed &&
          _foreground &&
          !busy &&
          cursor < list.length) {
        final p = list[cursor++];
        if (!profiles.contains(p) || p.id == status.profileId && status.isConnected) continue;
        await ping(p, quiet: true);
        scanDone++;
      }
    }

    try {
      await Future.wait(List.generate(width, (_) => worker()));
    } finally {
      scanning = false;
      notifyListeners();
    }
  }

  /// Smart scout: a few real tunnel probes at a time, unmeasured profiles
  /// first and spread across countries, so the globe fills in and the next
  /// connect already knows the fastest paths. Bounded per app session.
  void _maybeScout() {
    // Never probe while a tunnel is up or starting: user traffic comes first and
    // every probe is a whole extra proxy instance in RAM.
    if (scanning ||
        serverProbing ||
        checkingCountries ||
        _atlasPaused ||
        _pauseAutomaticProbes ||
        _manualStop ||
        !scout ||
        !_foreground ||
        busy ||
        status.isActive ||
        pinging.isNotEmpty ||
        _scoutBudget <= 0)
      return;
    if (visiblePage != 'home' && visiblePage != 'profiles') return;
    final every = batterySaver
        ? const Duration(seconds: 120)
        : (Platform.isAndroid ? const Duration(seconds: 16) : const Duration(seconds: 10));
    final now = DateTime.now();
    if (now.difference(_lastScout) < every) return;
    _lastScout = now;
    final width = probeSlots;
    final fresh = <Profile>[];
    final stale = <Profile>[];
    final seenCountries = <String>{};
    for (final p in availableProfiles) {
      if (p.isDns || p.isAether) continue;
      final h = health[p.id];
      if (h == null || (h.successes == 0 && h.failures == 0)) {
        final c = countryCodeOf(p);
        if (seenCountries.add(c))
          fresh.insert(0, p);
        else
          fresh.add(p);
      } else if (h.measuredAt != null &&
          now.difference(h.measuredAt!) > const Duration(hours: 3) &&
          h.failures < 3) {
        stale.add(p);
      }
      if (fresh.length > 64) break;
    }
    final picks = [...fresh, ...stale].take(width).toList();
    if (picks.isEmpty) return;
    _scoutBudget -= picks.length;
    unawaited(Future.wait(picks.map((p) => ping(p))));
  }

  // ------------------------------------------------------------ countries

  Map<String, CountryStat> get countryStats {
    if (_statsVersion == _version) return _stats;
    final out = <String, CountryStat>{};
    for (final p in availableProfiles) {
      final iso = countryCodeOf(p);
      final st = out.putIfAbsent(iso, () => CountryStat(iso));
      final h = health[p.id];
      st.catalogued++;
      if (h != null && (h.successes + h.totalFailures) > 0) {
        st.measured++;
        st._reliabilitySum += h.reliability;
      }
      // The atlas is a live network map, not a directory of untested or dead
      // endpoints. A node appears only after a successful tunneled HTTPS probe.
      if (h?.alive != true || h?.delayMs == null) continue;
      final ins = insight(p);
      st.total++;
      st.alive++;
      st.members.add(p);
      st._securitySum += ins.securityScore;
      if (ins.leakRisk == 'low') st.leakSafe++;
      if (ins.cdn) st.cdn++;
      st.protocols.update(ins.protocol, (v) => v + 1, ifAbsent: () => 1);
      st._delaySum += h!.delayMs!;
      if (st.bestDelay == 0 || h.delayMs! < st.bestDelay) st.bestDelay = h.delayMs!;
    }
    _stats = out;
    _statsVersion = _version;
    return out;
  }

  int _rankedAt = -1;
  List<CountryStat> _countries = const [];
  List<CountryStat> get rankedCountries {
    if (_rankedAt == _version) return _countries;
    final list = countryStats.values.where((c) => c.alive > 0).toList()
      ..sort((a, b) {
        if (a.iso != b.iso && (a.iso == 'XX' || b.iso == 'XX')) return a.iso == 'XX' ? 1 : -1;
        if (fastestCountries && a.bestDelay != b.bestDelay) return a.bestDelay.compareTo(b.bestDelay);
        final byAlive = b.alive.compareTo(a.alive);
        return byAlive != 0 ? byAlive : b.confidence.compareTo(a.confidence);
      });
    _rankedAt = _version;
    return _countries = list;
  }

  int get mappedCountries => rankedCountries.where((c) => c.iso != 'XX').length;

  int get healthyProfileCount => rankedCountries.fold<int>(0, (sum, country) => sum + country.alive);

  void focus(String? iso) {
    focusCountry = iso;
    notifyListeners();
  }

  /// Context-aware next steps shown after (and before) the first connection.
  List<Suggestion> get suggestions {
    final out = <Suggestion>[];
    final active = status.isConnected ? byId(status.profileId) : null;
    if (active != null) {
      final ins = insight(active);
      if (!active.isAether &&
          ins.protocol != 'warp' &&
          ins.protocol != 'serverless' &&
          coreCapabilities['warp'] == true) {
        out.add(
          Suggestion(
            'warpchain',
            'زنجیرهٔ WARP روی همین کانفیگ',
            'WARP chain on this config',
            'آی‌پی خروجی تمیز Cloudflare برای سایت‌هایی که آی‌پی دیتاسنتر را می‌بندند',
            'Clean Cloudflare exit IP for sites that block datacenter IPs',
            () => addWarpChain(active),
          ),
        );
      }
      if (ins.cdn && !cleanIp) {
        out.add(
          Suggestion(
            'cleanip',
            'تقویت آی‌پی تمیز CDN',
            'CDN clean-IP booster',
            'لبه‌های سالم Cloudflare را هم مسابقه می‌دهد',
            'Also races healthy Cloudflare edges',
            () async => setCleanIp(true),
          ),
        );
      }
    }
    if (!profiles.any((p) => p.protocol == 'serverless') && coreCapabilities['serverless'] == true) {
      out.add(
        Suggestion(
          'serverless',
          'Serverless-for-Iran',
          'Serverless-for-Iran',
          'بدون سرور، برای گوگل/یوتیوب با تکه‌تکه‌سازی TLS',
          'No server: TLS fragmentation for Google/YouTube',
          () async {
            await addPresetGroup('serverless');
          },
        ),
      );
    }
    if (!profiles.any((p) => p.shareLink.contains('transport=h2') && p.shareLink.contains('sni=')) &&
        coreCapabilities['aether'] == true) {
      out.add(
        Suggestion(
          'masque',
          'MASQUE-h2 با SNI فریبنده',
          'MASQUE-h2 with decoy SNI',
          'ایرانسل: chatgpt.com · همراه اول: grok.com',
          'Irancell: chatgpt.com · MCI: grok.com',
          () async {
            await addPresetGroup('masque');
          },
        ),
      );
    }
    if (!profiles.any((p) => p.protocol == 'warp') && coreCapabilities['warp'] == true) {
      out.add(
        Suggestion(
          'warp',
          'WARP عمومی',
          'Public WARP',
          'ثبت خودکار و چند درگاه برای مسابقه',
          'Auto-registration and several ports to race',
          () async {
            await addPresetGroup('warp');
          },
        ),
      );
    }
    return out;
  }

  // ------------------------------------------------------------ subscriptions

  Future<bool> addSubscription(String url, {String name = '', String group = '', int limit = 400}) async {
    try {
      final original = Uri.parse(SubscriptionClient.unwrap(url));
      final uri = SubscriptionClient.validateUrl(original.toString());
      if (name.isEmpty && original.hasFragment) {
        name = Uri.decodeComponent(original.fragment).replaceAll(RegExp(r'[\r\n]'), ' ').trim();
        if (name.length > 96) name = name.substring(0, 96);
      }
      if (subscriptions.length >= 200) throw const FormatException('Maximum 200 subscriptions');
      final existing = subscriptions.where((s) => s.url == uri.toString()).toList();
      if (existing.isNotEmpty) return await refreshSubscription(existing.first);
      final source = Subscription(
        id: Profile.newId(),
        url: uri.toString(),
        name: name,
        group: group,
        limit: limit,
      );
      subscriptions.add(source);
      final ok = await refreshSubscription(source);
      // Keep a valid subscription after transient failures so it can be
      // retried from the list or after the first tunnel comes online.
      if (!ok)
        lastMessage = tr(
          'اشتراک ذخیره شد؛ دریافت ناموفق بود. دوباره تلاش کنید.',
          'Subscription saved. Download failed, tap refresh to retry.',
        );
      _schedule(meta: true);
      notifyListeners();
      return ok;
    } catch (e) {
      lastMessage = '$e';
      notifyListeners();
      return false;
    }
  }

  bool isSubscribed(String url) => subscriptions.any((s) => s.url == url);

  // The supplied catalog contains multiple encodings of identical lists.
  // Keep source ownership and cap additional rows per new bulk source.
  Future<void> addCatalogGroup(List<CatalogSource> group) async {
    if (loadingCatalog || _disposed) return;
    final queue = <Subscription>[];
    for (final c in group) {
      if (subscriptions.length >= 200) break;
      if (!c.supported || isSubscribed(c.url)) continue;
      final sub = Subscription(
        id: Profile.newId(),
        url: c.url,
        name: c.name,
        group: c.group,
        limit: math.min(28, c.limit),
      );
      subscriptions.add(sub);
      queue.add(sub);
    }
    if (queue.isEmpty) return;
    loadingCatalog = true;
    catalogDone = 0;
    catalogTotal = queue.length;
    _schedule(meta: true);
    notifyListeners();
    final generation = _epoch;
    try {
      await runPool(queue, sourceSlots, (sub) async {
        if (_disposed || generation != _epoch || !_foreground) return;
        await refreshSubscription(sub, timeout: const Duration(seconds: 28));
        catalogDone++;
        notifyListeners();
      });
    } finally {
      loadingCatalog = false;
      notifyListeners();
    }
  }

  Future<void> toggleCatalog(CatalogSource c, bool on) async {
    if (on) {
      await addSubscription(c.url, name: c.name, group: c.group, limit: c.limit);
    } else {
      final s = subscriptions.where((v) => v.url == c.url).firstOrNull;
      if (s != null) removeSubscription(s.id, dropProfiles: true);
    }
  }

  Duration _refreshInterval(Subscription source) {
    if (batterySaver) return const Duration(hours: 3);
    if (source.count == 0 || source.via == 'mirror') return const Duration(minutes: 12);
    return Duration(minutes: (healthyProfileCount < 5 ? 15 : 45) + source.id.hashCode.abs() % 5);
  }

  Future<void> refreshDueSubscriptions({bool force = false, bool retryFailed = false}) async {
    if ((!autoRefresh && !force) || !_foreground || _disposed || loadingCatalog || (!force && _manualStop))
      return;
    if (Platform.environment.containsKey('FLUTTER_TEST')) return; // no network in unit tests
    if (_dueRunning || (!force && status.isActive && !status.isConnected)) return;
    final now = DateTime.now();
    final retryAfter = batterySaver ? const Duration(minutes: 15) : const Duration(minutes: 2);
    final due = subscriptions.where((source) {
      if ((source.cooling &&
              (!retryFailed || source.lastError == 'limited') &&
              (!force || source.lastError == 'limited')) ||
          refreshing.contains(source.id))
        return false;
      if (force) return true;
      final checked = source.refreshedAt;
      if (checked == null) return !bootstrappingSubscriptions;
      final age = now.difference(checked);
      if (source.lastError.isNotEmpty) return retryFailed || age >= retryAfter;
      return age >= _refreshInterval(source);
    }).toList();
    final generation = _epoch;
    final scheduled = {for (final s in due) s.id: s.refreshedAt};
    due.sort((a, b) {
      if ((a.count == 0) != (b.count == 0)) return a.count == 0 ? -1 : 1;
      return (a.refreshedAt?.millisecondsSinceEpoch ?? 0).compareTo(
        b.refreshedAt?.millisecondsSinceEpoch ?? 0,
      );
    });
    _dueRunning = true;
    try {
      await runPool(due, sourceSlots, (source) async {
        if (!_disposed && generation == _epoch && scheduled[source.id] == source.refreshedAt) {
          await refreshSubscription(source);
        }
      });
    } finally {
      _dueRunning = false;
    }
  }

  Future<bool> refreshSubscription(
    Subscription source, {
    Duration timeout = const Duration(seconds: 50),
  }) async {
    if (_disposed || !subscriptions.contains(source) || refreshing.contains(source.id)) return false;
    SubscriptionClient? activeDownload;
    if (source.cooling && source.lastError == 'limited') return false;
    final startedOffline = !status.isConnected;
    final generation = _epoch;
    final oldError = source.lastError;
    refreshing.add(source.id);
    source.lastError = '';
    notifyListeners();
    try {
      // During startup and handover wait for the tunnel instead of
      // creating a fresh connection on the excluded Android application UID.
      if ((status.isActive || _startingNative) && !status.isConnected) {
        throw const HttpException('Tunnel not ready yet');
      }
      final proxy = status.isConnected ? status.httpAddr : '';
      if (status.isConnected && proxy.isEmpty) throw const HttpException('Local HTTP tunnel unavailable');
      final owned = profiles.where((p) => profileSources[p.id] == source.id).length;
      if (owned == 0 || owned != source.count || source.via == 'mirror') {
        source
          ..etag = ''
          ..modified = '';
      }
      List<Profile>? decoded;
      String? decodedText;
      final client =
          _client ??
          SubscriptionClient(
            accept: (body) async {
              if (_disposed || !subscriptions.contains(source)) throw StateError('Source removed');
              final candidates = await bridge.importLinks(body);
              if (!candidates.any((p) => p.shareLink.isNotEmpty && (!capabilitiesLoaded || available(p))))
                return false;
              if (owned >= 20 &&
                  candidates
                              .where((p) => p.shareLink.isNotEmpty && (!capabilitiesLoaded || available(p)))
                              .take((owned + 4) ~/ 5)
                              .length *
                          5 <
                      owned)
                return false;
              decodedText = body;
              decoded = candidates;
              return true;
            },
          );
      if (_client == null) {
        activeDownload = client;
        _downloads.add(client);
      }
      final result = await client.fetch(
        source,
        tunnelProxy: proxy,
        maxDuration: timeout,
        attemptTimeout: timeout <= const Duration(seconds: 30)
            ? const Duration(seconds: 9)
            : const Duration(seconds: 20),
      );
      if (_disposed || !subscriptions.contains(source)) return false;
      if (generation != _epoch || startedOffline == status.isConnected)
        throw const HttpException('Connection changed');
      final now = DateTime.now();
      if (result.text != null) {
        final imported = decodedText == result.text && decoded != null
            ? decoded!
            : await _parse(result.text!);
        if (!capabilitiesLoaded) await refreshCapabilities();
        if (_disposed || !subscriptions.contains(source)) return false;
        if (generation != _epoch || startedOffline == status.isConnected)
          throw const HttpException('Connection changed');
        mergeSource(
          source,
          imported,
          profiles: profiles,
          profileSources: profileSources,
          dedupe: _dedupe,
          keep: {selectedId, status.profileId, ...favorites},
          available: (p) => !capabilitiesLoaded || available(p),
          onRemove: (id) {
            _atlasTried.remove(id);
            health.remove(id);
            tcpMs.remove(id);
          },
        );
        _changed();
        _schedule(profiles: true);
        _atlasPending = true;
        _lastPlan = DateTime.fromMillisecondsSinceEpoch(0);
      } else if (owned == 0 || (source.etag.isEmpty && source.modified.isEmpty)) {
        throw const FormatException('Missing cached profiles');
      }
      source
        ..lastSuccess = now
        ..failures = 0
        ..retryAt = null
        ..lastError = ''
        ..etag = result.via == 'mirror' ? '' : result.etag
        ..modified = result.via == 'mirror' ? '' : result.modified
        ..refreshedAt = now
        ..via = result.via;
      _schedule(meta: true);
      return true;
    } catch (e) {
      if (_disposed || !subscriptions.contains(source)) return false;
      if (generation != _epoch || startedOffline == status.isConnected || _startingNative) {
        source.lastError = oldError.isEmpty ? 'handover' : oldError;
        return false;
      }
      // Avoid retry storms on a failing subscription; manual refresh stays available.
      source.failures = math.min(8, source.failures + 1);
      source.retryAt = e is FeedBackoff
          ? e.until
          : DateTime.now().add(
              Duration(seconds: math.min(1800, 30 * (1 << source.failures)) + source.id.hashCode.abs() % 17),
            );
      final reason = e is FeedBackoff
          ? 'limited'
          : e is TimeoutException
          ? 'timeout'
          : e is FormatException
          ? 'format'
          : e is HandshakeException
          ? 'tls'
          : e is PlatformException || e is CoreApiException
          ? 'core'
          : 'download';
      source
        ..lastError = reason
        ..refreshedAt = DateTime.now();
      if (visiblePage != 'home') {
        lastMessage =
            '${tr('به‌روزرسانی ناموفق؛ پروفایل‌ها حفظ شدند', 'Refresh failed; profiles preserved')}: ${source.label}';
      }
      _schedule(meta: true);
      return false;
    } finally {
      _downloads.remove(activeDownload);
      refreshing.remove(source.id);
      if (startedOffline &&
          status.isConnected &&
          !_manualStop &&
          autoRefresh &&
          !source.cooling &&
          source.lastError.isNotEmpty &&
          !_disposed &&
          subscriptions.contains(source)) {
        unawaited(refreshSubscription(source));
      }
      notifyListeners();
    }
  }

  void removeSubscription(String id, {bool dropProfiles = false}) {
    subscriptions.removeWhere((s) => s.id == id);
    if (dropProfiles) {
      final ids = profileSources.entries.where((e) => e.value == id).map((e) => e.key).toSet()
        ..remove(status.profileId)
        ..removeAll(favorites);
      profiles.removeWhere((p) {
        if (!ids.contains(p.id)) return false;
        _dedupe.remove(insight(p).dedupe);
        ProfileInsight.forget(p.id);
        health.remove(p.id);
        return true;
      });
      _changed();
      _schedule(profiles: true);
    }
    profileSources.removeWhere((_, v) => v == id); // keep user profiles
    _schedule(meta: true);
    notifyListeners();
  }

  // ------------------------------------------------------------ privacy & scan

  Future<void> checkPrivacy() async {
    if (checkingPrivacy) return;
    checkingPrivacy = true;
    privacyResult = null;
    notifyListeners();
    try {
      privacyResult = await bridge.leakCheck();
    } catch (e) {
      privacyResult = {'error': '$e', 'tunneled': false};
    } finally {
      checkingPrivacy = false;
      notifyListeners();
    }
  }

  Future<String?> startScan(Profile p) async {
    if (!p.isDns) return tr('اسکن ریزالور فقط برای DNS است', 'Resolver scan is DNS-only');
    try {
      final error = await bridge.scanStart(p);
      scan = ScanStatus({'running': error == null, 'total': p.resolverCount});
      notifyListeners();
      return error;
    } catch (e) {
      return '$e';
    }
  }

  Future<void> stopScan() async {
    try {
      await bridge.scanStop();
    } catch (e) {
      lastMessage = '$e';
      notifyListeners();
    }
  }

  // ------------------------------------------------------------ settings

  void setTheme(String id) {
    themeId = id;
    haptic();
    unawaited(_save());
    notifyListeners();
  }

  void setLang(String value) {
    lang = value;
    unawaited(_save());
    notifyListeners();
  }

  void chooseHomeMode(String value) {
    if (status.isActive || busy || !bridge.supportsVpn) return;
    if (value == 'vpn') splitMode = 'off';
    if (value == 'proxy' && mode != 'proxy' && Platform.isWindows) systemProxy = false;
    setMode(value);
  }

  void setMode(String value) {
    if (status.isActive || busy) return;
    mode = value;
    unawaited(_save());
    notifyListeners();
  }

  void setSystemProxy(bool value) {
    systemProxy = value;
    unawaited(_save());
    notifyListeners();
  }

  void setSplit(String value, Set<String> apps) {
    if (busy || status.isActive) return;
    splitMode = value;
    splitApps = apps;
    unawaited(_save());
    notifyListeners();
  }

  void setHaptics(bool value) {
    haptics = value;
    unawaited(_save());
    notifyListeners();
  }

  void setMotion(bool value) {
    motion = value;
    unawaited(_save());
    notifyListeners();
  }

  void setBatterySaver(bool value) {
    batterySaver = value;
    _restartTimer();
    unawaited(_save());
    notifyListeners();
  }

  void setAutoRefresh(bool value) {
    autoRefresh = value;
    unawaited(_save());
    notifyListeners();
  }

  void setAutoBest(bool value) {
    autoBest = value;
    unawaited(_save());
    notifyListeners();
  }

  void setCleanIp(bool value) {
    cleanIp = value;
    unawaited(_save());
    notifyListeners();
  }

  /// Returns an error text, or null when the port was accepted.
  String? setSocksPort(String text) {
    final v = int.tryParse(text.trim());
    if (status.isActive || busy) return tr('اول اتصال را قطع کنید', 'Disconnect first');
    if (v == null || v < 1024 || v > 65534) {
      return tr('عددی بین ۱۰۲۴ و ۶۵۵۳۴ وارد کنید', 'Enter a number between 1024 and 65534');
    }
    socksPort = v;
    unawaited(_save());
    notifyListeners();
    return null;
  }

  void setScout(bool value) {
    scout = value;
    if (value) _scoutBudget = math.max(_scoutBudget, 200);
    unawaited(_save());
    notifyListeners();
  }

  void setOperator(String value) {
    operator = value;
    unawaited(_save());
    notifyListeners();
  }

  String? takeMessage() {
    final value = lastMessage;
    lastMessage = null;
    return value;
  }

  Future<void> shutdown() async {
    _timer?.cancel();
    await _linkSub?.cancel();
    await _save();
    await bridge.shutdown();
  }

  @override
  void dispose() {
    _disposed = true;
    _atlasRefresh?.cancel();
    _cancelDownloads();
    _timer?.cancel();
    _saveTimer?.cancel();
    _linkSub?.cancel();
    super.dispose();
  }
}

/// Unused-import guard for countryOf in callers that only need stats.
Country countryFor(CountryStat s) => countryOf(s.iso);
