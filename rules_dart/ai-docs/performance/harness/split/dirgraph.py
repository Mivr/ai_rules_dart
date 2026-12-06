#!/usr/bin/env python3
"""How a package's libraries fall into directory modules: cycles between directories, and an adaptive split.

usage: dirgraph.py <package root holding lib/> <package name>
       dirgraph.py --gen <files> <files per dir>     (the app61k core_big shape, no package on disk)
Prints one block of numbers; reads sources only as text (imports, exports, parts).
"""
import os, re, sys
from collections import defaultdict

STATEMENT = re.compile(r"""^\s*(import|export|part)\s+(r?['"][^;]*);""", re.M)
FIRST_URI = re.compile(r"""^r?['"]([^'"]+)['"]""")
ALTERNATE_URI = re.compile(r"""\)\s*r?['"]([^'"]+)['"]""")    # `if (dart.library.io) 'io.dart'`


def directive_uris(text):
    """(kind, uri) for every import, export and part of a file, with every alternate of a conditional one."""
    for kind, body in STATEMENT.findall(text):
        first = FIRST_URI.match(body)
        if first:
            yield kind, first.group(1)
            for uri in ALTERNATE_URI.findall(body):
                yield kind, uri


def load_package(root, name):
    lib = os.path.join(root, "lib")
    files = []
    for d, _, fs in os.walk(lib):
        files += [os.path.relpath(os.path.join(d, f), lib) for f in fs if f.endswith(".dart")]
    fileset = set(files)
    edges = defaultdict(set)
    owner = {}
    kinds = {"import": defaultdict(set), "export": defaultdict(set)}
    stats = {"parts": 0, "files": len(files)}
    for f in files:
        text = open(os.path.join(lib, f), encoding="utf-8", errors="replace").read()
        for kind, uri in directive_uris(text):
            if uri.startswith("package:"):
                if not uri.startswith(f"package:{name}/"):
                    continue
                target = uri[len(f"package:{name}/"):]
            elif ":" in uri:
                continue
            else:
                target = os.path.normpath(os.path.join(os.path.dirname(f), uri))
            if target not in fileset:
                continue
            if kind == "part":
                owner[target] = f
                stats["parts"] += 1
            else:
                edges[f].add(target)
                kinds[kind][f].add(target)
    return files, edges, owner, kinds, stats


