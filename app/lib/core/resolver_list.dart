import 'dart:convert';
import 'dart:io';

// https://github.com/roozysoft/DNSs — Shecan, Begzar, Electro, Shelter
const iranResolvers = '''178.22.122.100
185.51.200.2
185.55.226.26
185.55.225.25
78.157.42.100
78.157.42.101
94.103.125.157
94.103.125.158''';

List<String> resolverList(String input) {
  if (input.length > 1048576) throw const FormatException();
  final result = <String>{};
  final seen = <String>{};
  final bracket = RegExp(r'^\[([^\]]+)\](?::([0-9]+))?$');
  void add(String text) {
    var host = text.replaceFirst(RegExp('^udp://', caseSensitive: false), '');
    if (host.contains('/') ||
        host.contains('%') ||
        host.isEmpty ||
        host.length > 80)
      return;
    int port = 53;
    final m = bracket.firstMatch(host);
    if (m != null) {
      host = m[1]!;
      port = int.tryParse(m[2] ?? '53') ?? 0;
    } else if (host.indexOf(':') >= 0 &&
        host.indexOf(':') == host.lastIndexOf(':')) {
      final parts = host.split(':');
      host = parts.first;
      port = int.tryParse(parts.last) ?? 0;
    }
    if (port < 1 || port > 65535) return;
    final addr = InternetAddress.tryParse(host);
    if (addr == null ||
        addr.isMulticast ||
        addr.isLoopback ||
        addr.isLinkLocal ||
        addr.address == '0.0.0.0' ||
        addr.address == '::' ||
        addr.address == '255.255.255.255')
      return;
    final ip = addr.address;
    if (!seen.add(ip)) return;
    result.add(
      port == 53
          ? ip
          : ip.contains(':')
          ? '[$ip]:$port'
          : '$ip:$port',
    );
    if (result.length > 256) throw const FormatException();
  }

  void walk(dynamic x, int depth) {
    if (depth > 10) throw const FormatException();
    if (x is List) {
      for (final e in x) {
        walk(e, depth + 1);
      }
    } else if (x is Map) {
      final ip = x['ip'] ?? x['address'] ?? x['host'];
      if (ip is String) {
        final port = x['port'];
        add(
          port == null
              ? ip
              : ip.contains(':')
              ? '[$ip]:$port'
              : '$ip:$port',
        );
      } else {
        for (final k in ['dns', 'servers', 'resolvers', 'nameservers']) {
          walk(x[k], depth + 1);
        }
      }
    } else if (x is String) {
      add(x.trim());
    }
  }

  final src = input.trim();
  if (src.startsWith('{') ||
      src.startsWith('["') ||
      src.startsWith('[{') ||
      RegExp(r'^\[\s+["{]').hasMatch(src)) {
    walk(jsonDecode(src), 0);
  } else {
    final split = RegExp(r'''[\s,;،"'|]+''');
    for (var line in const LineSplitter().convert(src)) {
      line = line.split('#').first.trim();
      if (line.startsWith('//') || line.startsWith(';')) continue;
      for (final item in line.split(split)) {
        if (item.startsWith('//')) break;
        add(item);
      }
    }
  }
  return result.toList();
}
