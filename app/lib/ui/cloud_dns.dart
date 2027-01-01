import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/private_store.dart';
import '../core/resolver_list.dart';
import '../models/profile.dart';

class ResolverTools extends StatelessWidget {
  const ResolverTools(this.controller, this.app, {super.key});
  final TextEditingController controller;
  final AppState app;
  @override
  Widget build(BuildContext context) {
    final tr = app.tr;
    Future<void> load(bool file) async {
      try {
        final text = file ? await PrivateStore.file() : iranResolvers;
        if (text == null || !context.mounted) return;
        final entries = resolverList(text);
        if (entries.isEmpty) throw const FormatException();
        final merge = controller.text.trim().isEmpty
            ? false
            : await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text(
                    tr(
                      '${entries.length} ریزالور معتبر',
                      '${entries.length} valid resolvers',
                    ),
                  ),
                  content: Text(
                    entries.take(6).join('\n'),
                    textDirection: TextDirection.ltr,
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(tr('لغو', 'Cancel')),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(tr('جایگزینی', 'Replace')),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(tr('ادغام', 'Merge')),
                    ),
                  ],
                ),
              );
        if (merge == null || !context.mounted) return;
        controller.text =
            (merge
                    ? resolverList([controller.text, ...entries].join('\n'))
                    : entries)
                .join('\n');
      } catch (_) {
        if (context.mounted)
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              content: Text(
                tr(
                  'فایل را بررسی کنید. حداکثر ۱ مگابایت و ۲۵۶ آدرس UDP معتبر.',
                  'Check file. Limit 1 MiB and 256 valid UDP addresses.',
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('OK'),
                ),
              ],
            ),
          );
      }
    }

    return Wrap(
      spacing: 6,
      children: [
        TextButton.icon(
          onPressed: () => load(false),
          icon: const Icon(Icons.public),
          label: Text(tr('فهرست ایران', 'Iran list')),
        ),
        TextButton.icon(
          onPressed: () => load(true),
          icon: const Icon(Icons.file_open_outlined),
          label: Text(tr('ورود فایل', 'Import file')),
        ),
      ],
    );
  }
}

class CloudDns extends StatefulWidget {
  const CloudDns(this.app, {super.key});
  final AppState app;
  @override
  State<CloudDns> createState() => _CloudDnsState();
}

class _CloudDnsState extends State<CloudDns> {
  final token = TextEditingController();
  final dns = TextEditingController(text: iranResolvers);
  bool busy = false;
  String? error;
  @override
  void dispose() {
    token.dispose();
    dns.dispose();
    super.dispose();
  }

