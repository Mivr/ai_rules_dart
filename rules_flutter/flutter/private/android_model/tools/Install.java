// `bazel run //:app_install`: builds the split APKs of a debug build, installs them and starts the app.
//
// Only what changed is sent. The device keeps a small list of what it has (split name and sha256, in
// /data/local/tmp); a split whose hash is the same is left alone, so after a Dart edit only the `dart`
// split travels and after a Kotlin edit only that project's split. The first install, a changed set of
// splits, or a device that lost the app, installs everything.
//
// The hash of a split is the expensive part (the base split of a large app is 128 MB). The state file
// therefore also remembers (in a second file next to the state, so that an older tool still reads the
// state) per split, the digest together with what the file system says about the
// file (real path, size, mtime, ctime, inode, device). A split is not hashed again when all of that is
// unchanged and the entry was taken from a file that had been quiet for two seconds (the clock of the
// file system is coarse). Anything else is hashed: a file written within two seconds of the stat, a
// platform without ctime or file keys, an entry that does not parse. Hashing starts at once, in
// parallel for all splits, while the first adb call is on its way; a split the cache answers has its
// hash dropped.
package rules_flutter.android;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.attribute.FileTime;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.atomic.AtomicBoolean;

public final class Install {
  /** An error the user is told about; `main` prints it and exits 1. */
  static final class Fail extends RuntimeException {
    Fail(String message) {
      super(message);
    }
  }

  /** How long a file must have been quiet before its digest may be remembered (a test shortens it). */
  static long quietNanos = 2_000_000_000L;

  private static final String SEP = "@@rdf-install-state@@";

  /** What the file system says about a file; two equal values mean the same bytes unless the file is racy. */
  static final class Stat {
    final String path;
    final long size;
    final long mtimeNs;
    final long ctimeNs;
    final String key;

    Stat(String path, long size, long mtimeNs, long ctimeNs, String key) {
      this.path = path;
      this.size = size;
      this.mtimeNs = mtimeNs;
      this.ctimeNs = ctimeNs;
      this.key = key;
    }

    @Override
    public boolean equals(Object o) {
      return o instanceof Stat && line().equals(((Stat) o).line());
    }

    @Override
    public int hashCode() {
      return line().hashCode();
    }

    /** The stat of `p`, or null when this platform cannot say enough (then the file is always hashed). */
    static Stat of(Path p) throws IOException {
      try {
        Path real = p.toRealPath();
        Object fileKey = Files.readAttributes(real, java.nio.file.attribute.BasicFileAttributes.class).fileKey();
        Object ino = Files.getAttribute(real, "unix:ino");
        Object dev = Files.getAttribute(real, "unix:dev");
        FileTime ctime = (FileTime) Files.getAttribute(real, "unix:ctime");
        FileTime mtime = Files.getLastModifiedTime(real);
        String path = real.toString();
        if (fileKey == null || path.indexOf('\n') >= 0 || path.indexOf('\r') >= 0) return null;
        return new Stat(path, Files.size(real), nanos(mtime), nanos(ctime), dev + ":" + ino);
      } catch (UnsupportedOperationException | IllegalArgumentException e) {
        return null;
      }
    }

    private static long nanos(FileTime t) {
      java.time.Instant i = t.toInstant();
      return i.getEpochSecond() * 1_000_000_000L + i.getNano();
    }

    /** Whether a digest taken from this stat, `now` being the wall clock (ns) of the stat, may be remembered. */
    boolean quiet(long nowNs) {
      return nowNs - Math.max(mtimeNs, ctimeNs) > quietNanos;
    }

    String line() {
      return size + " " + mtimeNs + " " + ctimeNs + " " + key + " " + path;
    }

    static Stat parse(String text) {
      String[] f = text.split(" ", 5);
      if (f.length != 5) return null;
      try {
        return new Stat(f[4], Long.parseLong(f[0]), Long.parseLong(f[1]), Long.parseLong(f[2]), f[3]);
      } catch (NumberFormatException e) {
        return null;
      }
    }
  }

  /** The digest of a host file, with the stat it was taken from. */
  static final class Remembered {
    final String sha;
    final Stat stat;

    Remembered(String sha, Stat stat) {
      this.sha = sha;
      this.stat = stat;
    }

    @Override
    public boolean equals(Object o) {
      return o instanceof Remembered && sha.equals(((Remembered) o).sha) && stat.equals(((Remembered) o).stat);
    }

    @Override
    public int hashCode() {
      return sha.hashCode() ^ stat.hashCode();
    }
  }

  /** The state file's text: one `name sha` line per installed split. */
  static String render(Map<String, String> now) {
    StringBuilder sb = new StringBuilder();
    for (Map.Entry<String, String> s : now.entrySet()) sb.append(s.getKey()).append(' ').append(s.getValue()).append('\n');
    return sb.toString();
  }

