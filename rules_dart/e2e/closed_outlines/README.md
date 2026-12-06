# closed_outlines

A three-module chain, `//app` over `//mid` over `//base`, built with
`--@rules_dart//dart:closed_outlines` (see `.bazelrc`). `//app`'s module action
declares `//mid`'s outline only. `//mid` names `Base` in its outline (a super
class and a const constructor), so its outline carries `//base`'s, and `//app`
compiles against both.

`e2e.yaml` holds the cases that must keep working: a body edit, an edit to a
constant that crosses the chain, an edit nothing uses, and the deletion of a
symbol `//app` uses through `//mid`.

`ext/` is a second Bazel module (`@closed_outlines_ext`, a `local_path_override`), so its repository is external. Its
`facade` library re-exports `impl.dart` and `result.dart`, and `result.dart` is imported only by `impl.dart`. A library
of an external repository compiles with `--static-outline`: no outline carries it and every dependent declares it in
full (`DartKernelInfo.static_outlines`). `//uses_facade` names `Result` in a signature, and `//app` reaches it only
through `//uses_facade`, so `//app:app_lib` declares the module because `//uses_facade` forwards it. `e2e.yaml` checks the
program prints the same with the flag off, that the external module compiles with `--static-outline`, and (an aquery)
that `//app:app_lib` declares the external outline: it fails if the forwarding of `static_outlines` is dropped.

`wsfacade/` is the same facade shape inside the workspace (the `QuantizerResult` crash behind #128): `//app` names its
`WsResult` in a signature, and the outline of `//wsfacade` must keep its exports and its import of `ws_result.dart`
loadable. The program prints `closed base 42 7 9`.

`//loose` imports `//base` without depending on it, with the layering check off
(`-dart_layering_check`). Its module does not see `//base`, so the module
leaves the import to the program's own compile and the program still runs. With
the check on, the module action refuses the import and names the dependency to
add.
