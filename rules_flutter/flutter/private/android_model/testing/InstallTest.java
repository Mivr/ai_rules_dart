// `bazel run //:app_install` (Install.java) against a fake `adb`, checked on every host with a Unix shell:
// what is sent, and above all that a split whose bytes changed is sent again whatever the remembered
// digests say (same size and a new mtime, the old mtime and new bytes, a file renamed over it, a damaged
// or foreign state line, an app the device lost).
package rules_flutter.android;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.attribute.FileTime;
import java.util.List;
import java.util.Map;

public final class InstallTest {
  private static int failures = 0;
  private static Path dir;
  private static Path sdk;
  private static Path fake;

  private static void check(String what, boolean ok) {
    if (!ok) {
      System.err.println("FAIL: " + what);
      failures++;
    }
  }

  private static void write(Path p, String text) throws Exception {
    Files.writeString(p, text);
  }

  private static String log() throws Exception {
    Path l = fake.resolve("log");
    return Files.exists(l) ? Files.readString(l) : "";
  }

  private static void setUpFake() throws Exception {
    fake = dir.resolve("device");
    sdk = dir.resolve("sdk");
    Files.createDirectories(fake.resolve("bin"));
    Files.createDirectories(fake.resolve("tmp"));
    Files.createDirectories(sdk.resolve("platform-tools"));
    String f = fake.toString();
    Path adb = sdk.resolve("platform-tools/adb");
    write(adb, "#!/bin/sh\n[ \"$1\" = -s ] && shift 2\ncmd=$1; shift\ncase \"$cmd\" in\n"
        + "  shell) c=$(printf '%s' \"$1\" | sed \"s#/data/local/tmp#" + f + "/tmp#g\"); PATH=\"" + f + "/bin:$PATH\" sh -c \"$c\" ;;\n"
        + "  install-multiple) echo \"install-multiple $*\" >> " + f + "/log; touch " + f + "/installed ;;\n"
        + "  *) echo \"unexpected adb $cmd\" >&2; exit 2 ;;\nesac\n");
    adb.toFile().setExecutable(true);
    write(fake.resolve("bin/pm"), "#!/bin/sh\n[ -e " + f + "/installed ] && echo package:/data/app/x/base.apk || exit 1\n");
    write(fake.resolve("bin/am"), "#!/bin/sh\necho \"am $*\" >> " + f + "/log\n");
    write(fake.resolve("bin/monkey"), "#!/bin/sh\necho \"monkey $*\" >> " + f + "/log\n");
    for (String n : List.of("pm", "am", "monkey")) fake.resolve("bin/" + n).toFile().setExecutable(true);
  }

  /** One run of the tool; returns what it printed. */
  private static String install(boolean launch) throws Exception {
    Files.deleteIfExists(fake.resolve("log"));
    ByteArrayOutputStream buf = new ByteArrayOutputStream();
    List<String> args = new java.util.ArrayList<>(List.of("--package", "dev.t.app", "--split", "base=" + dir.resolve("base.apk"), "--split", "dart=" + dir.resolve("dart.apk"), "--split", "lib=" + dir.resolve("lib.apk")));
    if (!launch) args.add("--no-launch");
    new Install().execute(args.toArray(new String[0]), Map.of("ANDROID_HOME", sdk.toString()), new PrintStream(buf, true, StandardCharsets.UTF_8));
    return buf.toString(StandardCharsets.UTF_8);
  }

  /** The split names that the last run handed to `adb install-multiple`, or "" when it ran none. */
  private static String sent() throws Exception {
    StringBuilder sb = new StringBuilder();
    for (String line : log().split("\n")) {
      if (!line.startsWith("install-multiple")) continue;
      for (String n : List.of("base", "dart", "lib")) if (line.contains("/" + n + ".apk")) sb.append(n).append(' ');
    }
    return sb.toString().trim();
  }

  /** Lets every file settle past the shortened quiet time, so that digests are remembered. */
  private static void settle() throws Exception {
    Thread.sleep(150);
  }

  private static int hashed(String out) {
    java.util.regex.Matcher m = java.util.regex.Pattern.compile("\\((\\d+) of \\d+ splits hashed").matcher(out);
    return m.find() ? Integer.parseInt(m.group(1)) : -1;
  }

  private static void freshSplits() throws Exception {
    write(dir.resolve("base.apk"), "base-bytes-0000");
    write(dir.resolve("dart.apk"), "dart-bytes-0000");
    write(dir.resolve("lib.apk"), "lib-bytes-00000");
  }

