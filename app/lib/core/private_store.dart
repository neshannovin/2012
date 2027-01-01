import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PrivateStore {
  static const channel = MethodChannel('app.sohrabi/core');
  static const direct = 'ssh.private.v1';
  static Future<String> powershell(
    String command,
    String input, {
    int seconds = 15,
  }) async {
    if (!Platform.isWindows) throw UnsupportedError('Windows');
    final root = Platform.environment['SystemRoot']!;
    final p = await Process.start(
      '$root/System32/WindowsPowerShell/v1.0/powershell.exe',
      [
        '-NoProfile',
        '-NonInteractive',
        '-STA',
        '-Command',
        r"$ErrorActionPreference='Stop';" + command,
      ],
    );
    try {
      final output = p.stdout.transform(utf8.decoder).join();
      final errors = p.stderr.drain<void>();
      p.stdin.write(input);
      await p.stdin.close();
      final result = await output.timeout(Duration(seconds: seconds));
      await errors;
      if (await p.exitCode != 0) throw StateError('Windows operation failed');
      return result.trim();
    } finally {
      p.kill();
    }
  }

  static Future<String> transform(
    String purpose,
    String value,
    bool seal,
  ) async {
    if (Platform.isAndroid)
      return (await channel.invokeMethod<String>('vault', {
        'purpose': purpose,
        'value': value,
        'seal': seal,
      }))!;
    final output = await powershell(
      r'''
Add-Type -AssemblyName System.Security
$x=[Console]::In.ReadToEnd().Split(':')
$b=[Convert]::FromBase64String($x[1])
$e=[Convert]::FromBase64String($x[0])
$r=[Security.Cryptography.ProtectedData]::''' +
          (seal ? 'Protect' : 'Unprotect') +
          r'''($b,$e,[Security.Cryptography.DataProtectionScope]::CurrentUser)
[Console]::Write([Convert]::ToBase64String($r))
''',
      base64Encode(utf8.encode(purpose)) +
          ':' +
          (seal ? base64Encode(utf8.encode(value)) : value),
    );
    if (output.isEmpty) throw StateError('Vault unavailable');
    return seal ? output : utf8.decode(base64Decode(output));
  }

  static Future<bool> hasDirect() async =>
      (await SharedPreferences.getInstance()).containsKey(direct);

  static Future<String?> read() async {
    final blob = (await SharedPreferences.getInstance()).getString(direct);
    return blob == null ? null : transform(direct, blob, false);
  }

  static Future<void> write(String? pass) async {
    final prefs = await SharedPreferences.getInstance();
    if (!(pass == null
        ? await prefs.remove(direct)
        : await prefs.setString(direct, await transform(direct, pass, true))))
      throw StateError('Storage failed');
  }

  static Future<String?> file() async {
    List<int>? data;
    if (Platform.isAndroid) {
      data = await channel.invokeMethod<Uint8List>('pickDns');
    } else {
      final text = await powershell(
        r'''
Add-Type -AssemblyName System.Windows.Forms
$f=New-Object System.Windows.Forms.OpenFileDialog
$f.Filter='Resolvers|*.txt;*.csv;*.json;*.conf;*.list|All files|*.*'
if($f.ShowDialog() -eq 'OK'){
 if((Get-Item -LiteralPath $f.FileName).Length -gt 1048576){throw 'size'}
 [Console]::Write([Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FileName)))
}
''',
        '',
        seconds: 300,
      );
      if (text.isEmpty) return null;
      data = base64Decode(text);
    }
    if (data == null) return null;
    if (data.length > 1048576) throw const FormatException();
    if (data.length >= 2 && data[0] == 255 && data[1] == 254) {
      return String.fromCharCodes([
        for (int i = 2; i + 1 < data.length; i += 2)
          data[i] + 256 * data[i + 1],
      ]);
    }
    return utf8.decode(data);
  }
}
