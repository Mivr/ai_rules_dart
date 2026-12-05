// The escape hatch: one plugin project built by Gradle itself.
//
// `gradle-aar --android <dir> --project :name --variant debug --init <script> --classes out.jar
//  --manifest out.xml --rtxt out.txt --res <dir> --assets <dir> [--jni <abi>=<dir>]...`
//
// Runs the app's Gradle wrapper for that project's AAR and unpacks it into the declared outputs. It is
// what the model cannot express (a Gradle plugin that generates code, say) that makes a project take
// this path; everything else about the project (its classpath, its place in the app) still comes from
// the pin. Gradle runs with `--offline`: what it needs was resolved when the model was pinned.
//
// What AGP packs into an AAR beyond classes.jar is kept as the app would get it from the AAR:
//  - `libs/*.jar` go into classes.jar (one program, dexed with it), the first jar to define an entry
//    winning, manifests and signatures dropped, the files of `META-INF/services` joined;
//  - `jni/<abi>/*.so` go to the directory given for that ABI by `--jni` (an ABI of the AAR that the
//    app does not ship is left out); the app packages them as `lib/<abi>/*.so`.
//
// Gradle runs one at a time on a machine (an exclusive lock on a file of the Gradle user home) and
// without a daemon: runs that overlap fight for the user home's journal cache, and a daemon that
// idles out while a client waits for that lock leaves the client timing out. Its client JVM prefers
// IPv4, as the action's sanitised environment may reach it with `localhost` resolving to IPv6 first,
// which the daemon it started does not listen on.
package rules_flutter.android;

import java.io.IOException;
import java.io.InputStream;
import java.io.PrintStream;
import java.io.ByteArrayOutputStream;
import java.nio.channels.FileChannel;
import java.nio.channels.FileLock;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.nio.file.StandardCopyOption;
import java.nio.file.StandardOpenOption;
import java.time.LocalDateTime;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Enumeration;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

final class GradleAar {
  private static final Object IN_PROCESS = new Object();
  private static final String IPV4 = "-Djava.net.preferIPv4Stack=true";

  static int run(List<String> args, PrintStream err) throws Exception {
    return run(args, err, System.getenv());
  }

