import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/status.dart';
import '../data/flags.dart';
import '../data/geo.dart';
import '../models/profile.dart';
import '../widgets/ambient.dart';
import '../widgets/charts.dart';
import '../widgets/pars.dart';
import '../widgets/globe.dart';
import 'country_sheet.dart';
import 'privacy_page.dart';
import 'profile_editor.dart';
import 'techniques_page.dart';

class DashboardPage extends StatelessWidget {
  const DashboardPage({super.key, required this.state, required this.onOpenProfiles});
  final AppState state;
  final VoidCallback onOpenProfiles;

  Future<void> _pair(BuildContext context, bool relay) async {
    final pair = state.pathPair(relay: relay);
    if (pair == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(state.tr('دو سرور سالم و سازگار لازم است. ابتدا مسیرها را بررسی کنید.',
              'Check routes first. Two compatible healthy servers are needed.'))));
      return;
    }
    final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
                title: Text(relay
                    ? state.tr('مدار دوگانه', 'Double orbit')
                    : state.tr('رقابت دو مسیر', 'Twin sprint')),
                content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(relay
                          ? state.tr('ترافیک از هر دو سرور عبور می‌کند.',
                              'Traffic goes through both servers in order.')
                          : state.tr('اولین مسیر با پاسخ موفق انتخاب می‌شود.',
                              'Use the first path to pass the connection check.')),
                      const SizedBox(height: 14),
                      for (final p in [if (relay) pair.$2, pair.$1, if (!relay) pair.$2])
                        ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(relay ? Icons.route_rounded : Icons.bolt_rounded),
                            title: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                            subtitle: Text('${p.protocol.toUpperCase()} · ${state.health[p.id]?.delayMs} ms'))
                    ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false), child: Text(state.tr('لغو', 'Cancel'))),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true), child: Text(state.tr('اتصال', 'Connect')))
                ]));
    if (ok != true ||
        !context.mounted ||
        state.status.isActive ||
        state.busy ||
        !state.profiles.contains(pair.$1) ||
        !state.profiles.contains(pair.$2)) return;
    await state.connect(only: pair.$1, challenger: relay ? null : pair.$2, entry: relay ? pair.$2 : null);
  }

  Future<void> _press(BuildContext context) async {
    final st = state.status;
    if (state.busy) return;
    if (!st.isActive && state.availableProfiles.isEmpty) {
      if (state.bootstrappingSubscriptions) {
        await state.connect();
        return;
      }
      onOpenProfiles();
      return;
    }
    if (!st.isActive) {
      await state.connect();
      return;
    }
    final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              icon: const Icon(Icons.power_settings_new_rounded),
              title: Text(state.tr('قطع اتصال؟', 'Disconnect?')),
              content: Text(state.tr('تونل بسته می‌شود و ترافیک دیگر محافظت نمی‌شود.',
                  'The tunnel will close and traffic will no longer be protected.')),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(state.tr('بمان', 'Stay connected'))),
                FilledButton.tonal(
                    onPressed: () => Navigator.pop(ctx, true), child: Text(state.tr('قطع کن', 'Disconnect'))),
              ],
            ));
    if (ok == true) await state.disconnect();
  }

  @override
  Widget build(BuildContext context) {
    final st = state.status;
    final s = state.s;
    final t = state.theme;
    final wide = MediaQuery.sizeOf(context).width >= 1100;
    final width = MediaQuery.sizeOf(context).width;
    final active = st.isActive ? state.byId(st.profileId) : null;
    final stats = state.countryStats;
    final activeIso = countries.containsKey(st.exitCountry.toUpperCase())
        ? st.exitCountry.toUpperCase()
        : active == null
            ? null
            : state.countryCodeOf(active);
    final markers = [
      for (final c in stats.values)
        if (c.iso != 'XX' && c.alive > 0 && countries.containsKey(c.iso))
          GlobeMarker(
              iso: c.iso,
              count: c.alive,
              confidence: c.confidence,
              alive: c.alive,
              active: st.isConnected && c.iso == activeIso),
    ];

    final globe = Stack(alignment: Alignment.center, children: [
      EarthGlobe(
        markers: markers,
        animate: state.visiblePage == 'home' &&
            state.animate &&
            !state.batterySaver &&
            !MediaQuery.disableAnimationsOf(context),
        primary: t.secondary, accent: t.accent, warm: const Color(0xFFFFB84D),
        focusIso: state.focusCountry ?? (st.isConnected ? activeIso : null),
        connecting: st.isBusy || state.busy,
        rttMs: st.isConnected ? st.avgRttMs : 0,
        // Fewer frames when the tunnel is up and the user is not touching the globe.
        frameMs: state.batterySaver ? 66 : (st.isConnected ? 50 : 33),
        size: wide ? 470.0 : (width - 32).clamp(260.0, 420.0).toDouble(),
        onCountryTap: (iso) => showCountrySheet(context, state, iso),
      ),
      _PowerButton(state: state, onPressed: () => _press(context)),
    ]);

    String headline;
    if (st.isConnected) {
      final c = countryOf(activeIso);
      headline = '${c.name(s.isFa)} · ${st.avgRttMs.round()} ms';
    } else if (state.busy && !st.isActive) {
      headline = state.bootstrappingSubscriptions && !state.availableProfiles.any((p) => !p.isAether)
          ? state.tr('در انتظار اولین کانفیگ…', 'Waiting for the first profile…')
          : state.tr('در حال بررسی مسیر اتصال…', 'Checking the connection path…');
    } else if (st.state == 'error') {
      final message = st.displayError(s.isFa);
      headline = message.length > 90 ? '${message.substring(0, 90)}…' : message;
    } else if (st.isBusy || state.busy) {
      headline = st.progress.isNotEmpty
          ? st.progress
          : state.tr('در حال مسابقهٔ سریع‌ترین مسیرها…', 'Racing the fastest paths…');
    } else {
      headline = state.autoBest
          ? state.tr('لمس کنید: اتصال خودکار به سریع‌ترین', 'Tap: auto-connect to the fastest')
          : state.tr('لمس کنید تا وصل شوید', 'Tap to connect');
    }

    final status = Column(children: [
      Text(state.busy && !st.isActive ? state.tr('در حال آماده‌سازی', 'Preparing') : s.state(st.state),
          style:
              TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: t.orbColor(st.state, st.health))),
      const SizedBox(height: 4),
      Row(mainAxisSize: MainAxisSize.min, children: [
        if (st.isConnected && activeIso != null && activeIso != 'XX') ...[
          FlagIcon(activeIso, width: 26, radius: 4),
          const SizedBox(width: 8),
        ],
        Flexible(
            child: Text(headline,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: t.muted, fontSize: 13))),
      ]),
      if (!st.isActive && !state.busy && state.idleSealed)
        Padding(
            padding: const EdgeInsets.only(top: 6),
            child: _Pill(
                t: t,
                icon: Icons.verified_rounded,
                text: state.tr('پورت‌های محلی اتصال بسته‌اند', 'Local proxy ports are closed'))),
      if (st.isConnected)
        Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Wrap(alignment: WrapAlignment.center, spacing: 6, runSpacing: 6, children: [
              if (active != null) _Pill(t: t, icon: Icons.layers_rounded, text: active.name),
              if (st.exitIp.isNotEmpty) _Pill(t: t, icon: Icons.public_rounded, text: st.exitIp),
              if (st.path.isNotEmpty) _Pill(t: t, icon: Icons.cloud_done_rounded, text: st.path),
              if (st.warpExit) _Pill(t: t, icon: Icons.bolt_rounded, text: 'WARP'),
              if (st.switches > 0)
                _Pill(
                    t: t,
                    icon: Icons.auto_mode_rounded,
                    text: state.tr('${st.switches} تعویض مسیر', '${st.switches} path changes')),
              _Pill(t: t, icon: Icons.timer_outlined, text: s.n(formatDuration(st.uptimeSec))),
            ])),
    ]);

    final actions = Wrap(alignment: WrapAlignment.center, spacing: 8, runSpacing: 8, children: [
      FilterChip(
          selected: state.autoBest,
          onSelected: state.setAutoBest,
          avatar: const Icon(Icons.auto_awesome_rounded, size: 18),
          label: Text(state.tr('انتخاب آغازین', 'Smart start'))),
      ActionChip(
          avatar: const Icon(Icons.travel_explore_rounded, size: 18),
          label: Text(state.tr('ترفندهای عبور', 'Techniques')),
          onPressed: () =>
              Navigator.of(context).push(MaterialPageRoute(builder: (_) => TechniquesPage(state: state)))),
      ActionChip(
          avatar: const Icon(Icons.policy_outlined, size: 18),
          label: Text(state.tr('آزمون نشت', 'Leak test')),
          onPressed: () =>
              Navigator.of(context).push(MaterialPageRoute(builder: (_) => PrivacyPage(state: state)))),
      if (!st.isActive && !state.busy)
        ActionChip(
            avatar: state.discovering
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.radar_rounded, size: 18),
            label: Text(state.tr('کشف کشورها', 'Discover countries')),
            onPressed: state.discovering ? null : () => state.discoverSample()),
      if (state.selected != null && !st.isActive)
        ActionChip(
            avatar: const Icon(Icons.alt_route_rounded, size: 18),
            label: Text(state.tr('مسیر و حفاظت', 'Route & guards')),
            onPressed: () async {
              final p = state.selected!;
              final edited = await Navigator.of(context).push<Profile>(
                  MaterialPageRoute(builder: (_) => ProfileEditor(state: state, initial: p.copy())));
              if (edited != null) state.upsertProfile(edited);
            }),
    ]);

    // Measured better path: shown, never applied without the user's tap.
    final pathCard = state.hasPathSuggestion
        ? GlassCard(
            theme: t,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.bolt_rounded, color: t.accent),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(
                        st.suggestReason == 'dead'
                            ? state.tr('این کانفیگ جواب نمی‌دهد؛ مسیر سالمی پیدا شد',
                                'This config is not responding; a working path was found')
                            : state.tr('مسیر خیلی بهتری پیدا شد', 'A much better path was found'),
                        style: const TextStyle(fontWeight: FontWeight.w800))),
              ]),
              const SizedBox(height: 6),
              Text(
                  st.suggestReason == 'dead'
                      ? '${st.suggestName} · ${st.suggestDelayMs} ms'
                      : '${st.suggestName} · ${st.suggestDelayMs} ms ${state.tr('به‌جای', 'instead of')} ${st.suggestCurrentMs} ms',
                  style: TextStyle(color: t.muted, fontSize: 13)),
              const SizedBox(height: 4),
              Text(
                  state.tr('سرور عوض شود؟ ممکن است IP تغییر کند و اتصال‌های باز قطع شوند.',
                      'Change server? Your IP may change and open streams may close.'),
                  style: TextStyle(color: t.muted, fontSize: 11)),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                    child: FilledButton.icon(
                        onPressed: state.busy || state.routeUpdating ? null : state.acceptSuggestion,
                        icon: const Icon(Icons.swap_horiz_rounded),
                        label: Text(state.tr('تأیید و جابه‌جایی', 'Confirm & switch')))),
                const SizedBox(width: 8),
                TextButton(
                    onPressed: state.routeUpdating ? null : state.dismissSuggestion,
                    child: Text(state.tr('همین‌جا بمان', 'Stay here'))),
              ]),
            ]))
        : const SizedBox.shrink();

    final proxyOnly = st.isConnected &&
        (state.mode == 'proxy' || !state.bridge.supportsVpn) &&
        !(state.systemProxy && state.bridge.supportsSystemProxy);
    final proxyCard = proxyOnly && st.socksAddr.isNotEmpty
        ? GlassCard(
            theme: t,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.lan_rounded, color: t.primary),
                const SizedBox(width: 8),
                Expanded(
                    child: Text(state.tr('حالت فقط پروکسی', 'Proxy-only mode'),
                        style: const TextStyle(fontWeight: FontWeight.w800))),
              ]),
              const SizedBox(height: 4),
              Text(
                  state.tr('فقط برنامه‌هایی که این آدرس را بگیرند عبور می‌کنند؛ چیز دیگری تغییر نمی‌کند.',
                      'Only apps pointed at these addresses use the tunnel; nothing else changes.'),
                  style: TextStyle(color: t.muted, fontSize: 12)),
              const SizedBox(height: 6),
              _CopyRow(label: 'SOCKS5', value: st.socksAddr),
              if (st.httpAddr.isNotEmpty) _CopyRow(label: 'HTTP', value: st.httpAddr),
            ]))
        : const SizedBox.shrink();

    final suggestions = state.suggestions;
    final suggestionCard = suggestions.isEmpty
        ? const SizedBox.shrink()
        : GlassCard(
            theme: t,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.tips_and_updates_rounded, color: t.accent),
                const SizedBox(width: 8),
                Text(state.tr('پیشنهاد هوشمند', 'Smart suggestions'),
                    style: const TextStyle(fontWeight: FontWeight.w700)),
              ]),
              const SizedBox(height: 6),
              for (final sg in suggestions.take(3))
                ListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Text(s.isFa ? sg.titleFa : sg.titleEn,
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                    subtitle: Text(s.isFa ? sg.bodyFa : sg.bodyEn),
                    trailing: const Icon(Icons.arrow_forward_rounded),
                    onTap: state.busy ? null : () => sg.action()),
            ]));

    final atlas = state.rankedCountries;
    final countriesCard = GlassCard(
        theme: t,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.public_rounded, color: t.primary),
            const SizedBox(width: 8),
            Expanded(
                child: Text(state.tr('کشورها', 'Countries'),
                    style: const TextStyle(fontWeight: FontWeight.w700))),
            Text(
                state.tr('${state.healthyProfileCount} کانفیگ سالم',
                    '${state.healthyProfileCount} healthy configs'),
                style: TextStyle(color: t.muted, fontSize: 12)),
          ]),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
            ChoiceChip(
                selected: !state.fastestCountries,
                onSelected: (_) => state.orderCountries(false),
                label: Text(state.tr('بیشترین مسیر', 'Most routes')),
                visualDensity: VisualDensity.compact),
            ChoiceChip(
                selected: state.fastestCountries,
                onSelected: (_) => state.orderCountries(true),
                label: Text(state.tr('کمترین تأخیر', 'Lowest latency')),
                visualDensity: VisualDensity.compact),
            if (state.checkingCountries || state.atlasPaused)
              IconButton.filledTonal(
                  onPressed: state.toggleAtlas,
                  tooltip: state.atlasPaused ? state.tr('ادامه', 'Resume') : state.tr('مکث', 'Pause'),
                  icon: Icon(state.atlasPaused ? Icons.play_arrow_rounded : Icons.pause_rounded)),
          ]),
          if (state.checkingCountries || state.atlasPaused) ...[
            const SizedBox(height: 6),
            LinearProgressIndicator(
                value: state.atlasTotal == 0
                    ? null
                    : (state.atlasChecked / state.atlasTotal).clamp(0.0, 1.0).toDouble(),
                color: t.accent,
                backgroundColor: t.glassBorder,
                borderRadius: BorderRadius.circular(5)),
            const SizedBox(height: 6),
            Text(
                s.n(state.tr(
                    '${state.atlasChecked} از ${state.atlasTotal} بررسی شد · ${state.mappedCountries} کشور',
                    '${state.atlasChecked} of ${state.atlasTotal} checked · ${state.mappedCountries} countries')),
                style: TextStyle(color: t.muted, fontSize: 12)),
          ],
          const SizedBox(height: 8),
          if (atlas.isNotEmpty)
            SizedBox(
                height: 92,
                child: ListView.builder(
                    scrollDirection: Axis.horizontal,
                    itemCount: atlas.length,
                    itemBuilder: (context, i) {
                      final c = atlas[i];
                      return Padding(
                          padding: const EdgeInsetsDirectional.only(end: 8),
                          child: _CountryTile(
                              state: state, stat: c, onTap: () => showCountrySheet(context, state, c.iso)));
                    })),
          Wrap(spacing: 6, runSpacing: 4, children: [
            TextButton.icon(
                onPressed: state.scanning
                    ? state.stopProfileScan
                    : state.busy || state.checkingCountries || state.pinging.isNotEmpty
                        ? null
                        : state.pingAll,
                icon: Icon(state.scanning ? Icons.stop_circle_outlined : Icons.radar_rounded),
                label: Text(state.scanning
                    ? state.tr('توقف ${state.scanDone}/${state.scanSize}',
                        'Stop ${state.scanDone}/${state.scanSize}')
                    : state.tr('بررسی همه', 'Check all'))),
            if (!st.isActive && !state.busy && !state.scanning) ...[
              TextButton.icon(
                  onPressed: () => _pair(context, false),
                  icon: const Icon(Icons.bolt_rounded),
                  label: Text(state.tr('رقابت دو مسیر', 'Twin sprint'))),
              TextButton.icon(
                  onPressed: () => _pair(context, true),
                  icon: const Icon(Icons.hub_outlined),
                  label: Text(state.tr('مدار دوگانه', 'Double orbit'))),
            ],
          ]),
        ]));

    final stats2 = Wrap(spacing: 10, runSpacing: 10, alignment: WrapAlignment.center, children: [
      _Mini(t: t, icon: Icons.south_rounded, label: s.t('download'), value: s.n(formatRate(st.downRate))),
      _Mini(t: t, icon: Icons.north_rounded, label: s.t('upload'), value: s.n(formatRate(st.upRate))),
      _Mini(t: t, icon: Icons.favorite_rounded, label: s.t('health'), value: s.n('${st.health}%')),
      _Mini(
          t: t,
          icon: Icons.hub_rounded,
          label: state.tr('مسیرهای آماده', 'Paths ready'),
          value: s.n('${st.pool}')),
    ]);

    final traffic = GlassCard(
        theme: t,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.show_chart_rounded, color: t.accent),
            const SizedBox(width: 8),
            Text(s.t('traffic'), style: const TextStyle(fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 12),
          Wrap(spacing: 18, runSpacing: 5, children: [
            Text(s.n('↓ ${formatBytes(st.downBytes)}'),
                textDirection: TextDirection.ltr,
                style: TextStyle(color: t.accent, fontWeight: FontWeight.bold)),
            Text(s.n('↑ ${formatBytes(st.upBytes)}'),
                textDirection: TextDirection.ltr,
                style: TextStyle(color: t.primary, fontWeight: FontWeight.bold)),
            Text(state.tr('مجموع این اتصال', 'Session totals'),
                style: TextStyle(color: t.muted, fontSize: 12))
          ]),
          const SizedBox(height: 8),
          RepaintBoundary(child: TrafficSparkline(theme: t, down: state.downHistory, up: state.upHistory)),
        ]));

    final main = Column(children: [
      _Header(state: state),
      if (state.hasPathSuggestion) ...[const SizedBox(height: 12), pathCard],
      if (state.bridge.supportsVpn) ...[
        const SizedBox(height: 12),
        _ModePicker(state: state),
      ],
      const SizedBox(height: 6),
      GlassCard(
          theme: t,
          radius: 18,
          padding: EdgeInsets.zero,
          child: SwitchListTile.adaptive(
            contentPadding: const EdgeInsets.symmetric(horizontal: 14),
            title: Text(state.tr('تعویض خودکار سرور', 'Auto-switch server'),
                style: TextStyle(color: t.onSurface, fontWeight: FontWeight.w800, fontSize: 15)),
            subtitle: Text(
                state.autoSwitch
                    ? state.tr('فقط مسیر بررسی‌شده · امکان تغییر IP', 'Verified paths only · IP may change')
                    : state.tr('پیش از تغییر سرور از من بپرس', 'Ask before changing servers'),
                style: TextStyle(fontSize: 12, color: t.muted)),
            value: state.autoSwitch,
            onChanged: state.busy || state.routeUpdating ? null : state.setAutoSwitch,
          )),
      globe,
      if (t.isPars) ParsDial(ms: st.isConnected && st.health > 0 ? st.avgRttMs.round() : 0, fa: s.isFa),
      const SizedBox(height: 8),
      status,
      if (state.subscriptions.isNotEmpty) ...[
        const SizedBox(height: 12),
        _SourcePanel(state: state),
      ],
      if (st.isConnected && !state.checkingCountries && !state.atlasPaused && state.atlasChecked > 0)
        Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  Icon(state.checkingCountries ? Icons.radar_rounded : Icons.public_rounded,
                      size: 17, color: t.accent),
                  Text(
                      s.n(state.tr('${state.atlasChecked} مسیر بررسی شد · ${state.mappedCountries} کشور فعال',
                          '${state.atlasChecked} checked · ${state.mappedCountries} countries online')),
                      style: TextStyle(fontSize: 12, color: t.muted)),
                ])),
      if (proxyOnly && st.socksAddr.isNotEmpty) ...[const SizedBox(height: 12), proxyCard],
      const SizedBox(height: 12),
      actions,
    ]);

    if (wide) {
      return Padding(
          padding: const EdgeInsets.fromLTRB(12, 16, 20, 16),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Expanded(flex: 5, child: ListView(children: [main, const SizedBox(height: 18), stats2])),
            const SizedBox(width: 20),
            Expanded(
                flex: 4,
                child: ListView(children: [
                  countriesCard,
                  const SizedBox(height: 14),
                  suggestionCard,
                  const SizedBox(height: 14),
                  traffic
                ])),
          ]));
    }
    return ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 110), children: [
      main,
      const SizedBox(height: 16),
      stats2,
      const SizedBox(height: 14),
      suggestionCard,
      const SizedBox(height: 14),
      countriesCard,
      const SizedBox(height: 14),
      if (st.isConnected) traffic,
    ]);
  }
}