  /** The remembered-files file's text: `name sha size mtime ctime key path` per split. */
  static String renderFiles(Map<String, Remembered> files) {
    StringBuilder sb = new StringBuilder();
    for (Map.Entry<String, Remembered> s : files.entrySet()) {
      sb.append(s.getKey()).append(' ').append(s.getValue().sha).append(' ').append(s.getValue().stat.line()).append('\n');
    }
    return sb.toString();
  }

  static Map<String, String> parseInstalled(String text) {
    Map<String, String> installed = new LinkedHashMap<>();
    for (String line : text.split("\\R")) {
      String[] kv = line.trim().split(" ", 2);
      if (kv.length == 2) installed.put(kv[0], kv[1]);
    }
    return installed;
  }

  static Map<String, Remembered> parseFiles(String text) {
    Map<String, Remembered> files = new LinkedHashMap<>();
    for (String line : text.split("\\R")) {
      String[] f = line.split(" ", 3);
      Stat st = f.length == 3 ? Stat.parse(f[2]) : null;
      if (st != null) files.put(f[0], new Remembered(f[1], st));
    }
    return files;
  }

  /** The sha256 of `p`; stops with null as soon as `cancel` is set. */
  static String sha256(Path p, AtomicBoolean cancel) throws IOException {
    MessageDigest md;
    try {
      md = MessageDigest.getInstance("SHA-256");
    } catch (java.security.NoSuchAlgorithmException e) {
      throw new Fail("this JVM has no SHA-256: " + e.getMessage());
    }
    try (InputStream in = Files.newInputStream(p)) {
      byte[] buf = new byte[1 << 20];
      for (int n; (n = in.read(buf)) > 0;) {
        if (cancel.get()) return null;
        md.update(buf, 0, n);
      }
    }
    return HexFormat.of().formatHex(md.digest());
  }

  /** One split's digest: from the remembered one when the file is as it was, else from hashing. */
  private static final class Digest {
    final Path path;
    final Stat before;
    final long statNs;
    final AtomicBoolean cancel = new AtomicBoolean();
    final CompletableFuture<String> hash;
    boolean hashed;

    Digest(Path path) throws IOException {
      this.path = path;
      this.statNs = nowNs();
      this.before = Stat.of(path);
      this.hash = CompletableFuture.supplyAsync(() -> {
        try {
          return sha256(path, cancel);
        } catch (IOException e) {
          throw new java.io.UncheckedIOException("cannot read " + path, e);
        }
      }, r -> {
        Thread t = new Thread(r, "rdf-install-hash");
        t.setDaemon(true);
        t.start();
      });
    }

    String get(Remembered known) throws IOException {
      if (known != null && before != null && known.stat.equals(before) && known.stat.quiet(statNs)) {
        cancel.set(true);
        return known.sha;
      }
      hashed = true;
      try {
        return hash.get();
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        throw new Fail("interrupted while hashing " + path);
      } catch (ExecutionException e) {
        if (e.getCause() instanceof Fail) throw (Fail) e.getCause();
        throw new Fail("cannot read " + path + ": " + e.getCause().getMessage());
      }
    }

    /** What to remember about this file after `sha` was found: nothing unless the file held still and was quiet. */
    Remembered remember(String sha) throws IOException {
      if (before == null || !before.quiet(statNs)) return null;
      return before.equals(Stat.of(path)) ? new Remembered(sha, before) : null;
    }
  }

  static long nowNs() {
    java.time.Instant i = java.time.Instant.now();
    return i.getEpochSecond() * 1_000_000_000L + i.getNano();
  }

  private final List<String> adb = new ArrayList<>();

  /** Runs adb; returns its output, or null when it failed and `must` is false. */
  private String run(boolean must, String... args) throws Exception {
    List<String> cmd = new ArrayList<>(adb);
    cmd.addAll(List.of(args));
    Process p = new ProcessBuilder(cmd).redirectErrorStream(true).start();
    ByteArrayOutputStream out = new ByteArrayOutputStream();
    p.getInputStream().transferTo(out);
    int rc = p.waitFor();
    String text = out.toString(StandardCharsets.UTF_8);
    if (rc != 0) {
      if (must) throw new Fail(String.join(" ", cmd) + " failed:\n" + text);
      return null;
    }
    return text;
  }

  static String quote(String s) {
    return "'" + s.replace("'", "'\\''") + "'";
  }

  /** One adb call: the installed digests (empty when the app is gone) and the remembered files. */
  private Map<String, Remembered> readDevice(String pkg, String state, String fpFile, Map<String, String> installedOut) throws Exception {
    String out = run(false, "shell", "pm path " + quote(pkg) + "; echo " + SEP + "; cat " + quote(state) + " 2>/dev/null; echo " + SEP + "; cat " + quote(fpFile) + " 2>/dev/null; true");
    if (out == null) return new LinkedHashMap<>();
    String[] part = out.split(SEP, -1);
    if (part.length != 3) return new LinkedHashMap<>();
    if (part[0].contains("package:")) installedOut.putAll(parseInstalled(part[1]));
    return parseFiles(part[2]);
  }

