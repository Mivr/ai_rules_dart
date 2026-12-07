# Changelog

## 0.0.0-dev

- Add `Runfiles.tryCreate` and `Runfiles.tryRlocation`: the same lookups, returning null where `create` and
  `rlocation` throw a `StateError`, for callers that test the condition instead of catching an `Error`.
- Fix: `rlocation` finds a runfile whose path has a space, a newline or a backslash when
  only a manifest exists (Windows, or `--noenable_runfiles`): the manifest's escaped
  lines (a leading space, `\s`, `\n`, `\b`) were skipped.
- Add bzlmod `_repo_mapping` support: `rlocation` translates apparent
  repo names to canonical names using the `_repo_mapping` file Bazel
  stages at the runfiles root. New `Runfiles.create({String
sourceRepository})` parameter and `Runfiles.forRepo(String)` view let
  non-main-module callers spell their own canonical repo. Default
  behavior (main-module callers) is unchanged. Adds
  `Runfiles.parseRepoMapping(String)` and `Runfiles.fromState(...)` as
  low-level helpers for tests and embedders.
- Initial release.
