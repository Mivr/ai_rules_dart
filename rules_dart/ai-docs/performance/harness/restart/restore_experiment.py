import os, sys, time, shutil, resource
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from frontend_server_client import FE
root, n, work = sys.argv[1], int(sys.argv[2]), sys.argv[3]
os.makedirs(work, exist_ok=True)
sz = lambda p: os.path.getsize(p) / 1e6
leaf = n - 1; stamp = [0]
def edit(i):
    stamp[0] += 1
    f = f"{root}/lib/f{i}.dart"; s = open(f).read().replace("var s = x + ", f"var s = x + {stamp[0]} + ", 1); open(f, "w").write(s)
def rss(): return resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1024
a = f"{work}/a.dill"
fe = FE(root, a, ["--incremental-serialization"])
t, r = fe.compile(); print(f"N={n}: fresh compile {t:.1f}s, dill {sz(a):.0f} MB, server max rss so far {rss():.0f} MB"); fe.accept()
edit(leaf)
t, r = fe.recompile([f"file://{root}/lib/f{leaf}.dart"]); print(f"warm body edit (in memory) {t:.2f}s"); fe.accept(); fe.quit()
# the dill of the tree before the edit, for the restart cases
shutil.copy(a, f"{work}/init_old.dill")
fe = FE(root, f"{work}/c0.dill", []); fe.compile(); fe.quit(); shutil.copy(f"{work}/c0.dill", f"{work}/init_cur.dill")  # fresh compile of the tree with edit 1
def restart(init, label):
    out = f"{work}/r_{label}.dill"
    fe = FE(root, out, [f"--initialize-from-dill={init}", "--incremental-serialization"])
    t, r = fe.compile(); print(f"{label}: first request after restart {t:.1f}s, dill {sz(out):.0f} MB"); fe.accept(); return fe, out
fe, out = restart(f"{work}/init_cur.dill", "restart_no_edit"); fe.quit()
edit(leaf)  # a second edit while the server is down
fe, out = restart(f"{work}/init_cur.dill", "restart_one_edit")
fr = f"{work}/fresh.dill"; f2 = FE(root, fr); t2, _ = f2.compile(); f2.quit()
print(f"fresh compile of the edited tree {t2:.1f}s; restored dill byte-identical to it: {open(out,'rb').read() == open(fr,'rb').read()} ({os.path.getsize(out)} vs {os.path.getsize(fr)} B)")
edit(leaf)
t, r = fe.recompile([f"file://{root}/lib/f{leaf}.dart"]); print(f"edit after the restore (in memory) {t:.2f}s"); fe.quit()
print(f"max child rss {rss():.0f} MB")