class _PowerButton extends StatelessWidget {
  const _PowerButton({required this.state, required this.onPressed});
  final AppState state;
  final VoidCallback onPressed;
  @override
  Widget build(BuildContext context) {
    final t = state.theme;
    final st = state.status;
    final color = t.orbColor(st.state, st.health);
    final working = state.busy || st.isBusy;
    return Semantics(
      button: true,
      label: state.s.t(st.isActive ? 'disconnect' : 'connect'),
      child: GestureDetector(
        onTap: onPressed,
        child: AnimatedContainer(
          duration: state.animate && !MediaQuery.disableAnimationsOf(context)
              ? const Duration(milliseconds: 320)
              : Duration.zero,
          width: 86,
          height: 86,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(center: const Alignment(-0.3, -0.45), radius: 1.05, colors: [
              Color.alphaBlend(color.withValues(alpha: 0.32), const Color(0xFF101932)),
              const Color(0xFF070E20)
            ]),
            border: Border.all(color: color, width: st.isConnected ? 3 : 2),
            boxShadow: [
              BoxShadow(
                  color: color.withValues(alpha: st.isConnected ? 0.55 : 0.25),
                  blurRadius: 28,
                  spreadRadius: 2)
            ],
          ),
          child: Stack(alignment: Alignment.center, children: [
            if (working) SizedBox.expand(child: CircularProgressIndicator(strokeWidth: 2.5, color: color)),
            Icon(st.isConnected ? Icons.shield_rounded : Icons.power_settings_new_rounded,
                size: 40, color: color),
          ]),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.state});
  final AppState state;
  @override
  Widget build(BuildContext context) {
    final t = state.theme;
    return Row(children: [
      if (t.isPars)
        Expanded(child: ParsMark(fa: state.s.isFa))
      else
        Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('SOHRABI',
              textDirection: TextDirection.ltr,
              style: TextStyle(color: t.primary, fontSize: 10, letterSpacing: 5)),
          Text(state.s.t('app'),
              style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: t.onSurface)),
        ])),
      if (state.refreshing.isNotEmpty)
        Tooltip(
            message: state.tr('به‌روزرسانی اشتراک‌ها', 'Refreshing subscriptions'),
            child: const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))),
      if (state.pinging.isNotEmpty)
        Padding(
            padding: const EdgeInsetsDirectional.only(start: 10),
            child: Tooltip(
                message: state.tr('در حال سنجش کانفیگ‌ها', 'Measuring configs'),
                child: Icon(Icons.radar_rounded, color: t.accent))),
    ]);
  }
}

