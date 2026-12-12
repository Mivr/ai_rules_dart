"""compare.py <macos-dir> <linux-dir>: per file, "equal" or the first difference (JSON path).
Compares parsed JSON, so formatting differences do not count."""
import json, sys, os, glob
def first_diff(a, b, p="$"):
    if type(a) != type(b): return f"{p}: macOS {json.dumps(a)[:80]} vs Linux {json.dumps(b)[:80]}"
    if isinstance(a, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a: return f"{p}.{k}: only on Linux"
            if k not in b: return f"{p}.{k}: only on macOS"
            r = first_diff(a[k], b[k], f"{p}.{k}")
            if r: return r
        return None
    if isinstance(a, list):
        for i in range(max(len(a), len(b))):
            if i >= len(a): return f"{p}[{i}]: only on Linux"
            if i >= len(b): return f"{p}[{i}]: only on macOS"
            r = first_diff(a[i], b[i], f"{p}[{i}]")
            if r: return r
        return None
    return None if a == b else f"{p}: macOS {json.dumps(a)[:80]} vs Linux {json.dumps(b)[:80]}"
mac, lin = sys.argv[1:3]
for lf in sorted(glob.glob(os.path.join(lin, "*.json"))):
    name = os.path.basename(lf); mf = os.path.join(mac, name)
    if not os.path.exists(mf): print(f"{name}\tno macOS file"); continue
    d = first_diff(json.load(open(mf)), json.load(open(lf)))
    print(f"{name}\t{'equal' if d is None else d}")
