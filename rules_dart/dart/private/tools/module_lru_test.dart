// The cache of kept modules: which module goes when another comes, what the
// budget bounds, and that a module never answers for another.

import 'package:test/test.dart';

import 'module_lru.dart';

void main() {
  const int mb = 1 << 20;

  test('keeps modules while their cost fits the budget', () {
    final lru = ModuleLru<String>(300 * mb);
    expect(lru.put('a', 'A', 100 * mb), isEmpty);
    expect(lru.put('b', 'B', 100 * mb), isEmpty);
    expect(lru.put('c', 'C', 100 * mb), isEmpty);
    expect(lru.keys, ['a', 'b', 'c']);
    expect(lru.totalBytes, 300 * mb);
  });

  test('drops the least recently used first, and only as many as needed', () {
    final lru = ModuleLru<String>(300 * mb);
    for (final id in ['a', 'b', 'c']) {
      lru.put(id, id.toUpperCase(), 100 * mb);
    }
    expect(lru.put('d', 'D', 100 * mb), ['a']);
    expect(lru.keys, ['b', 'c', 'd']);
    // A big module costs two small ones.
    expect(lru.put('e', 'E', 200 * mb), ['b', 'c']);
    expect(lru.keys, ['d', 'e']);
    expect(lru.totalBytes, 300 * mb);
  });

  test('taking a module and putting it back makes it the most recent', () {
    final lru = ModuleLru<String>(300 * mb);
    for (final id in ['a', 'b', 'c']) {
      lru.put(id, id.toUpperCase(), 100 * mb);
    }
    expect(lru.take('a')?.value, 'A');
    expect(lru.totalBytes, 200 * mb);
    expect(lru.put('a', 'A2', 100 * mb), isEmpty);
    expect(lru.keys, ['b', 'c', 'a']);
    expect(lru.put('d', 'D', 100 * mb), ['b']);
  });

  test('never drops the module it was given, however big', () {
    final lru = ModuleLru<String>(100 * mb);
    lru.put('a', 'A', 50 * mb);
    expect(lru.put('big', 'BIG', 900 * mb), ['a']);
    expect(lru.keys, ['big']);
    expect(lru.put('next', 'N', 10 * mb), ['big']);
    expect(lru.keys, ['next']);
  });

  test('a module answers for its own id only', () {
    final lru = ModuleLru<String>(1000 * mb);
    lru.put('a', 'A', mb);
    lru.put('b', 'B', mb);
    expect(lru.take('b')?.value, 'B');
    expect(lru.take('b'), isNull);
    expect(lru.take('c'), isNull);
    expect(lru.take('a')?.value, 'A');
    expect(lru.isEmpty, isTrue);
  });

  test('a budget of 0 keeps one module', () {
    final lru = ModuleLru<String>(0);
    expect(lru.put('a', 'A', mb), isEmpty);
    expect(lru.put('b', 'B', mb), ['a']);
    expect(lru.keys, ['b']);
  });

  test('replacing a module does not count it twice', () {
    final lru = ModuleLru<String>(250 * mb);
    lru.put('a', 'A', 100 * mb);
    lru.put('b', 'B', 100 * mb);
    expect(lru.put('a', 'A2', 120 * mb), isEmpty);
    expect(lru.totalBytes, 220 * mb);
    lru.remove('a');
    expect(lru.totalBytes, 100 * mb);
    expect(lru.length, 1);
  });
}