class _CountryTile extends StatelessWidget {
  const _CountryTile({required this.state, required this.stat, required this.onTap});
  final AppState state;
  final CountryStat stat;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final t = state.theme;
    final c = countryOf(stat.iso);
    return GlassCard(
        theme: t,
        radius: 18,
        padding: const EdgeInsets.all(10),
        onTap: onTap,
        child: SizedBox(
            width: 86,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                if (c.iso == 'XX')
                  const Icon(Icons.travel_explore_rounded)
                else
                  FlagIcon(c.iso, width: 30, radius: 4),
                const Spacer(),
                if (stat.confidence > 0)
                  Text('${stat.confidence}',
                      style: TextStyle(color: t.accent, fontWeight: FontWeight.w800, fontSize: 12)),
              ]),
              const SizedBox(height: 4),
              Text(c.name(state.s.isFa),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12)),
              Text('${stat.alive} · ${stat.avgDelay}ms', style: TextStyle(color: t.muted, fontSize: 11)),
            ])));
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.t, required this.icon, required this.text});
  final dynamic t;
  final IconData icon;
  final String text;
  @override
  Widget build(BuildContext context) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          color: (t.primary as Color).withValues(alpha: 0.12),
          border: Border.all(color: t.glassBorder as Color)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 14, color: t.primary as Color),
        const SizedBox(width: 5),
        ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 160),
            child: Text(text,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
      ]));
}

