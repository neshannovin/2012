import 'dart:async';

import '../lib/models/startup.dart';
import '../lib/models/source_merge.dart';
import '../lib/models/subscription.dart';
import '../lib/models/profile.dart';

void check(bool ok, String label) {
  if (!ok) throw StateError(label);
  print('PASS  $label');
}

Future<void> main() async {
  final slow = Completer<void>();
  final started = <int>[];
  final run = runPool([0, 1, 2, 3], 2, (int i) async {
    started.add(i);
    if (i == 0) await slow.future;
  });
  await Future<void>.delayed(Duration.zero);
  check(started.length == 4, 'free slots refill while one download stalls');
  slow.complete();
  await run;
  final lag = Completer<bool>();
  await waitForCandidates([
    lag.future,
    for (var i = 0; i < 3; i++) Future.value(true),
  ]).timeout(const Duration(milliseconds: 250));
  check(!lag.isCompleted, 'three successes release the connection immediately');
  await waitForCandidates(
    [lag.future],
    budget: const Duration(milliseconds: 15),
  ).timeout(const Duration(milliseconds: 250));
  check(!lag.isCompleted, 'slow probe cannot block forever');
  lag.complete(false);

  final source = Subscription(id: 'a', url: 'https://example.org', limit: 400);
  final profiles = <Profile>[];
  final owners = <String, String>{};
  final keys = <String>{};
  final keep = <String>{};
  final removed = <String>[];
  Profile make(int n) => Profile.blank()
    ..id = 'p$n'
    ..kind = 'vless'
    ..shareLink = 'vless://id@node$n.example.org:443#A';
  void merge(List<Profile> batch) => mergeSource(
    source,
    batch,
    profiles: profiles,
    profileSources: owners,
    dedupe: keys,
    keep: keep,
    available: (p) => p.kind == 'vless',
    onRemove: removed.add,
  );
  merge(List.generate(500, make));
  check(
    source.count == 400 && keys.length == 400,
    'source limit enforced without a second fetch',
  );
  final saved = profiles[10]..routing = 'custom';
  keep.add('p0');
  merge(List.generate(398, (i) => make(i + 2)));
  check(
    profiles.contains(saved) &&
        saved.routing == 'custom' &&
        removed.single == 'p1' &&
        profiles.contains(profiles.firstWhere((p) => p.id == 'p0')),
    'retains user policy and protected profiles, retires stale rows',
  );
  for (final batch in [
    <Profile>[],
    [make(4000)..kind = 'unknown'],
    [make(5000)],
  ]) {
    var rejected = false;
    try {
      merge(batch);
    } on FormatException {
      rejected = true;
    }
    check(
      rejected &&
          profiles.length == 399 &&
          owners.length == 399 &&
          keys.length == 399,
      'bad, unsupported or truncated response leaves state intact',
    );
  }
  final other = Subscription(id: 'b', url: 'https://example.net');
  mergeSource(
    other,
    [make(10), make(700)],
    profiles: profiles,
    profileSources: owners,
    dedupe: keys,
    keep: keep,
    available: (_) => true,
    onRemove: removed.add,
  );
  check(
    other.count == 1 && owners['p10'] == 'a' && owners['p700'] == 'b',
    'cross-source duplicates keep ownership',
  );
}
