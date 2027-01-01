import '../lib/core/resolver_list.dart';

void main() {
  void check(String src, String expected) {
    if (resolverList(src).join(',') != expected)
      throw StateError('Invalid resolver import');
  }

  check(
    'nameserver 1.1.1.1 # 9.9.9.9\r\nudp://1.1.1.1:53,8.8.8.8:5353;[2001:db8::1]:54',
    '1.1.1.1,8.8.8.8:5353,[2001:db8::1]:54',
  );
  check(
    '{"servers":[{"ip":"8.8.8.8","port":53},"9.9.9.9"]}',
    '8.8.8.8,9.9.9.9',
  );
  check('127.0.0.1 1.2.3.4/24 https://8.8.8.8 8.8.8.8:65536', '');
  if (resolverList(iranResolvers).length != 8) throw StateError('Invalid list');
}