  static int run(List<String> args, PrintStream err, Map<String, String> env) throws Exception {
    ToolArgs a = new ToolArgs(args, List.of());
    Path android = Paths.get(a.one("--android")).toRealPath();
    boolean windows = System.getProperty("os.name").toLowerCase().contains("windows");
    Path gradlew = android.resolve(windows ? "gradlew.bat" : "gradlew");
    if (!Files.isRegularFile(gradlew) || !Files.isRegularFile(android.resolve("local.properties"))) {
      err.println("Gradle builds project " + a.one("--project") + " (gradle_fallback), and " + android
          + " is not ready for it: run `flutter pub get` there, and the pin target once (it puts the Gradle wrapper in place)");
      return 1;
    }
    Map<String, Path> jni = new LinkedHashMap<>();
    for (String spec : a.all("--jni")) {
      int eq = spec.indexOf('=');
      if (eq <= 0) throw new IllegalArgumentException("--jni wants <abi>=<dir>, got " + spec);
      Path dir = Paths.get(spec.substring(eq + 1));
      Files.createDirectories(dir);
      jni.put(spec.substring(0, eq), dir);
    }
    Path aar = Paths.get(a.one("--classes")).toAbsolutePath().resolveSibling("fallback.aar");
    Files.deleteIfExists(aar);
    List<String> cmd = new ArrayList<>(List.of(
        gradlew.toString(), "-q", "--offline", "--no-daemon", "-I", Paths.get(a.one("--init")).toAbsolutePath().toString(),
        "rdfFallbackAar", "--no-configuration-cache",
        "-Prdf.fallback.project=" + a.one("--project"), "-Prdf.fallback.variant=" + a.one("--variant"),
        "-Prdf.fallback.out=" + aar));
    Map<String, String> childEnv = new LinkedHashMap<>(env);
    childEnv.put("GRADLE_OPTS", gradleOpts(env.get("GRADLE_OPTS")));
    StringBuilder output = new StringBuilder();
    int rc = runExclusive(cmd, android, childEnv, gradleHome(env), output);
    if (rc != 0 || !Files.isRegularFile(aar)) {
      err.print(output);
      err.println("Gradle failed to build project " + a.one("--project") + " (gradle_fallback)");
      return 1;
    }
    Path res = Paths.get(a.one("--res"));
    Path assets = Paths.get(a.one("--assets"));
    Files.createDirectories(res);
    Files.createDirectories(assets);
    Path classesJar = Paths.get(a.one("--classes"));
    List<String> bundled = new ArrayList<>();
    boolean classes = false;
    boolean rtxt = false;
    try (ZipFile z = new ZipFile(aar.toFile())) {
      for (Enumeration<? extends ZipEntry> e = z.entries(); e.hasMoreElements();) {
        ZipEntry entry = e.nextElement();
        String n = entry.getName();
        if (entry.isDirectory()) continue;
        Path to = null;
        if (n.equals("classes.jar")) {
          to = classesJar;
          classes = true;
        } else if (n.equals("AndroidManifest.xml")) {
          to = Paths.get(a.one("--manifest"));
        } else if (n.equals("R.txt")) {
          to = Paths.get(a.one("--rtxt"));
          rtxt = true;
        } else if (n.startsWith("res/")) {
          to = res.resolve(n.substring(4));
        } else if (n.startsWith("assets/")) {
          to = assets.resolve(n.substring(7));
        } else if (n.startsWith("libs/") && n.endsWith(".jar")) {
          bundled.add(n);
        } else if (n.startsWith("jni/")) {
          to = jniTarget(n, jni);
          if (to == null && !isAbiFile(n)) {
            err.println("project " + a.one("--project") + " (gradle_fallback): its AAR holds " + n
                + ", which is not jni/<abi>/<file>, so it cannot be packaged as lib/<abi>/<file>");
            return 1;
          }
        }
        if (to == null) continue;
        if (to.getParent() != null) Files.createDirectories(to.getParent());
        try (InputStream in = z.getInputStream(entry)) {
          Files.copy(in, to, StandardCopyOption.REPLACE_EXISTING);
        }
      }
      if (!classes) writeEmptyJar(classesJar);
      if (!bundled.isEmpty()) {
        Collections.sort(bundled);
        mergeJars(classesJar, z, bundled, aar.resolveSibling("bundled.jar"));
      }
    }
    if (!rtxt) Files.writeString(Paths.get(a.one("--rtxt")), "");
    Files.delete(aar);
    return 0;
  }

  /** `GRADLE_OPTS` for the client JVM: the caller's, and IPv4 unless the caller chose a stack. */
  static String gradleOpts(String given) {
    if (given == null || given.isBlank()) return IPV4;
    return given.contains("java.net.preferIPv") ? given : given + " " + IPV4;
  }

  /** The Gradle user home, where the machine-wide lock is: where Gradle puts the caches it would fight over. */
  static Path gradleHome(Map<String, String> env) {
    String home = env.get("GRADLE_USER_HOME");
    if (home != null && !home.isBlank()) return Paths.get(home);
    return Paths.get(System.getProperty("user.home"), ".gradle");
  }

  private static int runExclusive(List<String> cmd, Path dir, Map<String, String> env, Path home, StringBuilder output)
      throws IOException, InterruptedException {
    Files.createDirectories(home);
    // One lock per process too: a file lock held by this JVM cannot be taken again by it.
    synchronized (IN_PROCESS) {
      try (FileChannel channel = FileChannel.open(home.resolve("rdf-gradle-aar.lock"), StandardOpenOption.CREATE, StandardOpenOption.WRITE);
          FileLock lock = channel.lock()) {
        ProcessBuilder pb = new ProcessBuilder(cmd).directory(dir.toFile()).redirectErrorStream(true);
        pb.environment().clear();
        pb.environment().putAll(env);
        Process p = pb.start();
        output.append(new String(p.getInputStream().readAllBytes(), StandardCharsets.UTF_8));
        return p.waitFor();
      }
    }
  }