def load_gen(n, per_dir):
    files = [f"src/d{m // per_dir}/f{m}.dart" for m in range(n)]
    edges = defaultdict(set)
    for m in range(n):
        imps = [m // 2] if m > 0 else []
        if m > 3 and (m * 7 + 3) % m != m // 2:
            imps.append((m * 7 + 3) % m)
        for j in imps:
            edges[files[m]].add(files[j])
    return files, edges, {}, {"import": edges, "export": {}}, {"parts": 0, "files": n}


def scc(nodes, succ):
    """Iterative Tarjan: list of components (lists of nodes)."""
    index, low, on, stack, out, counter = {}, {}, set(), [], [], [0]
    for s in nodes:
        if s in index:
            continue
        work = [(s, iter(succ(s)))]
        index[s] = low[s] = counter[0]; counter[0] += 1; stack.append(s); on.add(s)
        while work:
            v, it = work[-1]
            for w in it:
                if w not in index:
                    index[w] = low[w] = counter[0]; counter[0] += 1; stack.append(w); on.add(w)
                    work.append((w, iter(succ(w))))
                    break
                if w in on:
                    low[v] = min(low[v], index[w])
            else:
                work.pop()
                if work:
                    low[work[-1][0]] = min(low[work[-1][0]], low[v])
                if low[v] == index[v]:
                    comp = []
                    while True:
                        w = stack.pop(); on.discard(w); comp.append(w)
                        if w == v:
                            break
                    out.append(comp)
    return out


def key_at(path, depth):
    """Group of a file: its first `depth` directories below src/ (or the lib root's own files)."""
    parts = path.split(os.sep)
    if parts[0] == "src":
        parts = parts[1:]
    dirs = parts[:-1][:depth]
    return "/".join(dirs) if dirs else "."


def main():
    if sys.argv[1] == "--gen":
        files, edges, owner, kinds, stats = load_gen(int(sys.argv[2]), int(sys.argv[3]))
        label = f"gen core_big shape, {sys.argv[2]} files, {sys.argv[3]} per dir"
    else:
        files, edges, owner, kinds, stats = load_package(sys.argv[1], sys.argv[2])
        label = f"{sys.argv[2]}"
    rep = {f: owner.get(f, f) for f in files}          # a part file travels with its library
    libs = sorted(set(rep.values()))
    succ_lib = defaultdict(set)
    for a, bs in edges.items():
        for b in bs:
            ra, rb = rep[a], rep[b]
            if ra != rb:
                succ_lib[ra].add(rb)
    size = defaultdict(int)
    for f in files:
        size[rep[f]] += 1
    comps = scc(libs, lambda v: succ_lib[v])
    big = max(comps, key=len)
    print(f"== {label}: {len(files)} files, {len(libs)} libraries, {sum(len(v) for v in succ_lib.values())} library edges")
    big_files = sum(size[l] for l in big)
    print(f"   library-level SCCs: {len(comps)}; largest holds {len(big)} libraries ({100 * len(big) / len(libs):.1f}% of libraries) "
          f"and {big_files} files ({100 * big_files / len(files):.1f}% of files)")
    # Shape numbers the generator reproduces (GEN-v3): fan-out, SCC size histogram, exports, parts, depth.
    out_deg = sorted(len({rep[b] for b in kinds["import"].get(f, ())} - {rep[f]}) for f in libs for f in [f])
    exp_libs = [f for f in libs if kinds["export"].get(f)]
    exp_edges = sum(len(v) for v in kinds["export"].values())
    hist = defaultdict(int)
    for c in comps:
        sz = sum(size[l] for l in c)
        hist["1" if sz == 1 else "2-4" if sz <= 4 else "5-20" if sz <= 20 else ">20"] += len(c) if False else sz
    comp_of0 = {}
    for ci, c in enumerate(comps):
        for l in c:
            comp_of0[l] = ci
    depth_of = [0] * len(comps)
    for ci, c in enumerate(comps):                       # dependencies come first
        d = 0
        for l in c:
            for m in succ_lib[l]:
                if comp_of0[m] != ci:
                    d = max(d, depth_of[comp_of0[m]])
        depth_of[ci] = d + 1
    n_l = len(libs)
    print(f"   fan-out (distinct imports per library, exports not counted): mean {sum(out_deg) / n_l:.2f}, median {out_deg[n_l // 2]}, "
          f"p90 {out_deg[int(n_l * 0.9)]}, max {out_deg[-1]}")
    print(f"   SCC sizes, share of FILES by the size of their SCC in files: " + ", ".join(f"{k}: {100 * hist[k] / len(files):.0f}%" for k in ("1", "2-4", "5-20", ">20")) + f"; SCC count {len(comps)}")
    print(f"   exports: {len(exp_libs)} libraries export something ({100 * len(exp_libs) / n_l:.1f}%), {exp_edges} export edges ({exp_edges / n_l:.2f} per library)")
    print(f"   parts: {stats['parts']} part files ({100 * stats['parts'] / len(files):.1f}% of files); depth (longest chain of SCCs): {max(depth_of)}")
    for depth in (1, 2, 3):
        grp = {l: key_at(l, depth) for l in libs}
        gs = sorted(set(grp.values()))
        succ_g = defaultdict(set)
        for a, bs in succ_lib.items():
            for b in bs:
                if grp[a] != grp[b]:
                    succ_g[grp[a]].add(grp[b])
        gcomps = scc(gs, lambda v: succ_g[v])
        fcount = defaultdict(int)
        for l in libs:
            fcount[grp[l]] += size[l]
        mods = sorted((sum(fcount[g] for g in c) for c in gcomps), reverse=True)
        cyc = [c for c in gcomps if len(c) > 1]
        print(f"   depth {depth}: {len(gs)} directories, {len(cyc)} cyclic groups ({sum(len(c) for c in cyc)} dirs); "
              f"after merging cycles {len(mods)} modules, largest {mods[0]} files ({100 * mods[0] / len(files):.0f}%), "
              f"median {mods[len(mods) // 2]}, modules over 1000 files: {sum(1 for m in mods if m > 1000)}")

    # Topological chunks: libraries' SCCs in dependency order, filled into modules of at most `limit` files (an SCC
    # larger than the limit is one module). Any such cut is acyclic by construction.
    comp_of = {}
    for ci, c in enumerate(comps):
        for l in c:
            comp_of[l] = ci
    csize = [sum(size[l] for l in c) for c in comps]
    n_files = len(files)
    for limit in sorted({max(10, n_files // 10), 1000, 2000}):
        mod_of_comp, mods, cur = {}, [], 0
        for ci in range(len(comps)):          # Tarjan emits dependencies first
            if cur and cur + csize[ci] > limit:
                mods.append(cur); cur = 0
            mod_of_comp[ci] = len(mods); cur += csize[ci]
        if cur:
            mods.append(cur)
        mod = {l: mod_of_comp[comp_of[l]] for l in libs}
        # Expected files compiled from scratch by a body edit in a random library, then a restart: its module's size.
        exp = sum(size[l] * mods[mod[l]] for l in libs) / n_files
        # API edit: the distinct modules holding a direct importer of the edited library, plus its own; mean files.
        importers = defaultdict(set)
        for a, bs in succ_lib.items():
            for b in bs:
                importers[b].add(a)
        api = 0
        for l in libs:
            ms = {mod[l]} | {mod[a] for a in importers[l]}
            api += size[l] * sum(mods[m] for m in ms)
        cross = sum(1 for a, bs in succ_lib.items() for b in bs if mod[a] != mod[b])
        print(f"   topo chunks (limit {limit}): {len(mods)} modules, largest {max(mods)} files ({100 * max(mods) / n_files:.0f}%), "
              f"cold body edit recompiles {exp:.0f} files ({100 * exp / n_files:.0f}% of the package), "
              f"API edit {api / n_files:.0f} files ({100 * api / n_files / n_files:.0f}%), {cross} cross-module library edges")

    # Adaptive: split a module that is over `limit` files by one more directory level, until it cannot be split.
    for limit in (1000, 2000):
        final = []

        def split(members, depth):
            n = sum(size[l] for l in members)
            if n <= limit or depth > 8:
                final.append(n); return
            grp = {l: key_at(l, depth) for l in members}
            gs = sorted(set(grp.values()))
            if len(gs) == 1:
                split(members, depth + 1) if depth < 8 else final.append(n)
                return
            mem = set(members)
            succ_g = defaultdict(set)
            for a in members:
                for b in succ_lib[a]:
                    if b in mem and grp[a] != grp[b]:
                        succ_g[grp[a]].add(grp[b])
            gcomps = scc(gs, lambda v: succ_g[v])
            if len(gcomps) == 1:
                split(members, depth + 1) if depth < 8 else final.append(n)
                return
            by = defaultdict(list)
            for l in members:
                by[grp[l]].append(l)
            for c in gcomps:
                split([l for g in c for l in by[g]], depth + 1)
        split(libs, 1)
        final.sort(reverse=True)
        print(f"   adaptive (limit {limit}): {len(final)} modules, largest {final[0]} files ({100 * final[0] / len(files):.0f}%), "
              f"files in modules over the limit {sum(m for m in final if m > limit)}")


main()
