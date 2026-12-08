// The modules a module-compiler worker keeps, as a least-recently-used cache
// bounded by a memory budget (see `_ModuleState` in `module_compiler.dart`).
//
// The cache holds no front-end types, so a test can drive it alone: what it
// decides is which module goes when another comes, and what a module costs
// is the caller's estimate, in bytes.
import 'dart:collection';

/// One kept module: what the cache holds for an id, and what it costs.
typedef LruEntry<V> = ({V value, int bytes});

/// Modules by id, least recently used first, within [budgetBytes].
///
/// A module taken out with [take] is the one in use: it is not in the cache
/// while the request compiles, and [put] puts it back as the most recently
/// used. [put] drops the least recently used modules while the sum of what
/// they cost is over the budget, never the module it was given. With a
/// [budgetBytes] of 0 or less the cache keeps one module, as the worker did
/// before it had a budget.
class ModuleLru<V> {
  ModuleLru(this.budgetBytes);

  final int budgetBytes;
  final LinkedHashMap<String, LruEntry<V>> _entries = LinkedHashMap();
  int _total = 0;

  /// The ids kept, least recently used first.
  Iterable<String> get keys => _entries.keys;

  bool get isEmpty => _entries.isEmpty;

  int get length => _entries.length;

  /// What the kept modules cost, summed.
  int get totalBytes => _total;

  /// Whether the cache keeps the module [id].
  bool contains(String id) => _entries.containsKey(id);

  /// Removes and returns the module [id], if kept.
  LruEntry<V>? take(String id) {
    final LruEntry<V>? entry = _entries.remove(id);
    if (entry != null) _total -= entry.bytes;
    return entry;
  }

  /// Drops the module [id], if kept.
  void remove(String id) => take(id);

  /// Keeps [value] as the module [id], the most recently used, costing
  /// [bytes]. Returns the ids dropped to stay within the budget, least
  /// recently used first.
  List<String> put(String id, V value, int bytes) {
    take(id);
    _entries[id] = (value: value, bytes: bytes);
    _total += bytes;
    final dropped = <String>[];
    while (_entries.length > 1 && _over) {
      final String oldest = _entries.keys.first;
      take(oldest);
      dropped.add(oldest);
    }
    return dropped;
  }

  bool get _over => budgetBytes <= 0 || _total > budgetBytes;
}
