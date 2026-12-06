import os, random, sys, json
root, n = sys.argv[1], int(sys.argv[2])
rnd = random.Random(7)
lib = os.path.join(root, "lib"); os.makedirs(lib, exist_ok=True)
for i in range(n):
    imps = {rnd.randrange(i) for _ in range(rnd.choice([1, 2]))} if i else set()
    lines = [f"import 'f{j}.dart';" for j in sorted(imps)]
    lines += ["", f"class C{i} {{", f"  final int v;", f"  const C{i}(this.v);"]
    for k in range(6):
        lines.append(f"  int m{k}(int x) {{ var s = x + v + {k}; for (var q = 0; q < 3; q++) {{ s += q * {i % 7}; }} return s; }}")
    for j in sorted(imps):
        lines.append(f"  int use{j}(C{j} o) => o.m0(v) + o.m1({i});")
    lines += ["}", f"int top{i}(int x) => C{i}(x).m2(x);"]
    open(os.path.join(lib, f"f{i}.dart"), "w").write("\n".join(lines) + "\n")
open(os.path.join(lib, "all.dart"), "w").write("".join(f"export 'f{i}.dart';\n" for i in range(n)))
open(os.path.join(root, "main.dart"), "w").write("import 'package:big/all.dart';\nvoid main() => print(top0(1));\n")
os.makedirs(os.path.join(root, ".dart_tool"), exist_ok=True)
json.dump({"configVersion": 2, "packages": [{"name": "big", "rootUri": "../", "packageUri": "lib/", "languageVersion": "3.13"}]}, open(os.path.join(root, ".dart_tool/package_config.json"), "w"))
