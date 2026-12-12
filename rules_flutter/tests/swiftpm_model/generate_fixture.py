#!/usr/bin/env python3
"""Writes `firebase_core_model.bzl`: the model of `firebase_core`'s closure, from the saved data.

    python3 -I generate_fixture.py ../../docs/swiftpm-model-data > firebase_core_model.bzl

Reads `packages/*.dump.json`, `packages/*.describe.json` and `plugins/firebase_core__*` of
`docs/swiftpm-model-data/` and writes the model of schema 1 (the design page of the SwiftPM model, "The model").
What the saved data does not hold is made up and marked: the committed `describe` files keep only
`sources_count`, so source files are `<target>_<n>.<ext>`; the revision is the 12 digits of the
checkout's name padded with zeros; the archive digest is all zeros.
"""
import glob
import json
import os
import re
import sys

root = sys.argv[1]

# (package identity, url, version) of what firebase_core reaches, from firebase-ios-sdk's deps.json.
PACKAGES = {}
for path in glob.glob(os.path.join(root, "packages", "*.dump.json")):
    base = os.path.basename(path)[: -len(".dump.json")]
    name, rev = base.split("@")
    PACKAGES.setdefault(name.lower(), []).append((rev, path))

firebase = "firebase-ios-sdk"
deps = json.load(open(glob.glob(os.path.join(root, "packages", firebase + "@*.deps.json"))[0]))
urls = {d["identity"]: (d["url"], d["version"]) for d in deps["dependencies"]}
urls[firebase] = ("https://github.com/firebase/firebase-ios-sdk", "13.1.1")


def load(identity):
    # app-check and gtm-session-fetcher have two revisions; firebase_core reaches neither.
    rev, path = sorted(PACKAGES[identity])[0]
    dump = json.load(open(path))
    describe = json.load(open(path.replace(".dump.json", ".describe.json")))
    return rev, dump, describe


def platform_names(condition):
    out = {}
    if condition and condition.get("platformNames"):
        out["platforms"] = sorted(condition["platformNames"])
    if condition and condition.get("traits"):
        out["traits"] = sorted(condition["traits"])
    return {"when": out} if out else {}


def setting(s):
    (kind, body), = s["kind"].items()
    out = {"tool": s["tool"]}
    value = body.get("_0")
    if kind == "define":
        name, _, val = value.partition("=")
        out.update({"kind": "define", "name": name})
        if val:
            out["value"] = val
    elif kind == "headerSearchPath":
        out.update({"kind": "header_search_path", "path": value})
    elif kind == "unsafeFlags":
        out.update({"kind": "unsafe_flags", "flags": value})
    elif kind == "linkedFramework":
        out.update({"kind": "linked_framework", "name": value})
    elif kind == "linkedLibrary":
        out.update({"kind": "linked_library", "name": value})
    elif kind == "enableUpcomingFeature":
        out.update({"kind": "enable_upcoming_feature", "name": value})
    elif kind == "swiftLanguageMode":
        out.update({"kind": "swift_language_mode", "name": str(value)})
    else:
        raise SystemExit("unknown setting kind " + kind)
    out.update(platform_names(s.get("condition")))
    return out


def dep_entries(target, dump, own):
    out = []
    for d in target["dependencies"]:
        (kind, body), = d.items()
        if kind == "byName":
            n = body[0]
            if n in own:
                entry = {"target": n}
            else:
                raise SystemExit("byName %s is not a target of its package" % n)
            cond = body[1]
        elif kind == "target":
            entry, cond = {"target": body[0]}, body[1]
        else:
            entry, cond = {"product": body[0], "package": ident.get(body[1]) or ident[body[1].lower()]}, body[3]
        entry.update(platform_names(cond))
        out.append(entry)
    return out


closure = {}  # identity -> set of target names
queue = [(firebase, ["FirebaseCore"])]  # the products firebase_core's manifest names: FirebaseCore
seen_products = set()
ident = {}  # package display name -> identity
for identity in PACKAGES:
    rev, dump, describe = load(identity)
    ident[dump["name"]] = identity
    ident[dump["name"].lower()] = identity


def product_targets(identity, product):
    rev, dump, describe = load(identity)
    for p in dump["products"]:
        if p["name"] == product:
            return p["targets"]
    raise SystemExit("no product %s in %s" % (product, identity))


