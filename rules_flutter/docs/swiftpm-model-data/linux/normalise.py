"""normalise.py <root> <raw.json> [dump]: print the SwiftPM JSON with <root> replaced by <root> marker
and each target's `sources` replaced by `sources_count`, keys sorted, as the saved macOS files."""
import json, re, sys
root, path = sys.argv[1], sys.argv[2]
keep_sources = len(sys.argv) > 3 and sys.argv[3] == "dump"   # only `describe` files carry sources_count
prefix = re.compile("^" + re.escape(root) + "(?=/|$)")
def walk(o):
    if isinstance(o, dict):
        o = {k: walk(v) for k, v in o.items()}
        if not keep_sources and "sources" in o and isinstance(o["sources"], list):
            o["sources_count"] = len(o.pop("sources"))
        return o
    if isinstance(o, list):
        return [walk(v) for v in o]
    if isinstance(o, str):
        return prefix.sub("<root>", o)
    return o
json.dump(walk(json.load(open(path))), sys.stdout, indent=2, sort_keys=True)
print()
