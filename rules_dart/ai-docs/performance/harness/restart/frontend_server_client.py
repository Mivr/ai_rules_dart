import subprocess, sys, time, os, uuid
SDK = os.environ.get("DART_SDK") or sys.exit("frontend_server_client: set DART_SDK to the unpacked dart-sdk directory (Dart 3.13.5)")
class FE:
    def __init__(self, root, out, extra=()):
        self.root = root
        cmd = [f"{SDK}/bin/dartaotruntime", f"{SDK}/bin/snapshots/frontend_server_aot.dart.snapshot",
               "--sdk-root", f"{SDK}/lib/_internal/", "--platform", f"{SDK}/lib/_internal/vm_platform_strong.dill",
               "--packages", f"{root}/.dart_tool/package_config.json", "--output-dill", out, "--target=vm", "--no-link-platform", "--incremental", *extra]
        self.p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
    def _read(self):
        key = None; lines = []
        while True:
            l = self.p.stdout.readline()
            if not l: raise RuntimeError("eof: " + self.p.stderr.read()[:2000])
            l = l.rstrip("\n")
            if l.startswith("result "):
                key = l.split()[1]; lines = []; continue
            if key and l.startswith(key + " "):
                return l[len(key):].strip(), lines
            lines.append(l)
    def send(self, s): self.p.stdin.write(s + "\n"); self.p.stdin.flush()
    def compile(self):
        t = time.time(); self.send(f"compile file://{self.root}/main.dart"); r = self._read(); return time.time() - t, r
    def recompile(self, uris):
        t = time.time(); k = uuid.uuid4().hex
        self.send(f"recompile file://{self.root}/main.dart {k}")
        for u in uris: self.send(u)
        self.send(k); r = self._read(); return time.time() - t, r
    def accept(self): self.send("accept")
    def quit(self): self.send("quit"); self.p.wait()
