/// The libraries the tests of `analyzer_summary`'s fine-grained dependencies
/// edit at random.
library;

/// Libraries that depend on each other in every way a manifest records,
/// each with the texts an edit may give it.
const Map<String, List<String>> apiEditVariants = {
  'base.dart': [
    'class Base {\n  int m() => 1;\n  num get g => 1;\n}\n',
    'class Base {\n  int m() => 1;\n  num get g => 1;\n  int extra() => 1;\n}\n',
    'class Base {\n  num m() => 1;\n  num get g => 1;\n}\n',
    'class Base {\n  int m() => 1;\n}\n',
    'class Base {\n  int m() => 1;\n  num get g => 1;\n  int _p() => 1;\n}\n',
    'class Base {\n  Base();\n  Base.named(int x);\n  int m() => 1;\n  num g = 1;\n}\n',
    'abstract class Base {\n  int m() => 1;\n  num get g => 1;\n}\n',
    'class Top {}\nclass Base extends Top {\n  int m() => 1;\n  num get g => 1;\n}\n',
  ],
  'iface.dart': [
    'abstract class Iface {\n  num m();\n  Object get g;\n}\n',
    'abstract class Iface {\n  int m();\n  Object get g;\n}\n',
    'abstract class Iface {\n  num m();\n  num get g;\n  void z() {}\n}\n',
  ],
  'mid.dart': [
    "import 'base.dart';\nclass Mid extends Base {}\n",
    "import 'base.dart';\nclass Mid extends Base {\n  int own() => 1;\n}\n",
    "import 'base.dart';\nclass Mid extends Base {\n  int m() => 2;\n}\n",
    "import 'base.dart';\nclass Mid implements Base {\n  noSuchMethod(i) => null;\n}\n",
  ],
  'leaf.dart': [
    "import 'iface.dart';\nimport 'mid.dart';\nclass Leaf extends Mid implements Iface {}\nabstract class Both implements Mid, Iface {}\n",
    "import 'iface.dart';\nimport 'mid.dart';\nclass Leaf extends Mid implements Iface {\n  void l() {}\n}\nabstract class Both implements Iface, Mid {}\n",
  ],
  'mix.dart': [
    "import 'base.dart';\nmixin Mx on Base {\n  int x() => 1;\n}\nclass App = Base with Mx;\n",
    "import 'base.dart';\nmixin Mx on Base {\n  String x() => '';\n}\nclass App = Base with Mx;\n",
  ],
  'consts.dart': [
    'const a = 1;\nclass K {\n  static const k = 1;\n  const K([int v = 0]);\n}\n',
    'const a = 2;\nclass K {\n  static const k = 1;\n  const K([int v = 0]);\n}\n',
    "const a = 1;\nclass K {\n  static const k = 'k';\n  const K([int v = 0]);\n}\n",
    'const a = 1;\nint more() => 1;\nclass K {\n  static const k = 1;\n  const K([int v = 1]);\n}\n',
  ],
  'uses.dart': [
    "import 'consts.dart';\nconst b = a;\nvoid f([Object x = K.k]) {}\n@K(a)\nclass Noted {}\n",
    "import 'consts.dart';\nconst b = a;\nconst c = b;\nvoid f([Object x = K.k]) {}\n@K()\nclass Noted {}\n",
  ],
  'deep.dart': [
    "import 'uses.dart';\nconst d = b;\nconst e = d;\n",
    "import 'uses.dart';\nconst e = b;\nconst d = e;\n",
  ],
  'barrel.dart': [
    "export 'base.dart';\nexport 'consts.dart';\nexport 'ext.dart';\n",
    "export 'base.dart';\nexport 'consts.dart' hide K;\nexport 'ext.dart';\n",
    "@Deprecated('')\nexport 'base.dart';\nexport 'consts.dart';\n",
  ],
  'barrel2.dart': [
    "export 'barrel.dart';\n",
    "export 'barrel.dart';\nint own() => 1;\n",
  ],
  'ext.dart': [
    "import 'base.dart';\nextension E on Base {\n  int get e => 1;\n}\n",
    "import 'base.dart';\nextension E on Base {\n  num get e => 1;\n}\n",
    "import 'mid.dart';\nextension E on Mid {\n  int get e => 1;\n}\n",
  ],
  'etype.dart': [
    "import 'mid.dart';\nextension type Et(Mid it) implements Mid {}\n",
    "import 'mid.dart';\nextension type Et(Mid it) implements Mid {\n  int n() => 1;\n}\n",
  ],
  'sealed.dart': [
    "import 'iface.dart';\nsealed class S {}\nfinal class S1 extends S {}\nfinal class S2 extends S implements Iface {\n  noSuchMethod(i) => null;\n}\n",
    'sealed class S {}\nfinal class S1 extends S {}\n',
  ],
  'alias.dart': [
    "import 'leaf.dart';\ntypedef Fn = Leaf Function(Leaf);\nFn? fn;\n",
    "import 'leaf.dart';\ntypedef Fn = Leaf? Function(Leaf);\nFn? fn;\n",
  ],
  'clash.dart': [
    "import 'base.dart';\nclass Clash extends Base {}\n",
    "import 'base.dart';\nclass Clash extends Base {}\nint Clash() => 1;\n",
  ],
  'clashed.dart': [
    "import 'clash.dart';\nclass Clashed extends Clash {}\n",
    "import 'clash.dart';\nclass Clashed extends Clash {\n  int c = 0;\n}\n",
  ],
};