  private static void testRoundTrip() throws Exception {
    Install.Stat st = new Install.Stat("/a b/c.apk", 12, 3, 4, "7:9");
    Map<String, Install.Remembered> files = Map.of("dart", new Install.Remembered("abc", st));
    check("installed digests survive a round trip", Install.parseInstalled(Install.render(Map.of("base", "h1"))).equals(Map.of("base", "h1")));
    check("remembered files survive a round trip (path with a space)", Install.parseFiles(Install.renderFiles(files)).equals(files));
    check("damaged remembered lines are dropped", Install.parseFiles("dart abc 12 x 4 7:9 /p\ndart\n\nbase\n").isEmpty());
    check("a quote is escaped for the device shell", Install.quote("a'b").equals("'a'\\''b'"));
  }

  private static void testSequence() throws Exception {
    freshSplits();
    settle();
    String out = install(true);
    check("the first install sends every split", sent().equals("base dart lib"));
    check("the first install hashes every split", hashed(out) == 3);
    check("the app is started", log().contains("monkey -p dev.t.app"));
    String st = Files.readString(fake.resolve("tmp/rdf-install-dev.t.app.txt"));
    check("the state file keeps its old form (name and sha per split), for an older tool", st.lines().count() == 3 && st.lines().allMatch(l -> l.split(" ").length == 2));

    out = install(false);
    check("nothing changed: nothing is sent", sent().isEmpty() && out.contains("up to date"));
    check("nothing changed: nothing is hashed (digests come from the remembered files)", hashed(out) == 0);
    check("no launch asked: the app is not started", !log().contains("monkey"));

    // Same size, different bytes, new mtime.
    write(dir.resolve("dart.apk"), "dart-bytes-1111");
    settle();
    out = install(false);
    check("same size and new mtime: the split is sent again", sent().equals("dart"));
    check("same size and new mtime: only the changed split is hashed", hashed(out) == 1);
    settle();
    install(false);

    // New bytes of the same size under the old mtime: ctime still moves.
    Path lib = dir.resolve("lib.apk");
    FileTime old = Files.getLastModifiedTime(lib);
    write(lib, "lib-bytes-22222");
    Files.setLastModifiedTime(lib, old);
    check("the test restored the mtime", Files.getLastModifiedTime(lib).equals(old));
    settle();
    install(false);
    check("same size and same mtime, new bytes: the split is sent again", sent().equals("lib"));
    settle();
    install(false);

    // A file renamed over the split, with its size and mtime.
    Path dart = dir.resolve("dart.apk");
    FileTime dm = Files.getLastModifiedTime(dart);
    Path other = dir.resolve("other.tmp");
    write(other, "dart-bytes-3333");
    Files.setLastModifiedTime(other, dm);
    Files.move(other, dart, StandardCopyOption.REPLACE_EXISTING);
    settle();
    install(false);
    check("a file moved over the split: it is sent again", sent().equals("dart"));
    settle();
    install(false);

    // Touched but the same bytes: hashed, equal, nothing sent.
    Files.setLastModifiedTime(dart, FileTime.fromMillis(1_000_000_000_000L));
    settle();
    out = install(false);
    check("touched, same bytes: nothing is sent", sent().isEmpty());
    check("touched, same bytes: that split is hashed once", hashed(out) == 1);
    out = install(false);
    check("after that it is remembered again", hashed(out) == 0);

    // A damaged state: remembered digest lines for another file path do not count.
    Path state = fake.resolve("tmp/rdf-install-dev.t.app.fp");
    String text = Files.readString(state).replace(dir.toRealPath().toString(), "/elsewhere");
    Files.writeString(state, text);
    out = install(false);
    check("remembered lines of another path are not used", hashed(out) == 3 && sent().isEmpty());

    // The base split changed: everything is sent.
    write(dir.resolve("base.apk"), "base-bytes-9999");
    settle();
    install(false);
    check("a changed base sends every split", sent().equals("base dart lib"));

    // The device lost the app but kept its state file.
    Files.delete(fake.resolve("installed"));
    settle();
    out = install(false);
    check("an app the device lost is installed again, whatever the state file says", sent().equals("base dart lib"));
  }

  private static void testFreshFileIsNotRemembered() throws Exception {
    freshSplits();
    Files.deleteIfExists(fake.resolve("installed"));
    Files.deleteIfExists(fake.resolve("tmp/rdf-install-dev.t.app.txt"));
    Files.deleteIfExists(fake.resolve("tmp/rdf-install-dev.t.app.fp"));
    Install.quietNanos = 2_000_000_000L;
    install(false);
    String out = install(false);
    check("files written a moment ago are hashed again (the file system clock is coarse)", hashed(out) == 3 && sent().isEmpty());
    Install.quietNanos = 50_000_000L;
  }

  public static void main(String[] args) throws Exception {
    if (System.getProperty("os.name").toLowerCase().contains("windows")) {
      System.out.println("ok (skipped: needs a Unix shell)");
      return;
    }
    dir = Files.createTempDirectory("rdf-install-test");
    Install.quietNanos = 50_000_000L;
    setUpFake();
    testRoundTrip();
    testSequence();
    testFreshFileIsNotRemembered();
    if (failures > 0) System.exit(1);
    System.out.println("ok");
  }
}