  Future<void> go() async {
    final app = widget.app;
    final tr = app.tr;
    if (busy) return;
    setState(() {
      error = null;
      busy = true;
    });
    try {
      final list = resolverList(dns.text);
      if (list.isEmpty) throw const FormatException();
      if (token.text.trim().isEmpty) throw StateError('CF_TOKEN');
      final body = {'token': token.text.trim()};
      token.clear();
      final data = await app.bridge.cloudSetup(body);
      if (!mounted) return;
      final domain = data['domain'] as String;
      final id = data['id'] as String;
      final old = app.profiles.where((e) => e.id == id).firstOrNull;
      final p =
          old?.copy() ??
          Profile(id: id, name: 'DNS · $domain', domains: [domain], key: '');
      p
        ..key = data['key'] as String
        ..domains = [domain]
        ..encryption = 5
        ..resolvers = list.join('\n');
      await app.protectDns(p);
      if (!mounted) return;
      app.upsertProfile(p);
      Navigator.pop(context);
      if (app.busy || app.status.isActive) return;
      if (Platform.isWindows && app.fullDevice) app.setMode('proxy');
      app.select(p.id);
      await app.connect(only: p);
    } catch (e) {
      if (!mounted) return;
      final messages = {
        'CF_SCOPE': tr(
          'توکن را به یک دامنهٔ فعال Full محدود کنید.',
          'Scope token to one active full zone.',
        ),
        'CF_TOKEN': tr(
          'API Token معتبر وارد کنید.',
          'Enter a valid API Token.',
        ),
        'CF_BOOT': tr(
          'رکورد sdns آماده نیست. نصب‌کنندهٔ اوبونتو را اجرا کنید.',
          'Missing sdns record. Run Ubuntu setup.',
        ),
        'CF_ACCESS': tr(
          'مجوز Zone Read و DNS Edit و اعتبار توکن را بررسی کنید.',
          'Check token, Zone Read and DNS Edit.',
        ),
        'CF_CONFLICT': tr(
          'رکورد v با سرور سازگار نیست. تنظیمات قبلی حفظ شد.',
          'Conflicting delegation. Existing records preserved.',
        ),
        'CF_KEY': tr(
          'همان توکن نصب سرور را وارد کنید یا نصب‌کننده را با توکن جدید اجرا کنید.',
          'Use the same token as setup or rerun setup.',
        ),
        'CF_LIMIT': tr(
          'محدودیت درخواست. کمی بعد دوباره تلاش کنید.',
          'Rate limited. Retry later.',
        ),
        'CF_NETWORK': tr(
          'دسترسی به API کلودفلر برقرار نشد.',
          'Cloudflare API unreachable.',
        ),
      };
      setState(() {
        busy = false;
        error = e is FormatException
            ? tr(
                '۱ تا ۲۵۶ ریزالور UDP معتبر وارد کنید.',
                'Enter 1–256 UDP resolvers.',
              )
            : messages.entries
                      .where((x) => e.toString().contains(x.key))
                      .firstOrNull
                      ?.value ??
                  tr(
                    'راه‌اندازی انجام نشد. شبکه و ذخیره‌سازی امن را بررسی کنید.',
                    'Setup failed. Check network and device vault.',
                  );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = widget.app;
    final tr = app.tr;
    return PopScope(
      canPop: !busy,
      child: AlertDialog(
        scrollable: true,
        title: const Text('Cloudflare  ·  DNS'),
        content: SizedBox(
          width: 420,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                tr(
                  'پس از نصب یک‌باره روی سرور، توکن همان دامنه را وارد کنید. رکورد NS در صورت نبودن ساخته می‌شود. توکن ذخیره نمی‌شود.',
                  'Run Ubuntu setup once. Use the same scoped token. A missing NS record will be created. Token is not saved.',
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: token,
                enabled: !busy,
                obscureText: true,
                enableSuggestions: false,
                autocorrect: false,
                enableIMEPersonalizedLearning: false,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(
                  labelText: 'Cloudflare API Token',
                  prefixIcon: Icon(Icons.key),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                tr(
                  'ریزالورهای پیشنهادی ایران • عملکرد به شبکه بستگی دارد',
                  'Iran candidates • availability varies',
                ),
              ),
              IgnorePointer(ignoring: busy, child: ResolverTools(dns, app)),
              TextField(
                controller: dns,
                minLines: 3,
                maxLines: 6,
                enabled: !busy,
                textDirection: TextDirection.ltr,
                decoration: const InputDecoration(
                  labelText: 'UDP · IP / IP:port',
                  helperText: 'TXT · CSV · JSON · resolv.conf',
                ),
              ),
              if (Platform.isWindows && app.fullDevice)
                Text(
                  tr(
                    'اتصال DNS ویندوز حالت برنامه را به پروکسی تغییر می‌دهد.',
                    'DNS will switch Windows to proxy mode.',
                  ),
                ),
              if (error != null)
                Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (busy) const LinearProgressIndicator(),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: Text(tr('لغو', 'Cancel')),
          ),
          FilledButton.icon(
            onPressed: busy ? null : go,
            icon: const Icon(Icons.bolt),
            label: Text(tr('تنظیم و اتصال', 'Set up & connect')),
          ),
        ],
      ),
    );
  }
}