/// Libraries that use those of [apiEditVariants], as package `dep`'s, and
/// each other in ways whose findings an edit of either may change, each with
/// the texts an edit may give it.
const Map<String, List<String>> userEditVariants = {
  's_sub.dart': [
    "import 'package:dep/leaf.dart';\nclass Sub extends Leaf {}\n",
    "import 'package:dep/leaf.dart';\nclass Sub extends Leaf {\n  int own() => 1;\n}\n",
    "import 'package:dep/leaf.dart';\nclass Sub extends Leaf {\n  int m() => 3;\n}\n",
    "import 'package:dep/mid.dart';\nclass Sub extends Mid {}\n",
  ],
  's_calls.dart': [
    "import 's_sub.dart';\nint calls(Sub s) => s.m();\n",
    "import 's_sub.dart';\nnum calls(Sub s) => s.g;\n",
    "import 's_sub.dart';\nint calls(Sub s) => s.own() + s.extra();\n",
  ],
  's_infer.dart': [
    "import 's_calls.dart';\nfinal inferred = calls;\nvar listed = [calls];\n",
    "import 's_calls.dart';\nfinal inferred = [calls].first;\n",
  ],
  's_infer_use.dart': [
    "import 's_infer.dart';\nimport 's_sub.dart';\nint inferUse() => inferred(Sub());\n",
    "import 's_infer.dart';\nimport 's_sub.dart';\nnum inferUse() => inferred(Sub());\n",
  ],
  's_const.dart': [
    "import 'package:dep/deep.dart';\nconst sd = d;\nconst int se = e;\n",
    "import 'package:dep/uses.dart';\nconst sd = b;\nconst se = 2;\n",
  ],
  's_const_use.dart': [
    "import 's_const.dart';\nint constUse(int v) => switch (v) { sd => 1, se => 2, _ => 3 };\n",
    "import 's_const.dart';\nconst int two = sd + se;\n",
  ],
  's_switch.dart': [
    "import 'package:dep/sealed.dart';\nint sw(S s) => switch (s) { S1() => 1 };\n",
    "import 'package:dep/sealed.dart';\nint sw(S s) => switch (s) { S1() => 1, S2() => 2 };\n",
  ],
  's_barrel.dart': [
    "export 'package:dep/barrel2.dart';\nexport 's_sub.dart';\n",
    "export 'package:dep/barrel2.dart' show Base, E;\n",
    "export 's_sub.dart';\nint a() => 1;\n",
  ],
  's_barrel_use.dart': [
    "import 's_barrel.dart';\nint barrelUse(Base x) => x.e + a;\n",
    "import 's_barrel.dart';\nimport 's_own.dart';\nint barrelUse() => own() + a;\n",
  ],
  's_own.dart': ['int own() => 1;\n', 'int own() => 1;\nint a = 2;\n'],
  's_lib.dart': [
    "import 'package:dep/leaf.dart';\npart 's_part.dart';\nint _hidden() => 1;\nint lib(Leaf l) => l.m();\n",
    "import 'package:dep/mid.dart';\npart 's_part.dart';\nint _hidden() => 1;\n",
    "import 'package:dep/leaf.dart';\nint _hidden() => 1;\n",
  ],
  's_part.dart': [
    "part of 's_lib.dart';\nint part(Leaf l) => l.m() + _hidden();\n",
    "part of 's_lib.dart';\nint part() => 1;\n",
    'int part() => 1;\n',
    "part of 's_own.dart';\nint part() => 1;\n",
  ],
  's_part_user.dart': [
    "import 's_part.dart';\nint partUser() => part();\n",
    "import 's_lib.dart';\nint partUser() => part();\n",
    "import 's_part.dart';\nint partUser() => 1;\n",
  ],
  's_ring1.dart': [
    "import 's_ring2.dart';\nclass R1 {\n  R2? r;\n}\n",
    "import 'package:dep/base.dart';\nclass R1 extends Base {}\n",
  ],
  's_ring2.dart': [
    "import 's_ring1.dart';\nclass R2 extends R1 {\n  int x() => 1;\n}\n",
    "import 's_ring1.dart';\nimport 'package:dep/iface.dart';\nabstract class R2 extends R1 implements Iface {}\n",
    'class R2 {}\n',
  ],
  's_ring_use.dart': [
    "import 's_ring1.dart';\nimport 's_ring2.dart';\nint ringUse(R2 r) => r.m();\nR1 up(R2 r) => r;\n",
    "import 's_ring2.dart';\nint ringUse(R2 r) => r.x();\n",
  ],
  's_clash.dart': [
    "import 'package:dep/clashed.dart';\nclass C2 extends Clashed {}\nint clash(C2 c) => c.m();\n",
    "import 'package:dep/clash.dart';\nint clash(Clash c) => c.m();\n",
  ],
  's_mixed.dart': [
    "import 'package:dep/mix.dart';\nint mixed(App v) => v.x();\n",
    "import 'package:dep/mix.dart';\nclass Ap2 extends App {\n  int x() => 2;\n}\n",
  ],
};
