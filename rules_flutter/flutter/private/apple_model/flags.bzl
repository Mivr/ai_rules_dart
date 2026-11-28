"""Compiler flags of a pod, from the settings the pinned CocoaPods model records.

Under Xcode a pod's flags come from three places, and the model holds each: the settings the pod's
author wrote (`flags.pod`), the settings of the pod's target in the Pods project (`flags.target`,
where a Podfile's `post_install` writes) and the settings of the Pods project itself (`project`:
`POD_CONFIGURATION_DEBUG=1`, the default C and C++ standards). To these come what Xcode passes for
every pod: `-fmodule-name`, linker directives for imported modules, a Swift language mode.

`pod_flags` turns them into the options of one pod's library. A setting it cannot express is
returned in `cannot` with the pod's name in the caller's error; a flag that is known to differ from
Xcode's without stopping the build is returned in `differs`.
"""

visibility(["//flutter/private/apple_model/..."])

# Settings a pod author sets that change nothing in a Bazel build: Xcode-only switches, and paths to
# Swift's runtime that Flutter's old plugin template wrote.
_NO_EFFECT = [
    "ALWAYS_SEARCH_USER_PATHS",
    "CLANG_CXX_LIBRARY",
    "CLANG_UNDEFINED_BEHAVIOR_SANITIZER_NULLABILITY",
    "COMBINE_HIDPI_IMAGES",
    "DEFINES_MODULE",
    "LD_RUNPATH_SEARCH_PATHS",
    "LIBRARY_SEARCH_PATHS",
    "USE_HEADERMAP",
]

# The language modes of the Swift compiler, as Xcode's Swift specification lists them
# (`SupportedLanguageVersions` of Swift.xcspec: 4.0, 4.2, 5.0, 6.0).
_SWIFT_LANGUAGE_MODES = ["4", "4.2", "5", "6"]

_PLAIN = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+=:,./-"

_C_FAMILY = ["m", "mm", "c", "cc", "cpp", "cxx", "s", "S"]
_CXX = ["mm", "cc", "cpp", "cxx"]

def extension_of(path):
    """The extension of a file path, without the dot; empty when its name has none.

    Args:
        path: A path of the model.

    Returns:
        The text after the last dot of the last path segment.
    """
    base = path.rsplit("/", 1)[-1]
    return base.rsplit(".", 1)[-1] if "." in base else ""

def is_c_family(path):
    """Whether clang compiles the file: C, Objective-C, C++, Objective-C++ or assembly.

    Args:
        path: A path of the model.

    Returns:
        True for the extensions `objc_library` compiles.
    """
    return extension_of(path) in _C_FAMILY

def swift_language_mode(version):
    """The `-swift-version` Xcode passes for a pod's `SWIFT_VERSION`.

    CocoaPods writes the version the podspec names (5.9, 5.2), and the model keeps it. Xcode's build
    system passes it on only when it is a language mode of the compiler, without trailing zeros
    (5.0 is 5); any other version is cut to its major (5.9 is 5), and refused when that is no mode.

    Args:
        version: The model's `build.swift_version`.

    Returns:
        The language mode, or None when Xcode would refuse the version.
    """
    parts = version.split(".")
    for part in parts:
        if not part.isdigit():
            return None
    for _ in range(len(parts)):
        if len(parts) > 1 and int(parts[-1]) == 0:
            parts = parts[:-1]
    trimmed = ".".join(parts)
    if trimmed in _SWIFT_LANGUAGE_MODES:
        return trimmed
    if parts[0] in _SWIFT_LANGUAGE_MODES:
        return parts[0]
    return None

def make_word(word):
    """A word for an attribute Bazel expands Make variables in (every `copts`).

    Args:
        word: One argument, as the compiler is to receive it.

    Returns:
        The word with `$` doubled, so that it stands for itself.
    """
    return word.replace("$", "$$")

def cc_word(word):
    """A word for an attribute of the C-family rules, which Bazel also splits as a shell would.

    The model's words are final: CocoaPods' `LIBRARY_VERSION=\\"17.1.0\\"` is in it as
    `LIBRARY_VERSION="17.1.0"`, and Xcode passes `-DLIBRARY_VERSION="17.1.0"` as one argument. Bazel
    tokenizes `copts`, `defines` and `linkopts` of `objc_library` once more and would take the quotes
    for its own (the definition then is the number 17.1.0), so a word with anything but plain
    characters is quoted for that tokenizer.

    Args:
        word: One argument, as the compiler is to receive it.

    Returns:
        The word as `objc_library` has to be given it.
    """
    plain = bool(word)
    for c in word.elems():
        if c not in _PLAIN:
            plain = False
    if not plain:
        word = "'" + word.replace("'", "'\\''") + "'"
    return make_word(word)

def cc_words(words):
    """`cc_word` of each word.

    Args:
        words: Arguments, as the compiler is to receive them.

    Returns:
        The list for an attribute of a C-family rule.
    """
    return [cc_word(w) for w in words]