class _Mini extends StatelessWidget {
  const _Mini({required this.t, required this.icon, required this.label, required this.value});
  final dynamic t;
  final IconData icon;
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) => GlassCard(
      theme: t,
      radius: 18,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: SizedBox(
          width: 120,
          child: Row(children: [
            Icon(icon, size: 18, color: t.accent as Color),
            const SizedBox(width: 8),
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: t.muted as Color, fontSize: 11)),
              FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(value,
                      textDirection: TextDirection.ltr,
                      maxLines: 1,
                      style: const TextStyle(fontWeight: FontWeight.w800))),
            ])),
          ])));
}

class _CopyRow extends StatelessWidget {
  const _CopyRow({required this.label, required this.value});
  final String label;
  final String value;
  @override
  Widget build(BuildContext context) => Row(children: [
        SizedBox(
            width: 64, child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12))),
        Expanded(
            child: SelectableText(value,
                textDirection: TextDirection.ltr,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13))),
        IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.copy_rounded, size: 18),
            onPressed: () => Clipboard.setData(ClipboardData(text: value))),
      ]);
}

class _SourcePanel extends StatelessWidget {
  const _SourcePanel({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final t = state.theme;
    final s = state.s;
    final loading = state.bootstrappingSubscriptions || state.loadingCatalog || state.refreshing.isNotEmpty;
    final errors = state.subscriptions.where((v) => v.lastError.isNotEmpty).length;
    final count = state.availableProfiles.length;
    final live = state.healthyProfileCount;
    final checked = state.bootstrapCompleted;
    final total = state.bootstrapTotal;
    final tint = errors > 0 && !loading ? const Color(0xFFE19B34) : t.accent;
    final label = count == 0
        ? loading
            ? state.tr('دریافت کانفیگ‌ها', 'Fetching profiles')
            : state.tr('کانفیگی پیدا نشد', 'No profiles found')
        : state.tr('$count کانفیگ در دسترس', '$count available profiles');
    final detail = state.bootstrappingSubscriptions
        ? state.tr('$checked از $total منبع بررسی شد', '$checked of $total sources checked')
        : loading
            ? state.tr('در حال به‌روزرسانی…', 'Updating profiles…')
            : errors > 0
                ? state.tr('خطا در دریافت از $errors منبع', '$errors sources failed to update')
                : live > 0
                    ? state.tr('$live مسیر با تست موفق', '$live paths passed a connection test')
                    : state.tr('${state.subscriptions.length} منبع اشتراک',
                        '${state.subscriptions.length} subscriptions');
    final animate = state.animate && !state.batterySaver && !MediaQuery.disableAnimationsOf(context);
    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 6, 12),
      decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: tint.withValues(alpha: 0.25)),
          gradient: LinearGradient(
              begin: AlignmentDirectional.centerStart,
              end: AlignmentDirectional.centerEnd,
              colors: [tint.withValues(alpha: 0.13), t.secondary.withValues(alpha: 0.045)])),
      child: Row(children: [
        DecoratedBox(
            decoration: BoxDecoration(shape: BoxShape.circle, color: tint.withValues(alpha: 0.13)),
            child: Padding(
                padding: const EdgeInsets.all(10),
                child: Icon(
                    loading
                        ? Icons.cloud_download_outlined
                        : errors > 0
                            ? Icons.cloud_off_outlined
                            : Icons.dns_outlined,
                    color: tint,
                    size: 21))),
        const SizedBox(width: 12),
        Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(s.n(label), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
          Text(s.n(detail), style: TextStyle(color: t.muted, fontSize: 12)),
          if (state.bootstrappingSubscriptions && total > 0) ...[
            const SizedBox(height: 8),
            TweenAnimationBuilder<double>(
                duration: animate ? const Duration(milliseconds: 280) : Duration.zero,
                tween: Tween<double>(begin: 0, end: checked / total),
                builder: (_, value, child) => ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: LinearProgressIndicator(
                        value: value,
                        color: tint,
                        backgroundColor: tint.withValues(alpha: 0.16),
                        minHeight: 5))),
          ],
        ])),
        IconButton(
            tooltip: state.tr('به‌روزرسانی همهٔ منابع', 'Refresh all sources'),
            onPressed: loading ? null : () => state.refreshDueSubscriptions(force: true),
            icon: const Icon(Icons.refresh_rounded)),
      ]),
    );
  }
}