  public static void main(String[] args) throws Exception {
    try {
      new Install().execute(args, System.getenv(), System.out);
    } catch (Fail f) {
      System.err.println("install: " + f.getMessage());
      System.exit(1);
    }
  }

  void execute(String[] args, Map<String, String> env, PrintStream log) throws Exception {
    String pkg = null;
    boolean launch = true;
    Map<String, Path> splits = new LinkedHashMap<>();
    String serial = env.get("ANDROID_SERIAL");
    for (int i = 0; i < args.length; i++) {
      switch (args[i]) {
        case "--package": pkg = args[++i]; break;
        case "--split": {
          String[] kv = args[++i].split("=", 2);
          splits.put(kv[0], Paths.get(kv[1]));
          break;
        }
        case "-s": case "--device": serial = args[++i]; break;
        case "--no-launch": launch = false; break;
        default: throw new Fail("unknown argument " + args[i] + " (known: -s <device>, --no-launch)");
      }
    }
    if (pkg == null) throw new Fail("no --package");
    String home = env.get("ANDROID_HOME") != null ? env.get("ANDROID_HOME") : env.get("ANDROID_SDK_ROOT");
    Path sdkAdb = home == null ? null : Paths.get(home, "platform-tools", System.getProperty("os.name").toLowerCase().contains("windows") ? "adb.exe" : "adb");
    adb.add(sdkAdb != null && Files.isExecutable(sdkAdb) ? sdkAdb.toString() : "adb");
    if (serial != null) adb.addAll(List.of("-s", serial));

    long tHash = System.nanoTime();
    Map<String, Digest> digests = new LinkedHashMap<>();
    for (Map.Entry<String, Path> s : splits.entrySet()) digests.put(s.getKey(), new Digest(s.getValue()));
    String stateFile = "/data/local/tmp/rdf-install-" + pkg + ".txt";
    String fpFile = stateFile.replace(".txt", ".fp");
    Map<String, String> had = new LinkedHashMap<>();
    Map<String, Remembered> remembered = readDevice(pkg, stateFile, fpFile, had);

    Map<String, String> now = new LinkedHashMap<>();
    Map<String, Remembered> files = new LinkedHashMap<>();
    int hashedCount = 0;
    for (Map.Entry<String, Digest> d : digests.entrySet()) {
      Remembered known = remembered.get(d.getKey());
      String sha = d.getValue().get(known);
      now.put(d.getKey(), sha);
      if (d.getValue().hashed) hashedCount++;
      Remembered r = d.getValue().remember(sha);
      if (r != null) files.put(d.getKey(), r);
    }
    double hashSecs = (System.nanoTime() - tHash) / 1e9;
    List<String> changed = new ArrayList<>();
    for (Map.Entry<String, String> s : now.entrySet()) {
      if (!s.getValue().equals(had.get(s.getKey()))) changed.add(s.getKey());
    }
    long t0 = System.nanoTime();
    boolean all = had.isEmpty() || !had.keySet().equals(now.keySet()) || changed.contains("base");
    boolean writeFiles = !files.equals(remembered);
    if (changed.isEmpty()) {
      log.printf("install: %s is up to date on the device (%d of %d splits hashed, %.2f s)%n", pkg, hashedCount, now.size(), hashSecs);
    } else {
      List<String> cmd = new ArrayList<>(List.of("install-multiple", "-r", "-t", "-d"));
      if (!all) cmd.addAll(List.of("-p", pkg));
      for (String name : all ? new ArrayList<>(now.keySet()) : changed) cmd.add(splits.get(name).toString());
      run(true, cmd.toArray(new String[0]));
    }
    // One adb call writes the state (only after the install succeeded) and starts the app.
    StringBuilder sh = new StringBuilder();
    if (!changed.isEmpty()) sh.append("printf %s ").append(quote(render(now))).append(" > ").append(quote(stateFile)).append("; ");
    if (writeFiles) sh.append("printf %s ").append(quote(renderFiles(files))).append(" > ").append(quote(fpFile)).append("; ");
    if (launch) {
      sh.append("am force-stop ").append(quote(pkg)).append("; monkey -p ").append(quote(pkg)).append(" -c android.intent.category.LAUNCHER 1");
    }
    if (sh.length() > 0) run(true, "shell", sh.toString());
    if (!changed.isEmpty()) {
      log.printf("install: %s: %s in %.2f s (%d of %d splits hashed, %.2f s)%n", pkg, all ? "all " + now.size() + " splits" : String.join(", ", changed), (System.nanoTime() - t0) / 1e9, hashedCount, now.size(), hashSecs);
    }
  }
}
