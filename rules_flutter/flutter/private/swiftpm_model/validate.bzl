"""Reads `swiftpm_model.json`: the schema, and what a model must hold to be read by a build.

Pure Starlark, no repository rule. Every function returns the problems it found as a list of
messages, so that a test can look at them; `check_model` fails with all of them at once. A message
names the model file, the key that is wrong and the fix.

The model is checked in one pass over its packages and targets, with the index of what exists built
once, so the cost is linear in the size of the model.
"""

visibility(["//flutter/...", "//tests/swiftpm_model/..."])

SCHEMA = 1

# The kinds of a target, as `swift package describe` calls the module types.
TARGET_KINDS = ["clang", "swift", "binary"]

_TOOLS = ["c", "cxx", "swift", "linker"]
_SETTING_KINDS = {
    # kind: the key that holds its value (`define` may also have a `value`; `unsafe_flags` is a list)
    "define": "name",
    "header_search_path": "path",
    "unsafe_flags": "flags",
    "linked_framework": "name",
    "linked_library": "name",
    "enable_upcoming_feature": "name",
    "swift_language_mode": "name",
}
_RESOURCE_RULES = ["process", "copy", "embed_in_code"]
_PIN_FIX = "Pin again: `bazel run //:swiftpm_pin`."

def _problem(file, key, message):
    return "%s: %s: %s %s" % (file, key, message, _PIN_FIX)

def _need(problems, file, owner, obj, key, want):
    """Returns `obj[key]` when it is there and of type `want`; else records a problem and returns None."""
    path = "%s.%s" % (owner, key) if owner else key
    if key not in obj:
        problems.append(_problem(file, path, "missing field (a %s)." % want))
        return None
    value = obj[key]
    if type(value) != want:
        problems.append(_problem(file, path, "must be a %s, it is a %s." % (want, type(value))))
        return None
    return value

def _check_condition(problems, file, path, obj):
    when = obj.get("when")
    if when == None:
        return
    if type(when) != "dict":
        problems.append(_problem(file, path + ".when", "must be a dict with `platforms` and/or `traits`."))
        return
    for key, value in when.items():
        if key not in ("platforms", "traits") or type(value) != "list" or not value or [v for v in value if type(v) != "string"]:
            problems.append(_problem(file, "%s.when.%s" % (path, key), "a condition is `platforms` and/or `traits`, each a non-empty list of strings."))

def _check_setting(problems, file, path, setting):
    if type(setting) != "dict":
        problems.append(_problem(file, path, "must be a dict."))
        return
    tool = setting.get("tool")
    if tool not in _TOOLS:
        problems.append(_problem(file, path + ".tool", "unknown tool %r (one of %s)." % (tool, ", ".join(_TOOLS))))
    kind = setting.get("kind")
    value_key = _SETTING_KINDS.get(kind)
    if value_key == None:
        problems.append(_problem(file, path + ".kind", "unknown setting kind %r (one of %s)." % (kind, ", ".join(_SETTING_KINDS.keys()))))
        return
    want = "list" if value_key == "flags" else "string"
    if type(setting.get(value_key)) != want:
        problems.append(_problem(file, "%s.%s" % (path, value_key), "missing field (a %s) for a `%s` setting." % (want, kind)))
    if "value" in setting and (kind != "define" or type(setting["value"]) != "string"):
        problems.append(_problem(file, path + ".value", "only a `define` has a `value`, a string."))
    _check_condition(problems, file, path, setting)

