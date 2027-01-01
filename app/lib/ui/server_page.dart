import '../core/private_store.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../data/flags.dart';
import '../data/geo.dart';
import '../models/radar.dart';
import '../server_controller.dart';
import '../widgets/ambient.dart';
import '../widgets/globe.dart';
import 'qr_import_page.dart';

class ServerPage extends StatefulWidget {
  const ServerPage({super.key, required this.controller, required this.onHome});
  final ServerController controller;
  final VoidCallback onHome;
  @override
  State<ServerPage> createState() => _ServerPageState();
}

class _ServerPageState extends State<ServerPage> {
  ServerController get c => widget.controller;
  String tr(String fa, String en) => c.tr(fa, en);
  String name(String iso) => iso != 'XX' && !countries.containsKey(iso)
      ? iso
      : countryOf(iso).name(c.app.s.isFa);
  final code = TextEditingController();
  final scroll = ScrollController();
  late final Timer timer;
  bool map = false;
  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (c.visible && c.paired && c.canRead && radarNow >= c.nextRead)
        unawaited(c.refresh());
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && c.paired) unawaited(c.refresh());
    });
  }

  @override
  void dispose() {
    timer.cancel();
    code.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> pair(String value) async {
    code.clear();
    await c.refresh(value);
  }

  Future<void> scan() async {
    final text = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) =>
            QrImportPage(title: tr('اسکن کد سرور', 'Scan server QR')),
      ),
    );
    if (mounted && text != null) await pair(text);
  }

  Future<void> connect(RadarRow r) async {
    final current = c.app.status;
    final epoch = c.app.connectionEpoch;
    if (current.isActive) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr('سرور تغییر کند؟', 'Change server?')),
          content: Text(
            tr(
              'پس از موفقیت آزمون، اتصال فعلی قطع می‌شود. ممکن است IP و کشور خروجی تغییر کنند.',
              'After a successful probe, the current connection closes. Exit IP and country may change.',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('انصراف', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('تأیید', 'Confirm')),
            ),
          ],
        ),
      );
      if (!mounted ||
          ok != true ||
          epoch != c.app.connectionEpoch ||
          current.profileId != c.app.status.profileId)
        return;
    }
    await c.run([r], connect: true, onHome: widget.onHome);
  }

  Future<void> changeHost() async {
    String draft = c.endpoint;
    final form = GlobalKey<FormState>();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('نشانی عمومی رادار', 'Public radar address')),
        content: Form(
          key: form,
          child: TextFormField(
            initialValue: draft,
            autocorrect: false,
            enableSuggestions: false,
            textDirection: TextDirection.ltr,
            keyboardType: TextInputType.url,
            onChanged: (s) => draft = s.trim(),
            validator: (v) => RadarClient.normalize(v ?? '').isEmpty
                ? tr(
                    'فقط دامنه یا نشانی HTTPS وارد کنید.',
                    'Enter an HTTPS host.',
                  )
                : null,
            decoration: InputDecoration(
              helperText: tr(
                'فقط از نشانی مورد اعتماد استفاده کنید. کلید خصوصی را اینجا وارد نکنید.',
                'Use a trusted host only. Never enter your private pass.',
              ),
              helperMaxLines: 3,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('لغو', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, ''),
            child: Text(tr('پیش‌فرض', 'Default')),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) Navigator.pop(ctx, draft);
            },
            child: Text(tr('بررسی و ذخیره', 'Test & save')),
          ),
        ],
      ),
    );
    if (mounted && result != null) await c.refresh(result);
  }

  Future<void> privateExit() async {
    if (c.app.status.isActive) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            tr(
              'ابتدا اتصال فعلی را قطع کنید.',
              'Disconnect the current route first.',
            ),
          ),
        ),
      );
      return;
    }
    bool saved = false;
    bool unreadable = false;
    try {
      saved = await PrivateStore.hasDirect();
    } catch (_) {
      unreadable = true;
    }
    if (!mounted) return;
    bool remember = true;
    String pass = '';
    bool compat = c.webCompat;
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('خروج با IP سرور', 'Private server exit')),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              tr(
                'فقط برای دستگاه مجاز • SSH و TCP. مجوز اختصاصی را وارد کنید.',
                'Authorized devices only • SSH / TCP. Enter a private pass.',
              ),
            ),
            StatefulBuilder(
              builder: (ctx, refresh) => Column(
                children: [
                  if (saved || unreadable)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.lock_outline),
                      title: Text(
                        unreadable
                            ? tr('کلید قابل خواندن نیست', 'Cannot unlock key')
                            : tr(
                                'برای استفاده از کلید قبلی کادر را خالی بگذارید.',
                                'Leave blank to use your saved key.',
                              ),
                      ),
                      trailing: IconButton(
                        tooltip: tr('حذف کلید', 'Forget key'),
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () async {
                          try {
                            await PrivateStore.write(null);
                            if (ctx.mounted)
                              refresh(() {
                                saved = false;
                                unreadable = false;
                              });
                          } catch (_) {
                            if (ctx.mounted)
                              ScaffoldMessenger.of(ctx).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    tr('حذف انجام نشد', 'Delete failed'),
                                  ),
                                ),
                              );
                          }
                        },
                      ),
                    ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      tr(
                        'ذخیرهٔ کلید پس از تأیید',
                        'Remember after verification',
                      ),
                    ),
                    subtitle: Text(
                      tr(
                        'خاموش برای اتصال یک‌باره و حفظ کلید قبلی',
                        'Turn off to use once and keep the previous key.',
                      ),
                    ),
                    value: remember,
                    onChanged: (v) => refresh(() => remember = v),
                  ),
                ],
              ),
            ),
            if (Platform.isWindows)
              StatefulBuilder(
                builder: (ctx, update) => SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    tr('سازگاری وب در ویندوز', 'Windows web compatibility'),
                  ),
                  subtitle: Text(
                    tr(
                      'برای گوگل و یوتیوب • خاموش برای روش قبلی',
                      'For Google and YouTube • turn off for original mode',
                    ),
                  ),
                  value: compat,
                  onChanged: (v) => update(() => compat = v),
                ),
              ),
            TextField(
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              textDirection: TextDirection.ltr,
              onChanged: (v) => pass = v,
              decoration: const InputDecoration(hintText: 'sohrabissh://…'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('لغو', 'Cancel')),
          ),
          if (Platform.isAndroid)
            TextButton(
              onPressed: () async {
                final s = await Navigator.push<String>(
                  ctx,
                  MaterialPageRoute(
                    builder: (_) =>
                        QrImportPage(title: tr('مجوز خصوصی', 'Private pass')),
                  ),
                );
                if (ctx.mounted && s != null) Navigator.pop(ctx, s);
              },
              child: const Icon(Icons.qr_code_scanner),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, pass.trim()),
            child: Text(tr('بررسی و اتصال', 'Test & connect')),
          ),
        ],
      ),
    );
    if (mounted && result != null) {
      var link = result;
      if (link.isEmpty && saved) {
        try {
          link = await PrivateStore.read() ?? '';
        } catch (_) {
          if (mounted)
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  tr(
                    'کلید ذخیره‌شده خوانده نشد. لینک قبلی را وارد کنید.',
                    'Cannot unlock the saved pass. Paste the original link.',
                  ),
                ),
              ),
            );
          return;
        }
      }
      if (!mounted) return;
      c.webCompat = compat;
      await c.direct(
        link,
        widget.onHome,
        remember: remember && result.isNotEmpty,
      );
    }
  }

  Widget setup() {
    final t = c.app.theme;
    return GlassCard(
      theme: t,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 10),
          Icon(Icons.enhanced_encryption_outlined, color: t.primary, size: 46),
          const SizedBox(height: 12),
          Text(
            tr('جفت‌سازی با رادار', 'Pair with Radar'),
            textAlign: TextAlign.center,
            style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 20),
          ),
          const SizedBox(height: 8),
          Text(
            tr(
              'کد خصوصی را از ترمینال سرورت بگیر. کد فقط تا بستن کامل برنامه در حافظه می‌ماند.',
              'Get the private code from your server terminal. Pairing lasts until the app closes.',
            ),
            style: TextStyle(color: t.onSurface),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: code,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            textDirection: TextDirection.ltr,
            onSubmitted: c.blocked ? null : pair,
            decoration: InputDecoration(
              prefixIcon: const Icon(Icons.key),
              hintText: 'SR2|…',
              labelText: tr('کد خصوصی', 'Private code'),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: c.blocked ? null : () => pair(code.text),
            icon: const Icon(Icons.link_rounded),
            label: Text(tr('اتصال به سرور', 'Pair server')),
          ),
          if (Platform.isAndroid)
            OutlinedButton.icon(
              onPressed: c.blocked ? null : scan,
              icon: const Icon(Icons.qr_code_scanner),
              label: Text(tr('اسکن با دوربین', 'Scan code')),
            ),
          const SizedBox(height: 8),
          Text(
            tr(
              'پینگ محلی فقط با انتخاب تو انجام می‌شود. انتخاب یک مسیر، قبل از اتصال آن را دوباره آزمایش می‌کند.',
              'Device probes run on request. Each selected route is rechecked before connecting.',
            ),
            style: TextStyle(fontSize: 12, color: t.muted),
          ),
        ],
      ),
    );
  }

  Widget summary(
    RadarSnapshot d,
    Map<String, int> counts,
    Map<String, int> protocols,
  ) {
    final t = c.app.theme;
    final rows = counts.values.fold<int>(0, (a, b) => a + b);
    final ordered = counts.keys.toList()
      ..sort((a, b) => counts[b]!.compareTo(counts[a]!));
    final maxCount = ordered.isEmpty ? 1 : counts[ordered.first]!;
    Widget stat(String label, String val) => Column(
      children: [
        FittedBox(
          child: Text(
            c.app.s.n(val),
            textDirection: TextDirection.ltr,
            style: TextStyle(
              color: t.accent,
              fontWeight: FontWeight.w900,
              fontSize: 21,
            ),
          ),
        ),
        Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(color: t.onSurface, fontSize: 12),
        ),
      ],
    );
    return GlassCard(
      theme: t,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                d.stale ? Icons.history : Icons.sensors,
                color: d.stale ? t.secondary : t.accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  d.stale
                      ? tr('اطلاعات قدیمی است', 'Stale snapshot')
                      : c.app.s.n(
                          tr(
                            'به‌روزرسانی • ${radarNow - d.timestamp} ثانیه پیش',
                            'Updated ${radarNow - d.timestamp}s ago',
                          ),
                        ),
                  style: TextStyle(color: t.onSurface, fontSize: 12),
                ),
              ),
              IconButton(
                tooltip: tr('نمایش کرهٔ زمین', 'Toggle globe'),
                onPressed: () => setState(() => map = !map),
                icon: Icon(
                  map ? Icons.bar_chart : Icons.public,
                  color: t.primary,
                ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(child: stat(tr('مسیر سالم', 'Verified'), '$rows')),
              Expanded(
                child: stat(
                  tr('کشور', 'Countries'),
                  '${counts.keys.where((v) => v != "XX").length}',
                ),
              ),
              Expanded(
                child: stat(
                  tr('ساب تازه', 'Fresh feeds'),
                  '${d.freshFeeds} / ${d.feeds}',
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            c.app.s.n(
              tr(
                'کل ${d.total}  •  در صف ${d.pending}  •  ناموفق ${d.failed}',
                'Total ${d.total}  •  Queued ${d.pending}  •  Failed ${d.failed}',
              ),
            ),
            style: TextStyle(color: t.onSurface, fontSize: 12),
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(
              minHeight: 6,
              color: t.accent,
              value: d.total == 0
                  ? 0
                  : ((d.total - d.pending) / d.total)
                        .clamp(0.0, 1.0)
                        .toDouble(),
            ),
          ),
          if (d.rejected > 0)
            Text(
              tr(
                '${d.rejected} مورد تکراری یا نامعتبر کنار گذاشته شد.',
                '${d.rejected} invalid or duplicate records skipped.',
              ),
            ),
          if (d.sources.isNotEmpty)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(Icons.rss_feed, color: t.accent),
              title: Text(tr('وضعیت ساب‌ها', 'Feed status')),
              trailing: const Icon(Icons.expand_more),
              onTap: () => showModalBottomSheet<void>(
                context: context,
                builder: (ctx) => SafeArea(
                  child: ListView.builder(
                    itemCount: d.sources.length,
                    itemBuilder: (_, index) {
                      final s = d.sources[index];
                      final ok = s['OK'] as int;
                      final failed = (s['Fails'] as int) > 0;
                      final status = failed
                          ? tr('خطا', 'Failed')
                          : ok == 0
                          ? tr('در صف', 'Pending')
                          : d.timestamp - ok >= 86400
                          ? tr('قدیمی', 'Expired')
                          : tr('تازه', 'Fresh');
                      return ListTile(
                        leading: CircleAvatar(child: Text('${index + 1}')),
                        title: Text(
                          '${s['Host']}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          c.app.s.n(
                            '$status • ${s['Count']} ${tr("کانفیگ", "configs")}',
                          ),
                        ),
                        trailing: Text(
                          ok == 0
                              ? '—'
                              : c.app.s.n('${(radarNow - ok) ~/ 60} min'),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          if (map)
            LayoutBuilder(
              builder: (ctx, b) => Center(
                child: EarthGlobe(
                  size: b.maxWidth.clamp(180.0, 325.0).toDouble(),
                  markers: [
                    for (final iso in ordered)
                      if (countries.containsKey(iso) && iso != 'XX')
                        GlobeMarker(
                          iso: iso,
                          count: counts[iso]!,
                          confidence: 100,
                          alive: counts[iso]!,
                          active: c.country == iso,
                        ),
                  ],
                  animate:
                      c.visible &&
                      c.app.animate &&
                      !c.app.batterySaver &&
                      !MediaQuery.disableAnimationsOf(context),
                  primary: t.secondary,
                  accent: t.accent,
                  warm: t.primary,
                  frameMs: 66,
                  focusIso: c.country,
                  onCountryTap: (iso) {
                    if (counts.containsKey(iso))
                      setState(() => c.country = c.country == iso ? null : iso);
                  },
                ),
              ),
            )
          else if (ordered.isNotEmpty)
            SizedBox(
              height: 90,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: ordered.length,
                separatorBuilder: (_, i) => const SizedBox(width: 8),
                itemBuilder: (ctx, i) {
                  final iso = ordered[i];
                  final col = iso == c.country ? t.primary : t.accent;
                  return InkWell(
                    onTap: () => setState(
                      () => c.country = c.country == iso ? null : iso,
                    ),
                    child: SizedBox(
                      width: 74,
                      child: Column(
                        children: [
                          if (iso == 'XX')
                            const Icon(Icons.help_outline, size: 18)
                          else
                            FlagIcon(iso, width: 26),
                          Text(
                            name(iso),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11),
                          ),
                          Text(
                            c.app.s.n('${counts[iso]}'),
                            style: TextStyle(
                              fontSize: 12,
                              color: col,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          LinearProgressIndicator(
                            value: counts[iso]! / maxCount,
                            color: col,
                            minHeight: 3,
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          const SizedBox(height: 8),
          Text(
            c.app.s.n(
              tr(
                '${protocols.length} پروتکل  ·  ${counts["XX"] ?? 0} مسیر با کشور نامشخص',
                '${protocols.length} protocols  ·  ${counts["XX"] ?? 0} unknown locations',
              ),
            ),
            style: TextStyle(color: t.muted, fontSize: 12),
          ),
          if (d.failures + d.overflow > 0)
            Text(
              c.app.s.n(
                tr(
                  '${d.failures} منبع ناموفق · ${d.overflow} خارج از ظرفیت',
                  '${d.failures} feeds failing · ${d.overflow} overflow',
                ),
              ),
              style: TextStyle(color: t.secondary, fontSize: 12),
            ),
        ],
      ),
    );
  }

  Widget tile(RadarRow row, int position) {
    final t = c.app.theme;
    final check = c.check(row);
    final current =
        c.app.status.isActive && c.app.status.profileId == 'radar-${row.id}';
    final differs =
        check != null && check.iso != 'XX' && check.iso != row.country;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: GlassCard(
        theme: t,
        radius: 17,
        padding: const EdgeInsets.all(12),
        glow: current ? t.accent : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (row.country == 'XX')
                  const Icon(Icons.public)
                else
                  FlagIcon(row.country, width: 31),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${name(row.country)}  ·  ${row.protocol.toUpperCase()}',
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      Text(
                        '#${row.id.substring(0, 6)}   ·   ${row.reliability}%   ·   ±${row.jitter} ms',
                        textDirection: TextDirection.ltr,
                        style: TextStyle(color: t.muted, fontSize: 11),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                if (current)
                  Icon(Icons.check_circle, color: t.accent)
                else
                  IconButton.filledTonal(
                    tooltip: tr('آزمون و اتصال', 'Check and connect'),
                    onPressed: c.blocked || !c.fresh
                        ? null
                        : () => connect(row),
                    icon: const Icon(Icons.power_settings_new),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 16,
              runSpacing: 3,
              children: [
                Text(
                  tr('سرور  ${row.delay} ms', 'Server  ${row.delay} ms'),
                  style: TextStyle(color: t.primary, fontSize: 12),
                ),
                Text(
                  check == null
                      ? tr('دستگاه  —', 'Device  —')
                      : check.ms == null
                      ? tr('دستگاه  ناموفق', 'Device failed')
                      : tr('دستگاه  ${check.ms} ms', 'Device  ${check.ms} ms'),
                  style: TextStyle(
                    fontSize: 12,
                    color: check == null
                        ? t.muted
                        : check.ms == null
                        ? t.secondary
                        : t.accent,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                if (differs)
                  Text(
                    tr(
                      'خروجی محلی  ${name(check.iso)}',
                      'Local exit  ${name(check.iso)}',
                    ),
                    style: TextStyle(color: t.secondary, fontSize: 12),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: c,
    builder: (ctx, _) {
      final t = c.app.theme, d = c.data;
      final counts = <String, int>{}, protocols = <String, int>{};
      if (d != null)
        for (final r in d.rows) {
          if (!r.fresh) continue;
          counts.update(r.country, (n) => n + 1, ifAbsent: () => 1);
          protocols.update(r.protocol, (n) => n + 1, ifAbsent: () => 1);
        }
      final rows = c.filtered(name);
      final picks = shortlist(rows);
      final top = rows.isNotEmpty && c.check(rows.first)?.ms != null
          ? rows.first
          : null;
      final measured = top == null ? null : c.check(top);
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 850),
          child: RefreshIndicator(
            onRefresh: () => c.refresh(),
            child: ListView.builder(
              controller: scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 120),
              itemCount: rows.length + 1,
              itemBuilder: (ctx, i) {
                if (i > 0) return tile(rows[i - 1], i);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.dns_rounded, size: 29, color: t.primary),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            tr('سرور', 'Server'),
                            style: const TextStyle(
                              fontSize: 25,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                        if (c.paired) ...[
                          IconButton(
                            tooltip: tr('تازه‌سازی', 'Refresh'),
                            onPressed: !c.canRead ? null : () => c.refresh(),
                            icon: const Icon(Icons.refresh),
                          ),
                          if (!c.public)
                            IconButton(
                              tooltip: tr('فراموش کردن سرور', 'Forget server'),
                              onPressed: c.blocked ? null : c.forget,
                              icon: const Icon(Icons.link_off),
                            ),
                        ],
                      ],
                    ),
                    ListTile(
                      leading: Icon(Icons.vpn_key_outlined, color: t.primary),
                      title: Text(tr('خروج با IP سرور', 'Private server exit')),
                      subtitle: Text(
                        tr(
                          'اختیاری • دستگاه‌های مجاز',
                          'Optional • authorized devices',
                        ),
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap:
                          c.testing ||
                              c.app.busy ||
                              c.app.scanning ||
                              c.app.status.isBusy
                          ? null
                          : privateExit,
                    ),
                    if (Platform.isWindows &&
                        c.app.status.isConnected &&
                        c.app.status.profileId.startsWith('radar-private')) ...[
                      OutlinedButton.icon(
                        onPressed: c.checkingWeb ? null : c.checkWeb,
                        icon: const Icon(Icons.travel_explore),
                        label: Text(
                          c.checkingWeb
                              ? tr('در حال بررسی…', 'Checking…')
                              : tr(
                                  'آزمون HTTPS گوگل و یوتیوب',
                                  'Check Google and YouTube HTTPS',
                                ),
                        ),
                      ),
                      if (c.webResult != null)
                        SelectableText(
                          c.webResult!,
                          textDirection: TextDirection.ltr,
                        ),
                    ],
                    if (c.public)
                      Row(
                        children: [
                          Icon(
                            Icons.sensors,
                            color: d == null || d.stale
                                ? t.secondary
                                : t.accent,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              c.endpoint,
                              textDirection: TextDirection.ltr,
                              style: TextStyle(
                                fontSize: 12,
                                color: t.onSurface,
                              ),
                            ),
                          ),
                          IconButton(
                            onPressed: c.canRead ? changeHost : null,
                            icon: const Icon(Icons.edit_outlined, size: 19),
                            tooltip: tr('نشانی رادار', 'Radar address'),
                          ),
                        ],
                      ),
                    if (c.loading) const LinearProgressIndicator(),
                    if (c.message != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Text(
                          c.message!,
                          style: TextStyle(color: t.primary),
                        ),
                      ),
                    if (d == null && c.public)
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: Center(
                          child: Text(
                            c.loading
                                ? tr(
                                    'در حال دریافت نتایج سرور…',
                                    'Loading public results…',
                                  )
                                : tr(
                                    'در انتظار گزارش رادار • برای تلاش دوباره، تازه‌سازی را بزنید.',
                                    'Waiting for the radar report. Tap refresh to retry.',
                                  ),
                          ),
                        ),
                      )
                    else if (d == null)
                      setup()
                    else ...[
                      summary(d, counts, protocols),
                      const SizedBox(height: 12),
                      TextFormField(
                        key: ValueKey(c.endpoint),
                        initialValue: c.query,
                        onChanged: (q) => setState(() => c.query = q),
                        decoration: InputDecoration(
                          prefixIcon: const Icon(Icons.search),
                          hintText: tr(
                            'کشور، پروتکل یا شناسه',
                            'Country, protocol or ID',
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          if (c.country != null)
                            InputChip(
                              label: Text(name(c.country!)),
                              onDeleted: () => setState(() => c.country = null),
                            ),
                          for (final proto in protocols.keys)
                            ChoiceChip(
                              label: Text(
                                '${proto.toUpperCase()} · ${protocols[proto]}',
                                textDirection: TextDirection.ltr,
                                style: const TextStyle(fontSize: 11),
                              ),
                              selected: proto == c.protocol,
                              visualDensity: VisualDensity.compact,
                              onSelected: (on) => setState(
                                () => c.protocol = on ? proto : null,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (top != null && measured != null && !c.testing) ...[
                        GlassCard(
                          theme: t,
                          radius: 18,
                          padding: const EdgeInsets.all(12),
                          glow: t.accent,
                          child: Row(
                            children: [
                              Icon(
                                Icons.workspace_premium_rounded,
                                color: t.primary,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      tr(
                                        'برترین مسیر این دستگاه',
                                        'Best on this device',
                                      ),
                                      style: TextStyle(
                                        color: t.accent,
                                        fontSize: 12,
                                      ),
                                    ),
                                    Text(
                                      '${name(measured.iso == 'XX' ? top.country : measured.iso)} · ${top.protocol.toUpperCase()} · ${measured.ms} ms',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.w800,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              TextButton(
                                onPressed:
                                    c.blocked ||
                                        !c.fresh ||
                                        c.app.status.profileId ==
                                                'radar-${top.id}' &&
                                            c.app.status.isActive
                                    ? null
                                    : () => connect(top),
                                child: Text(tr('اتصال', 'Connect')),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                      ],
                      if (c.testing) ...[
                        LinearProgressIndicator(
                          value: c.target == 0 ? null : c.tried / c.target,
                        ),
                        TextButton.icon(
                          onPressed: c.stopping ? null : c.stop,
                          icon: const Icon(Icons.stop_circle_outlined),
                          label: Text(
                            tr(
                              'توقف آزمون  ${c.tried} / ${c.target}',
                              'Stop  ${c.tried} / ${c.target}',
                            ),
                          ),
                        ),
                      ] else
                        FilledButton.icon(
                          onPressed: c.blocked || !c.fresh || picks.isEmpty
                              ? null
                              : () => c.run(
                                  picks,
                                  connect: false,
                                  onHome: widget.onHome,
                                ),
                          icon: const Icon(Icons.speed_rounded),
                          label: Text(
                            tr(
                              'پینگ ${picks.length} مسیر برتر با اینترنت من',
                              'Test top ${picks.length} on my network',
                            ),
                          ),
                        ),
                      const SizedBox(height: 8),
                      Text(
                        rows.isEmpty
                            ? tr(
                                d.rows.isEmpty
                                    ? 'سرور هنوز مسیر موفقی منتشر نکرده است.'
                                    : 'مسیر تازه‌ای با این مشخصات پیدا نشد.',
                                'No recent paths match.',
                              )
                            : tr(
                                '${rows.length} مسیر • کشور بر اساس خروجی سرور است. دکمهٔ روشن هر مسیر آن را بررسی و وصل می‌کند.',
                                '${rows.length} paths • Countries reflect server exits. Power checks and connects a route.',
                              ),
                        style: TextStyle(fontSize: 12, color: t.muted),
                      ),
                      const SizedBox(height: 12),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      );
    },
  );
}
