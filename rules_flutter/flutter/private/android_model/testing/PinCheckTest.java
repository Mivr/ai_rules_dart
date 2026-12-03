// The stale-pin check (see PinCheck.java), checked on any host: which differences between the pin and
// the build's plugin list fail the build, and whether the message says what fixes them.
package rules_flutter.android;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.List;

public final class PinCheckTest {
  private static final String PIN = "bazel run //:android_pin";
  private static int failures = 0;
  private static Path dir;
  private static int runs = 0;

  private static final class Result {
    final int code;
    final String err;
    final boolean stamped;

    Result(int code, String err, boolean stamped) {
      this.code = code;
      this.err = err;
      this.stamped = stamped;
    }
  }

  private static Result check(List<String> pinned, List<String> list, List<String> inputs) throws Exception {
    return check(pinned, null, list, inputs);
  }

  /** `pinPackages`: the pin's `lock_packages`, or null for a pin written before it recorded them. */
  private static Result check(List<String> pinned, List<String> pinPackages, List<String> list, List<String> inputs)
      throws Exception {
    Path run = Files.createDirectories(dir.resolve("run" + runs++));
    Path out = run.resolve("stamp");
    List<String> args = new ArrayList<>(List.of("--out", out.toString(), "--pin", PIN, "--model", "//:android_model.json"));
    for (String input : inputs) args.addAll(List.of("--input", input));
    if (list != null) {
      Path file = run.resolve("app.android_plugins");
      Files.write(file, list);
      args.addAll(List.of("--plugin-list", file.toString()));
      for (String p : pinned) args.addAll(List.of("--plugin", p));
      if (pinPackages != null) {
        args.add("--pin-records-packages");
        for (String p : pinPackages) args.addAll(List.of("--pin-package", p));
      }
    }
    ByteArrayOutputStream buf = new ByteArrayOutputStream();
    int code = PinCheck.run(args, new PrintStream(buf, true, StandardCharsets.UTF_8));
    return new Result(code, buf.toString(StandardCharsets.UTF_8), Files.isRegularFile(out));
  }

  private static Result check(List<String> pinned, List<String> list) throws Exception {
    return check(pinned, list, List.of());
  }

  private static void expect(String name, boolean ok, String detail) {
    if (!ok) {
      System.err.println("FAIL: " + name + "\n" + detail);
      failures++;
    }
  }

  private static void passes(String name, Result r) {
    expect(name, r.code == 0 && r.stamped && r.err.isEmpty(), "exit " + r.code + ", stderr:\n" + r.err);
  }

  private static void fails(String name, Result r, String... lines) {
    boolean ok = r.code == 1 && !r.stamped;
    for (String line : lines) ok &= r.err.contains(line);
    expect(name, ok, "exit " + r.code + ", wanted every one of " + List.of(lines) + " in stderr:\n" + r.err);
  }