def _check_target(problems, file, path, target, packages, own):
    """One target. `packages` is the index of every package's products; `own` the package's target names."""
    if type(target) != "dict":
        problems.append(_problem(file, path, "must be a dict."))
        return
    kind = target.get("kind")
    if "kind" not in target:
        problems.append(_problem(file, path + ".kind", "missing field (one of %s)." % ", ".join(TARGET_KINDS)))
        return
    if kind not in TARGET_KINDS:
        problems.append(_problem(file, path + ".kind", "unknown target kind %r (one of %s)." % (kind, ", ".join(TARGET_KINDS))))
        return
    if kind == "binary":
        _need(problems, file, path, target, "url", "string")
        _need(problems, file, path, target, "checksum", "string")
        return
    _need(problems, file, path, target, "c99name", "string")
    _need(problems, file, path, target, "path", "string")
    _need(problems, file, path, target, "sources", "list")
    if kind == "clang":
        _need(problems, file, path, target, "public_headers", "string")
        _need(problems, file, path, target, "public_header_files", "list")
        module_map = target.get("module_map")
        if module_map != None:
            if type(module_map) != "dict" or len(module_map) != 1 or module_map.keys()[0] not in ("path", "umbrella") or type(module_map.values()[0]) != "string":
                problems.append(_problem(file, path + ".module_map", "is the module map file (`{\"path\": ...}`) or the umbrella header one is generated for (`{\"umbrella\": ...}`); leave it out to generate it from the public headers."))
    settings = _need(problems, file, path, target, "settings", "list")
    for i, setting in enumerate(settings or []):
        _check_setting(problems, file, "%s.settings[%d]" % (path, i), setting)
    deps = _need(problems, file, path, target, "deps", "list")
    for i, dep in enumerate(deps or []):
        dep_path = "%s.deps[%d]" % (path, i)
        if type(dep) != "dict":
            problems.append(_problem(file, dep_path, "must be a dict."))
        elif "target" in dep:
            if dep["target"] not in own:
                problems.append(_problem(file, dep_path + ".target", "names target %r, which the package does not have." % (dep["target"],)))
        elif "product" in dep:
            products = packages.get(dep.get("package"))
            if products == None:
                problems.append(_problem(file, dep_path + ".package", "names package %r, which the model does not have." % (dep.get("package"),)))
            elif dep["product"] not in products:
                problems.append(_problem(file, dep_path + ".product", "package %r has no product %r." % (dep["package"], dep["product"])))
        else:
            problems.append(_problem(file, dep_path, "a dependency is a `target`, or a `product` and its `package`."))
        if type(dep) == "dict":
            _check_condition(problems, file, dep_path, dep)
    resources = _need(problems, file, path, target, "resources", "list")
    for i, resource in enumerate(resources or []):
        res_path = "%s.resources[%d]" % (path, i)
        if type(resource) != "dict" or type(resource.get("path")) != "string":
            problems.append(_problem(file, res_path + ".path", "missing field (a string)."))
        elif resource.get("rule") not in _RESOURCE_RULES:
            problems.append(_problem(file, res_path + ".rule", "unknown rule %r (one of %s)." % (resource.get("rule"), ", ".join(_RESOURCE_RULES))))
        elif "localization" in resource and type(resource["localization"]) != "string":
            problems.append(_problem(file, res_path + ".localization", "must be a string."))

def _check_packages(problems, file, packages):
    # The index of what every package offers, built once: a dependency on a product is a lookup.
    index = {}
    for name, package in packages.items():
        if type(package) == "dict" and type(package.get("products")) == "dict":
            index[name] = package["products"]
    for name, package in packages.items():
        path = "packages.%s" % name
        if type(package) != "dict":
            problems.append(_problem(file, path, "must be a dict."))
            continue
        source = _need(problems, file, path, package, "source", "dict")
        for key in ["url", "version", "revision", "archive", "sha256"]:
            if source != None:
                _need(problems, file, path + ".source", source, key, "string")
        _need(problems, file, path, package, "name", "string")
        if "default_localization" in package and type(package["default_localization"]) != "string":
            problems.append(_problem(file, path + ".default_localization", "must be a string."))
        traits = _need(problems, file, path, package, "traits", "list")
        for i, trait in enumerate(traits or []):
            if type(trait) != "string":
                problems.append(_problem(file, "%s.traits[%d]" % (path, i), "must be a string."))
        products = _need(problems, file, path, package, "products", "dict")
        targets = _need(problems, file, path, package, "targets", "dict")
        for product, members in (products or {}).items():
            if type(members) != "list":
                problems.append(_problem(file, "%s.products.%s" % (path, product), "must be a list of target names."))
                continue
            for member in members:
                if member not in (targets or {}):
                    problems.append(_problem(file, "%s.products.%s" % (path, product), "names target %r, which the package does not have." % (member,)))
        for target_name, target in (targets or {}).items():
            _check_target(problems, file, "%s.targets.%s" % (path, target_name), target, index, targets)
    return index

