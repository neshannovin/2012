import '../data/geo.dart';
import 'insight.dart';
import 'profile.dart';
import 'subscription.dart';

// Sample across labels before filling the remaining slots in publisher order.
// A label is a scheduling hint only. Live measurements take precedence.
Iterable<Profile> _spread(List<Profile> rows, int limit) sync* {
  if (rows.length <= limit) {
    yield* rows;
    return;
  }
  final countries = <String>{}, transports = <String>{};
  final different = <Profile>[], rest = <Profile>[];
  for (final row in rows) {
    final iso = countryFromName(row.name) ?? 'XX';
    final fresh = transports.add('$iso/${row.protocol}');
    if (countries.add(iso)) {
      yield row;
    } else if (fresh) {
      different.add(row);
    } else {
      rest.add(row);
    }
  }
  yield* different;
  yield* rest;
}

// Stage a complete replacement before mutating the live list. Keep the
// original objects (including policy and measurements) for matching links.
void mergeSource(
  Subscription source,
  List<Profile> imported, {
  required List<Profile> profiles,
  required Map<String, String> profileSources,
  required Set<String> dedupe,
  required Set<String?> keep,
  required bool Function(Profile) available,
  required void Function(String) onRemove,
}) {
  final insight = ProfileInsight.of;
  final mine = profiles.where((p) => profileSources[p.id] == source.id).toList();
  final current = {for (final p in mine) insight(p).dedupe: p};
  final ids = profiles.map((p) => p.id).toSet();
  final chosen = <String, Profile>{};
  final labels = <Profile, String>{};
  var supported = false;
  for (final p in _spread(imported, source.limit)) {
    if (!available(p)) continue;
    if (p.shareLink.isEmpty) continue;
    supported = true;
    if (ids.contains(p.id)) p.id = Profile.newId();
    final key = insight(p).dedupe;
    ProfileInsight.forget(p.id);
    if (dedupe.contains(key) && !current.containsKey(key)) continue;
    final old = current[key];
    if (old != null && !keep.contains(old.id) && p.name.trim().isNotEmpty && !chosen.containsKey(key)) {
      labels[old] = p.name;
    }
    chosen.putIfAbsent(key, () => current[key] ?? p);
    ids.add(p.id);
    if (chosen.length >= source.limit) break;
  }
  if (!supported) throw const FormatException('No supported profiles');
  if (chosen.isEmpty) {
    if (mine.isNotEmpty) throw const FormatException('Only duplicates in other sources');
    source.count = 0;
    return;
  }

  // Retain the previous snapshot on a suspiciously short partial response.
  if (mine.length >= 20 && chosen.length * 5 < mine.length) {
    throw const FormatException(
      'Incomplete subscription; previous profiles retained',
    );
  }
  final stale = mine
      .where(
        (p) => !keep.contains(p.id) && !chosen.containsKey(insight(p).dedupe),
      )
      .toSet();
  final additions = chosen.entries.where((e) => !current.containsKey(e.key)).toList();
  final room = 6000 - profiles.length + stale.length;
  if (additions.length > room) throw const FormatException('Profile limit reached');
  for (final e in labels.entries) {
    if (e.key.name == e.value) continue;
    e.key.name = e.value;
    ProfileInsight.forget(e.key.id);
  }
  profiles.removeWhere(stale.contains);
  for (final p in stale) {
    dedupe.remove(insight(p).dedupe);
    ProfileInsight.forget(p.id);
    profileSources.remove(p.id);
    onRemove(p.id);
  }
  for (final e in additions) {
    profiles.add(e.value);
    profileSources[e.value.id] = source.id;
    dedupe.add(e.key);
  }
  source.count = profileSources.values.where((id) => id == source.id).length;
}