  /** Where `jni/<abi>/<file>` goes, or null: an ABI the app does not ship, or not such an entry. */
  private static Path jniTarget(String n, Map<String, Path> jni) {
    if (!isAbiFile(n)) return null;
    String[] parts = n.split("/");
    Path dir = jni.get(parts[1]);
    return dir == null ? null : dir.resolve(parts[2]);
  }

  private static boolean isAbiFile(String n) {
    String[] parts = n.split("/");
    return parts.length == 3 && !parts[1].isEmpty() && !parts[2].isEmpty();
  }

  private static void writeEmptyJar(Path jar) throws IOException {
    if (jar.getParent() != null) Files.createDirectories(jar.getParent());
    // A project without code: an empty jar.
    try (ZipOutputStream out = new ZipOutputStream(Files.newOutputStream(jar))) {
      out.finish();
    }
  }

  private static boolean dropped(String n) {
    if (n.equals("META-INF/MANIFEST.MF") || n.equals("META-INF/INDEX.LIST")) return true;
    return n.startsWith("META-INF/") && n.indexOf('/', 9) < 0
        && (n.endsWith(".SF") || n.endsWith(".RSA") || n.endsWith(".DSA") || n.endsWith(".EC"));
  }

  /**
   * Merges the AAR's bundled jars into `classes`, in place. The first jar to have an entry wins a
   * duplicate (classes.jar first, then the bundled jars by name); the lists of `META-INF/services` are
   * joined; manifests and signatures are dropped (a merged jar is not a signed one). Entry times are
   * fixed, so the output depends only on the content.
   */
  static void mergeJars(Path classes, ZipFile aar, List<String> bundled, Path scratch) throws IOException {
    List<Path> all = new ArrayList<>();
    all.add(classes);
    for (int i = 0; i < bundled.size(); i++) {
      Path jar = scratch.resolveSibling(i + "-" + scratch.getFileName());
      try (InputStream in = aar.getInputStream(aar.getEntry(bundled.get(i)))) {
        Files.copy(in, jar, StandardCopyOption.REPLACE_EXISTING);
      }
      all.add(jar);
    }
    mergeJars(classes, all);
    for (Path jar : all.subList(1, all.size())) Files.deleteIfExists(jar);
  }

  static void mergeJars(Path classes, List<Path> jars) throws IOException {
    Path merged = classes.resolveSibling(classes.getFileName() + ".merged");
    Set<String> seen = new HashSet<>();
    Map<String, ByteArrayOutputStream> services = new TreeMap<>();
    try (ZipOutputStream out = new ZipOutputStream(Files.newOutputStream(merged))) {
      for (Path jar : jars) {
        try (ZipFile z = new ZipFile(jar.toFile())) {
          for (Enumeration<? extends ZipEntry> e = z.entries(); e.hasMoreElements();) {
            ZipEntry entry = e.nextElement();
            String n = entry.getName();
            if (entry.isDirectory() || dropped(n)) continue;
            if (n.startsWith("META-INF/services/")) {
              ByteArrayOutputStream list = services.computeIfAbsent(n, k -> new ByteArrayOutputStream());
              try (InputStream in = z.getInputStream(entry)) {
                list.write(in.readAllBytes());
              }
              if (list.size() > 0 && list.toByteArray()[list.size() - 1] != '\n') list.write('\n');
              continue;
            }
            if (!seen.add(n)) continue;
            putEntry(out, n);
            try (InputStream in = z.getInputStream(entry)) {
              in.transferTo(out);
            }
            out.closeEntry();
          }
        }
      }
      for (Map.Entry<String, ByteArrayOutputStream> s : services.entrySet()) {
        putEntry(out, s.getKey());
        out.write(s.getValue().toByteArray());
        out.closeEntry();
      }
    }
    Files.move(merged, classes, StandardCopyOption.REPLACE_EXISTING);
  }

  private static void putEntry(ZipOutputStream out, String name) throws IOException {
    ZipEntry entry = new ZipEntry(name);
    // Local time, so the entry is the same in every time zone.
    entry.setTimeLocal(LocalDateTime.of(1980, 1, 1, 0, 0, 0));
    out.putNextEntry(entry);
  }
}
