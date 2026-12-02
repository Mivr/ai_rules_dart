"""The project index, for a rule set that keeps its own (rules_flutter's `flutter` extension).

Public facade of `//dart/pub/private:project.bzl`, which says what a project's
entry of the index holds; rules_dart's own index is `@dart_projects`, declared by
the `pub` extension. The macro side is `//dart:project.bzl`.
"""

load(
    "//dart/pub/private:project.bzl",
    _SCAN_BUILD = "SCAN_BUILD",
    _SCAN_FILE = "SCAN_FILE",
    _index_bzl = "index_bzl",
    _project_dirs = "project_dirs",
    _project_index = "project_index",
    _project_struct = "project_struct",
    _projects_facts = "projects_facts",
    _pubspec_language_version = "pubspec_language_version",
    _yaml_to_json_batches = "yaml_to_json_batches",
)

visibility("public")

# The packages `@dart_projects` indexes, as a JSON list: what an extension
# reads to tell whether rules_dart's macros know a project.
DART_PROJECTS_JSON = Label("@dart_projects//:projects.json")

SCAN_BUILD = _SCAN_BUILD
SCAN_FILE = _SCAN_FILE
index_bzl = _index_bzl
project_dirs = _project_dirs
project_index = _project_index
project_struct = _project_struct
projects_facts = _projects_facts
pubspec_language_version = _pubspec_language_version
yaml_to_json_batches = _yaml_to_json_batches
