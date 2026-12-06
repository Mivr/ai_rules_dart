# closed_outlines

A three-module chain, `//app` over `//mid` over `//base`, built with
`--@rules_dart//dart:closed_outlines` (see `.bazelrc`). `//app`'s module action
declares `//mid`'s outline only. `//mid` names `Base` in its outline (a super
class and a const constructor), so its outline carries `//base`'s, and `//app`
compiles against both.

`e2e.yaml` holds the cases that must keep working: a body edit, an edit to a
constant that crosses the chain, an edit nothing uses, and the deletion of a
symbol `//app` uses through `//mid`.

`//facade` is a package of three libraries: `facade.dart` re-exports `impl.dart`
and `result.dart`, and `result.dart` is imported only by `impl.dart`. `//app`
names `Result` in a signature. The outline must keep those libraries loadable
for a dependant (a facade that re-exports a class of its own package is the
shape of `material_color_utilities`' `QuantizerResult`).

`//loose` imports `//base` without depending on it, with the layering check off
(`-dart_layering_check`). Its module does not see `//base`, so the module
leaves the import to the program's own compile and the program still runs. With
the check on, the module action refuses the import and names the dependency to
add.