def _check_absolute(problems, file, model):
    """Fails any key or value that starts with `/`: the model is built from named roots."""
    stack = [("", model)]

    # Starlark has no recursion and no `while`; every node is pushed once, so the bound is never met.
    for _ in range(1 << 30):
        if not stack:
            break
        path, node = stack.pop()
        if type(node) == "string":
            if node.startswith("/"):
                problems.append(_problem(file, path, "the value %r is an absolute path; every path is relative to a named root." % node))
        elif type(node) == "dict":
            for key, value in node.items():
                child = "%s.%s" % (path, key) if path else key
                if key.startswith("/"):
                    problems.append(_problem(file, child, "the key %r is an absolute path; every path is relative to a named root." % key))
                stack.append((child, value))
        elif type(node) == "list":
            for i, value in enumerate(node):
                stack.append(("%s[%d]" % (path, i), value))

def validate_model(model, file = "swiftpm_model.json"):
    """Checks a decoded `swiftpm_model.json` against schema 1.

    Args:
        model: The decoded file.
        file: The file's name or label, for messages.

    Returns:
        A list of messages, empty when the model is valid. Each names `file`, the key and the fix.
    """
    problems = []
    if type(model) != "dict":
        return [_problem(file, "(the file)", "must hold a JSON object.")]
    if "schema" not in model:
        return [_problem(file, "schema", "missing field (the schema version, %d)." % SCHEMA)]
    if model["schema"] != SCHEMA:
        return [_problem(file, "schema", "unknown schema version %r: this rules_flutter reads schema %d." % (model["schema"], SCHEMA))]

    toolchain = _need(problems, file, "", model, "toolchain", "dict")
    if toolchain != None:
        _need(problems, file, "toolchain", toolchain, "swift", "string")
        _need(problems, file, "toolchain", toolchain, "manifest_choice", "dict")
    inputs = _need(problems, file, "", model, "inputs", "dict")
    if inputs != None:
        _need(problems, file, "inputs", inputs, "Package.resolved", "string")
        _need(problems, file, "inputs", inputs, "manifests", "dict")
        host = _need(problems, file, "inputs", inputs, "host_inputs", "dict")
        if host != None:
            _need(problems, file, "inputs.host_inputs", host, "env", "list")
            _need(problems, file, "inputs.host_inputs", host, "files", "dict")
    _need(problems, file, "", model, "roots", "dict")
    packages = _need(problems, file, "", model, "packages", "dict")
    index = _check_packages(problems, file, packages) if packages != None else {}
    plugins = _need(problems, file, "", model, "plugins", "dict")
    for name, plugin in (plugins or {}).items():
        products = _need(problems, file, "plugins." + name, plugin, "products", "list") if type(plugin) == "dict" else None
        for i, ref in enumerate(products or []):
            where = "plugins.%s.products[%d]" % (name, i)
            if type(ref) != "dict" or ref.get("package") not in index:
                problems.append(_problem(file, where + ".package", "names package %r, which the model does not have." % (ref.get("package") if type(ref) == "dict" else ref,)))
            elif ref.get("name") not in index[ref["package"]]:
                problems.append(_problem(file, where + ".name", "package %r has no product %r." % (ref["package"], ref.get("name"))))
    aliases = _need(problems, file, "", model, "sdk_aliases", "dict")
    for package, pods in (aliases or {}).items():
        if packages != None and package not in packages:
            problems.append(_problem(file, "sdk_aliases." + package, "names package %r, which the model does not have." % package))
        if type(pods) != "list" or [p for p in pods if type(p) != "string"]:
            problems.append(_problem(file, "sdk_aliases." + package, "must be a list of pod names."))
    unchecked = _need(problems, file, "", model, "overlap_unchecked", "list")
    for i, pod in enumerate(unchecked or []):
        if type(pod) != "string":
            problems.append(_problem(file, "overlap_unchecked[%d]" % i, "must be a pod name."))
    _check_absolute(problems, file, model)
    return problems

def check_model(model, file = "swiftpm_model.json"):
    """Fails, naming every problem, when the model is not valid schema 1.

    Args:
        model: The decoded file.
        file: The file's name or label, for messages.
    """
    problems = validate_model(model, file)
    if problems:
        fail("swiftpm_model: %d problem(s):\n%s" % (len(problems), "\n".join(problems)))