  private static String sha256(byte[] bytes) throws Exception {
    return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes));
  }

  public static void main(String[] args) throws Exception {
    String tmp = System.getenv("TEST_TMPDIR");
    dir = tmp != null ? Files.createTempDirectory(Path.of(tmp), "pincheck") : Files.createTempDirectory("pincheck");

    List<String> pin = List.of("camera_android 0.10.9", "url_launcher_android 6.3.35");
    List<String> lock = List.of(
        "complete",
        "camera_android 0.10.9",
        "url_launcher_android 6.3.35",
        "=camera_android 0.10.9",
        "=meta 1.15.0",
        "=url_launcher_android 6.3.35");
    passes("the build's plugins are the pin's", check(pin, lock));

    // A Gradle file the pin was computed from, unchanged, changed and gone.
    Path gradle = dir.resolve("build.gradle.kts");
    Files.writeString(gradle, "plugins {}\n");
    String sum = sha256(Files.readAllBytes(gradle));
    passes("an unchanged input", check(pin, lock, List.of("android/app/build.gradle.kts=" + sum + "=" + gradle)));
    fails(
        "a changed input",
        check(pin, lock, List.of("android/app/build.gradle.kts=" + "0".repeat(64) + "=" + gradle)),
        "is stale: it was written by Gradle for other contents of",
        "  android/app/build.gradle.kts",
        "Pin again and commit the result:",
        "  " + PIN);
    fails("a removed input", check(pin, lock, List.of("android/settings.gradle.kts=" + sum + "=")), "  android/settings.gradle.kts (removed)");

    // The plugins of the lock against the pin's.
    fails(
        "a plugin at another version",
        check(pin, List.of("complete", "camera_android 0.10.9", "url_launcher_android 6.3.36", "=camera_android 0.10.9", "=url_launcher_android 6.3.36")),
        "pubspec.lock has other plugins with an Android side",
        "  url_launcher_android 6.3.36 (the pin has 6.3.35)",
        "  " + PIN);
    fails(
        "a plugin the pin does not have",
        check(pin, List.of("complete", "camera_android 0.10.9", "path_provider_android 2.2.0", "url_launcher_android 6.3.35")),
        "  path_provider_android 2.2.0 (not in the pin)");
    fails(
        "a plugin the lock no longer has",
        check(pin, List.of("complete", "camera_android 0.10.9", "=camera_android 0.10.9", "=meta 1.15.0")),
        "  url_launcher_android 6.3.35 (in the pin, no longer in pubspec.lock)",
        "Pin again and commit the result:");
    passes("a plugin of a package the list does not cover", check(pin, List.of("complete", "camera_android 0.10.9", "~url_launcher_android")));
    passes("a pinned plugin a partial list leaves out", check(pin, List.of("partial", "camera_android ")));
    passes("a package whose target states no version", check(List.of("local_plugin "), List.of("complete", "local_plugin ", "=local_plugin ")));

    // The lock holds the plugin at the pinned version, but its Bazel target declares no Android side
    // (an overlay that leaves it out): pinning again cannot drop what Gradle reads from the pubspec,
    // so the message says what can.
    Result unseen = check(pin, List.of("complete", "camera_android 0.10.9", "=camera_android 0.10.9", "=url_launcher_android 6.3.35"));
    fails(
        "a plugin whose target declares no Android side",
        unseen,
        "has plugins with an Android side whose Bazel targets declare none:",
        "  url_launcher_android 6.3.35",
        "give its flutter_plugin the pubspec's `android` platform");
    expect("that plugin is not called stale", !unseen.err.contains("is stale"), unseen.err);
    fails(
        "a plugin whose target declares no Android side, at another version",
        check(pin, List.of("complete", "camera_android 0.10.9", "=camera_android 0.10.9", "=url_launcher_android 6.3.36")),
        "  url_launcher_android 6.3.36 (the pin has 6.3.35)");

    // The reverse: a Bazel target declares an Android side (an overlay adds one) that Gradle did not
    // see. With the lock's packages in the pin, the check tells it from a pin that predates the plugin.
    List<String> pinPackages = List.of("camera_android 0.10.9", "meta 1.15.0", "sqlite3 2.4.0", "url_launcher_android 6.3.35");
    List<String> overlaid = List.of(
        "complete",
        "camera_android 0.10.9",
        "sqlite3 2.4.0",
        "url_launcher_android 6.3.35",
        "=camera_android 0.10.9",
        "=meta 1.15.0",
        "=sqlite3 2.4.0",
        "=url_launcher_android 6.3.35");
    Result adds = check(pin, pinPackages, overlaid, List.of());
    fails(
        "an overlay that adds an Android side Gradle did not see",
        adds,
        "has no Android side for plugins whose Bazel targets declare one:",
        "  sqlite3 2.4.0",
        "take `android` out of its",
        "  " + PIN);
    expect("that plugin is not called stale", !adds.err.contains("is stale") && !adds.err.contains("not in the pin"), adds.err);
    fails(
        "a plugin at a version the pin did not see",
        check(pin, pinPackages, List.of("complete", "camera_android 0.10.9", "sqlite3 2.5.0", "url_launcher_android 6.3.35", "=sqlite3 2.5.0"), List.of()),
        "  sqlite3 2.5.0 (not in the pin)",
        "Pin again and commit the result:");
    fails(
        "a plugin whose package the pin did not see",
        check(pin, pinPackages, List.of("complete", "camera_android 0.10.9", "path_provider_android 2.2.0", "url_launcher_android 6.3.35"), List.of()),
        "  path_provider_android 2.2.0 (not in the pin)");
    fails(
        "a pin written before it recorded the lock's packages",
        check(pin, null, overlaid, List.of()),
        "  sqlite3 2.4.0 (not in the pin)",
        "Pin again and commit the result:");
    passes("the build's plugins are the pin's, with the lock's packages recorded", check(pin, pinPackages, lock, List.of()));

    passes("an app that names no lock", check(pin, null));
    if (failures > 0) System.exit(1);
    System.out.println("ok");
  }
}