closure = {}
PLUGIN_PRODUCTS = ["FirebaseCore", "FirebaseInstallations"]  # firebase_core's Package.swift
work = [(firebase, t) for p in PLUGIN_PRODUCTS for t in product_targets(firebase, p)]
products_needed = {firebase: set(PLUGIN_PRODUCTS)}
while work:
    identity, tname = work.pop()
    if tname in closure.setdefault(identity, set()):
        continue
    closure[identity].add(tname)
    rev, dump, describe = load(identity)
    own = {t["name"]: t for t in dump["targets"]}
    for d in own[tname]["dependencies"]:
        (kind, body), = d.items()
        if kind in ("byName", "target"):
            work.append((identity, body[0]))
        else:
            pkg = ident.get(body[1]) or ident[body[1].lower()]
            products_needed.setdefault(pkg, set()).add(body[0])
            for t in product_targets(pkg, body[0]):
                work.append((pkg, t))

packages = {}
for identity in sorted(closure):
    rev, dump, describe = load(identity)
    own = {t["name"]: t for t in dump["targets"]}
    desc = {t["name"]: t for t in describe["targets"]}
    url, version = urls[identity]
    targets = {}
    for tname in sorted(closure[identity]):
        t, d = own[tname], desc[tname]
        if t["type"] == "binary":
            targets[tname] = {"kind": "binary", "url": t["url"], "checksum": t["checksum"]}
            continue
        kind = {"ClangTarget": "clang", "SwiftTarget": "swift"}[d["module_type"]]
        ext = ".swift" if kind == "swift" else ".m"
        entry = {
            "kind": kind,
            "c99name": d["c99name"],
            "path": t.get("path") or d["path"],
            "sources": ["%s_%d%s" % (tname, i, ext) for i in range(d["sources_count"])],
            "settings": [setting(s) for s in t["settings"]],
            "deps": dep_entries(t, dump, own),
            "resources": [{"path": r["path"], "rule": list(r["rule"])[0]} for r in t["resources"]],
        }
        if kind == "clang":
            entry["public_headers"] = t.get("publicHeadersPath", "include")
            entry["public_header_files"] = ["%s_%d.h" % (tname, i) for i in range(2)]
        targets[tname] = entry
    products = {}
    for p in dump["products"]:
        if p["name"] in products_needed.get(identity, ()):
            products[p["name"]] = p["targets"]
    packages[identity] = {
        "name": dump["name"],
        **({"default_localization": dump["defaultLocalization"]} if dump.get("defaultLocalization") else {}),
        "source": {
            "url": url,
            "version": version,
            "revision": rev + "0" * (40 - len(rev)),
            "archive": "%s/archive/%s.tar.gz" % (url.removesuffix(".git"), rev + "0" * (40 - len(rev))),
            "sha256": "0" * 64,
        },
        "traits": sorted(t["name"] for t in dump.get("traits", []) if t["name"] != "default" and t["name"] in ("Firestore",)) if identity == firebase else [],
        "targets": targets,
        "products": products,
    }

model = {
    "schema": 1,
    "toolchain": {"swift": "6.4.2", "manifest_choice": {}},
    "inputs": {
        "Package.resolved": "sha256:" + "0" * 64,
        "manifests": {"flutter_pub:firebase_core/ios/firebase_core/Package.swift": "sha256:" + "0" * 64},
        "host_inputs": {"env": [], "files": {}},
    },
    "roots": {"flutter_pub:firebase_core": "ios/firebase_core"},
    "packages": packages,
    "plugins": {"firebase_core": {"products": [{"package": firebase, "name": p} for p in PLUGIN_PRODUCTS]}},
    "sdk_aliases": {},
    "overlap_unchecked": [],
}

print('"""The model of `firebase_core`\'s closure, written by `generate_fixture.py` from `docs/swiftpm-model-data/`.\n\nSource file names, revisions and archive digests are made up (see the generator); the rest is what\n`dump-package` and `describe` reported."""\n')
print('visibility(["//tests/swiftpm_model/..."])\n')
print('FIREBASE_CORE_MODEL_JSON = """%s"""' % json.dumps(model, indent=1, sort_keys=True))
