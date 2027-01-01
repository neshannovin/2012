import 'dart:async';

/// Fill each free slot immediately, without waiting for the slowest peer.
Future<void> runPool<T>(
  List<T> items,
  int width,
  Future<void> Function(T) work,
) async {
  if (width < 1) throw ArgumentError.value(width, 'width');
  var cursor = 0;
  Future<void> worker() async {
    while (cursor < items.length) {
      await work(items[cursor++]);
    }
  }

  await Future.wait([
    for (var i = 0; i < width && i < items.length; i++) worker(),
  ]);
}

/// A few responsive candidates suffice. Slow sockets finish under their
/// original deadline and remain available for later connections.
Future<void> waitForCandidates(
  Iterable<Future<bool>> checks, {
  int needed = 3,
  Duration budget = const Duration(milliseconds: 650),
}) async {
  final tasks = checks.toList();
  if (tasks.isEmpty) return;
  final ready = Completer<void>();
  var pending = tasks.length;
  var live = 0;
  for (final check in tasks) {
    check
        .then((ok) {
          if (ok) live++;
        }, onError: (Object _) {})
        .whenComplete(() {
          pending--;
          if (!ready.isCompleted && (live >= needed || pending == 0))
            ready.complete();
        });
  }
  await ready.future.timeout(budget, onTimeout: () {});
}