class _ModePicker extends StatelessWidget {
  const _ModePicker({required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final t = state.theme;
    final st = state.status;
    final locked = state.busy || st.isActive;
    final split = state.mode == 'vpn' &&
        (st.isConnected ? (st.raw['splitMode'] ?? state.splitMode) != 'off' : !state.fullDevice);
    Widget choice(String value, IconData icon, String label) {
      final selected = state.mode == value && !split;
      return Expanded(
          child: Semantics(
              selected: selected,
              button: true,
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: locked ? null : () => state.chooseHomeMode(value),
                child: AnimatedContainer(
                  duration: state.animate && !MediaQuery.disableAnimationsOf(context)
                      ? const Duration(milliseconds: 200)
                      : Duration.zero,
                  padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
                  decoration: BoxDecoration(
                      gradient: selected
                          ? LinearGradient(
                              colors: [t.accent.withValues(alpha: 0.22), t.primary.withValues(alpha: 0.14)])
                          : null,
                      border:
                          Border.all(color: selected ? t.accent.withValues(alpha: 0.65) : Colors.transparent),
                      borderRadius: BorderRadius.circular(16)),
                  child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(icon, size: 18, color: selected ? t.accent : t.muted),
                    const SizedBox(width: 6),
                    Flexible(
                        child: Text(label,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 13,
                                color: selected ? t.onSurface : t.muted))),
                  ]),
                ),
              )));
    }

    final desktop = state.bridge.supportsSystemProxy;
    final hint = desktop
        ? state.mode == 'vpn'
            ? state.tunAttached && st.isConnected
                ? state.tr('تونل ویندوز برقرار است · SohrabiTun', 'Windows tunnel active · SohrabiTun')
                : state.tr('برای تونل کامل، سهرابی را با Run as administrator باز کنید.',
                    'Open Sohrabi with Run as administrator for full tunnel.')
            : state.systemProxy
                ? state.tr('پروکسی سیستم برای برنامه‌های سازگار', 'System proxy for compatible apps')
                : state.tr('پروکسی محلی SOCKS و HTTP · بدون تغییر ویندوز',
                    'Local SOCKS and HTTP · Windows settings unchanged')
        : state.mode == 'proxy'
            ? state.tr('فقط برنامه‌هایی که پروکسی را تنظیم کرده‌اند', 'Only apps configured to use the proxy')
            : split
                ? state.tr('تونل تفکیکی فعال است. برای همهٔ برنامه‌ها، تونل کامل را انتخاب کنید.',
                    'Split routing is selected. Choose full tunnel to clear the app filter.')
                : st.isConnected && state.tunAttached
                    ? state.tr(
                        'تونل اندروید برقرار است · DNS داخل تونل', 'Android VPN attached · Tunneled DNS')
                    : state.tr('همهٔ برنامه‌ها به‌جز خود سهرابی · بدون استثنای خروج مستقیم',
                        'All other apps · No direct route exceptions');
    return GlassCard(
        theme: t,
        radius: 22,
        padding: const EdgeInsets.all(6),
        child: Column(children: [
          Row(children: [
            choice('vpn', Icons.vpn_lock_rounded, state.tr('تونل کامل', 'Full tunnel')),
            const SizedBox(width: 4),
            choice(
                'proxy',
                Icons.lan_rounded,
                desktop && state.systemProxy && state.mode == 'proxy'
                    ? state.tr('پروکسی سیستم', 'System proxy')
                    : state.tr('فقط پروکسی', 'Proxy only')),
          ]),
          if (desktop && state.mode == 'proxy')
            SwitchListTile.adaptive(
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                title: Text(state.tr('تنظیم خودکار پروکسی ویندوز', 'Set Windows system proxy')),
                value: state.systemProxy,
                onChanged: locked ? null : state.setSystemProxy),
          Padding(
              padding: const EdgeInsets.fromLTRB(8, 7, 8, 4),
              child: Text(hint, textAlign: TextAlign.center, style: TextStyle(fontSize: 11, color: t.muted))),
        ]));
  }
}