def by_configuration(values):
    """A value that CocoaPods has per configuration, for the build's compilation mode.

    Bazel's `-c opt` is CocoaPods' Release, or Profile with `--@rules_flutter//flutter:profile`;
    `dbg` and `fastbuild` are its Debug.

    Args:
        values: A dict of `Debug`, `Profile` and `Release` to a list.

    Returns:
        The list when the three are equal, else a `select` over them.
    """
    if values["Debug"] == values["Profile"] and values["Debug"] == values["Release"]:
        return values["Debug"]
    return select({
        Label("//flutter/private:profile"): values["Profile"],
        Label("//flutter:release"): values["Release"],
        "//conditions:default": values["Debug"],
    })

def _workspace_root(label):
    return native.package_relative_label(label).workspace_root

def _search_path(word, model, name, cannot, workspace_root):
    """A search path of the pod author with CocoaPods' variables replaced; None when it has no place here."""
    if "OBJECT_FILE_DIR" in word:
        # Xcode's directory of object files, where a pod with Swift finds its own generated header
        # (FirebaseAuth). The Swift half of a mixed pod hands that header to its other half here.
        return None
    own = model["deps"][name]
    for var in ("${PODS_TARGET_SRCROOT}", "$(PODS_TARGET_SRCROOT)"):
        word = word.replace(var, workspace_root(own["label"]) + "/" + own["root"])
    for var in ("${PODS_ROOT}/", "$(PODS_ROOT)/"):
        if word.startswith(var):
            pod, _, rest = word[len(var):].partition("/")
            other = model["deps"].get(pod)
            if not other or not other.get("root"):
                cannot.append("the search path %s names a pod that is not one of its dependencies in the model" % word)
                return None
            word = workspace_root(other["label"]) + "/" + other["root"] + ("/" + rest if rest else "")
    if "$(" in word or "${" in word:
        cannot.append("the search path %s has a variable these rules do not know" % word)
        return None
    return word

def _author_settings(name, pod, model, out, workspace_root):
    """The pod author's settings (`pod_target_xcconfig`), as CocoaPods split them into words."""
    for key, words in pod["flags"]["pod"].items():
        if key == "GCC_PREPROCESSOR_DEFINITIONS":
            out.clang.extend(["-D" + w for w in words])
        elif key in ("HEADER_SEARCH_PATHS", "USER_HEADER_SEARCH_PATHS"):
            flag = "-I" if key == "HEADER_SEARCH_PATHS" else "-iquote"
            out.clang.extend([flag + p for p in [_search_path(w, model, name, out.cannot, workspace_root) for w in words] if p])
        elif key in ("OTHER_CFLAGS", "WARNING_CFLAGS"):
            out.clang.extend(words)
        elif key == "CLANG_CXX_LANGUAGE_STANDARD":
            out.cxx.append("-std=" + words[0])
        elif key == "GCC_C_LANGUAGE_STANDARD":
            out.c_std.append("-std=" + words[0])
        elif key == "OTHER_SWIFT_FLAGS":
            out.swift.extend(words)
        elif key == "SWIFT_ACTIVE_COMPILATION_CONDITIONS":
            out.swift.extend(["-D" + w for w in words])
        elif key not in _NO_EFFECT and not key.startswith("CLANG_WARN_") and "[" not in key:
            out.cannot.append("the setting %s of its podspec (pod_target_xcconfig) is not one these rules map" % key)

def _target_settings(pod, out):
    """What is set on the pod's target in the Pods project: a Podfile's `post_install` writes here."""
    for key, words in pod["flags"]["target"].items():
        if key == "GCC_PREPROCESSOR_DEFINITIONS":
            out.clang.extend(["-D" + w for w in words])
        elif key == "OTHER_CFLAGS":
            out.clang.extend(words)
        elif key == "OTHER_SWIFT_FLAGS":
            out.swift.extend(words)
        elif key == "SWIFT_ACTIVE_COMPILATION_CONDITIONS":
            out.swift.extend(["-D" + w for w in words])

def _user_settings(name, pod, root, out):
    """What the pod tells its users (`user_target_xcconfig`): search paths into the pod itself."""
    for key, words in pod["flags"]["user"].items():
        if key == "GCC_PREPROCESSOR_DEFINITIONS":
            # For the user of the pods, the app target: the hub puts them on the aggregate target.
            continue
        if key == "HEADER_SEARCH_PATHS":
            for word in words:
                prefix = "${PODS_ROOT}/%s/" % name
                if word.startswith(prefix):
                    out.includes.append(root + "/" + word[len(prefix):])
                else:
                    out.cannot.append("the search path %s it gives its users (user_target_xcconfig) is outside the pod" % word)
        elif key not in _NO_EFFECT:
            out.cannot.append("the setting %s it gives its users (user_target_xcconfig) is not one these rules map" % key)

def _definitions(settings):
    words = settings.get("GCC_PREPROCESSOR_DEFINITIONS", [])
    return [w for w in ([words] if type(words) == "string" else words) if w != "$(inherited)"]

