import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sohrabi/app_state.dart';
import 'package:sohrabi/core/bridge.dart';
import 'package:sohrabi/models/subscription.dart';

class _Bridge implements CoreBridge {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Client extends SubscriptionClient {
  final result = Completer<SubscriptionDownload>();
  String? tag;

  @override
  Future<SubscriptionDownload> fetch(
    Subscription source, {
    String tunnelProxy = '',
    Duration maxDuration = const Duration(seconds: 50),
    Duration attemptTimeout = const Duration(seconds: 22),
  }) {
    tag = source.etag;
    return result.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppState state;
  late _Client client;
  late Subscription source;
  setUp(() {
    client = _Client();
    state = AppState(_Bridge(), client: client);
    source =
        Subscription(id: 'a', url: 'https://example.org', etag: 'obsolete');
    state.subscriptions.add(source);
  });
  tearDown(() => state.dispose());

  test('no conditional request without a local snapshot', () async {
    final refresh = state.refreshSubscription(source);
    client.result
        .complete(const SubscriptionDownload(null, 'tag', '', 'direct'));
    expect(await refresh, isFalse);
    expect(client.tag, isEmpty);
    expect(source.lastError, isNotEmpty);
    expect(state.refreshing, isEmpty);
  });

  test('removing a source invalidates its in-flight response', () async {
    final refresh = state.refreshSubscription(source);
    expect(await state.refreshSubscription(source), isFalse);
    state.removeSubscription(source.id);
    client.result
        .complete(const SubscriptionDownload('invalid', 'tag', '', 'direct'));
    expect(await refresh, isFalse);
    expect(source.refreshedAt, isNull);
    expect(state.profiles, isEmpty);
    expect(state.refreshing, isEmpty);
  });

  test('URLs with query parameters are never sent to mirrors', () {
    final url =
        Uri.parse('https://raw.githubusercontent.com/a/b/main/file?key=value');
    expect(SubscriptionClient.mirrorsOf(url), isEmpty);
  });
}