def pod_flags(name, pod, model, workspace_root = _workspace_root):
    """The compiler options of one pod.

    Args:
        name: The pod target's name in the model.
        pod: The pod's entry of the model.
        model: `MODEL` of the pod's repository: `deps` (label and root of this pod, of its
            dependencies and of the pods its settings name) and `project` (the Pods project's
            settings).
        workspace_root: Gives the execution path of a label's repository; a test passes its own.

    Returns:
        A struct: `clang` (options of every C-family file, the last of them the pod author's),
        `swift`, `cxx` and `c_std` (language standards for C++ and C alone), `objc_std` (the C
        standard for a pod without C++, where it can reach the Objective-C files), `includes`
        (what dependents search, relative to the repository), `configurations` (definitions per
        CocoaPods configuration: `Debug`, `Profile`, `Release`), `cannot` (settings these rules
        cannot build) and `differs` (flags known to differ from Xcode's).
    """
    own = model["deps"][name]
    here = workspace_root(own["label"])
    module = pod["build"]["module_name"]
    sources = pod["sources"]

    # Xcode's own for every file of a pod, from its log of the stock build: `-fmodule-name`, so that
    # the pod's own headers are read as text and not as the module others import; and linker
    # directives for the modules a file imports, which Bazel's Apple toolchain turns off. Pods count
    # on them: AppAuth uses the Security framework and names only SafariServices. A pod that does
    # not want them says so itself (FirebaseCore: `-fno-autolink` in OTHER_CFLAGS), and its word
    # comes later. Then CocoaPods' own: COCOAPODS=1 and its private header store.
    out = struct(
        clang = ["-fautolink", "-fmodule-name=" + module, "-DCOCOAPODS=1", "-I%s/hdr/%s/private" % (here, name), "-I%s/hdr/%s/private/%s" % (here, name, name)],
        swift = ["-DCOCOAPODS"],
        cxx = [],
        c_std = [],
        includes = ["hdr/%s/public" % name, "hdr/%s/public/%s" % (name, name)],
        cannot = [],
        differs = [],
    )
    _author_settings(name, pod, model, out, workspace_root)
    _target_settings(pod, out)
    _user_settings(name, pod, own["root"], out)

    # What the Pods project sets for every target: the C and C++ standards a pod does not choose
    # itself, and per configuration CocoaPods' POD_CONFIGURATION_<NAME>=1.
    project = model["project"]
    shared = project.get("*", {})
    if not out.c_std and shared.get("GCC_C_LANGUAGE_STANDARD"):
        out.c_std.append("-std=" + shared["GCC_C_LANGUAGE_STANDARD"])
    if not out.cxx and shared.get("CLANG_CXX_LANGUAGE_STANDARD"):
        out.cxx.append("-std=" + shared["CLANG_CXX_LANGUAGE_STANDARD"])
    configurations = {
        configuration: _definitions(project[configuration] if "GCC_PREPROCESSOR_DEFINITIONS" in project.get(configuration, {}) else shared)
        for configuration in ("Debug", "Profile", "Release")
    }

    # Xcode gives the C standard to Objective-C files as well as to C files. objc_library has an
    # attribute for C alone, and `copts` reaches C++ too, which refuses a C standard: so `copts`
    # carries it where the pod has no C++ or Objective-C++ file.
    has_cxx = len([s for s in sources if extension_of(s) in _CXX]) > 0
    objc_std = []
    c_std = out.c_std
    if c_std and not has_cxx:
        objc_std = c_std
        c_std = []
    elif c_std and len([s for s in sources if extension_of(s) == "m"]) > 0:
        out.differs.append("the C standard %s does not reach the Objective-C files of a pod with C++" % c_std[0])

    # Swift's view of C (its Clang importer) gets the definitions the C family gets, as under Xcode.
    for word in [w for w in out.clang if w.startswith("-D")]:
        out.swift.extend(["-Xcc", word])

    # CocoaPods' `compiler_flags`: the same words for every C-family file of the pod, or not built.
    groups = pod["compiler_flags_by_file"]
    if len(groups) == 1 and len(groups.values()[0]) == len([s for s in sources if is_c_family(s)]):
        out.clang.extend(groups.keys()[0].split(" "))
    elif groups:
        out.cannot.append("its podspec gives compiler flags to some files and not to others (compiler_flags per subspec)")

    if pod["build"].get("swift_version") and len([s for s in sources if extension_of(s) == "swift"]) > 0:
        mode = swift_language_mode(pod["build"]["swift_version"])
        if mode:
            out.swift.extend(["-swift-version", mode])
        else:
            out.cannot.append("its Swift version %s is no language mode of the compiler" % pod["build"]["swift_version"])

    return struct(
        clang = out.clang,
        swift = out.swift,
        cxx = out.cxx,
        c_std = c_std,
        objc_std = objc_std,
        has_cxx = has_cxx,
        includes = out.includes,
        configurations = configurations,
        cannot = out.cannot,
        differs = out.differs,
    )
