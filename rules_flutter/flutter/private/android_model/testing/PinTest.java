// What `android_pin --check` compares (see Pin.java), checked on any host: the pin file without the
// lock's packages, so a change to a package that is Dart only, or a pin written before the list
// existed, needs no new pin.
package rules_flutter.android;

public final class PinTest {
  private static int failures = 0;

  private static void expect(String name, boolean ok) {
    if (!ok) {
      System.err.println("FAIL: " + name);
      failures++;
    }
  }

  private static String pin(String lockPackages) {
    return "{\n"
        + "    \"android_plugins\": [\n        \"camera_android 0.10.9\"\n    ],\n"
        + "    \"inputs\": {\n        \"android/build.gradle.kts\": \"00\"\n    },\n"
        + (lockPackages == null ? "" : "    \"lock_packages\": [" + lockPackages + "],\n")
        + "    \"schema\": 4\n"
        + "}\n";
  }

  /** `init_scripts` of the pin target: each is a `-I <absolute path>` for Gradle, in order; a missing file fails. */
  private static void extraInits() {
    try {
      java.nio.file.Path dir = java.nio.file.Files.createTempDirectory("pin_test");
      java.nio.file.Path a = java.nio.file.Files.writeString(dir.resolve("a.init.gradle"), "// a\n");
      java.nio.file.Path b = java.nio.file.Files.writeString(dir.resolve("b.init.gradle"), "// b\n");
      expect("no scripts, no arguments", Pin.extraInitArgs(java.util.List.of()).isEmpty());
      expect(
          "each script is -I and its absolute path, in order",
          Pin.extraInitArgs(java.util.List.of(a.toString(), b.toString()))
              .equals(java.util.List.of("-I", a.toString(), "-I", b.toString())));
      try {
        Pin.extraInitArgs(java.util.List.of(dir.resolve("missing.init.gradle").toString()));
        expect("a missing script fails", false);
      } catch (IllegalArgumentException e) {
        expect("a missing script is named", e.getMessage().contains("missing.init.gradle is not a file"));
      }
    } catch (java.io.IOException e) {
      throw new java.io.UncheckedIOException(e);
    }
  }

  public static void main(String[] args) {
    String legacy = pin(null);
    String now = pin("\n        \"camera_android 0.10.9\",\n        \"meta 1.15.0\"\n    ");
    String bumped = pin("\n        \"camera_android 0.10.9\",\n        \"meta 1.16.0\"\n    ");
    String empty = pin("\n\n    ");
    expect("the list is left out", Pin.withoutLockPackages(now).equals(legacy));
    expect("a Dart-only change compares equal", Pin.withoutLockPackages(bumped).equals(Pin.withoutLockPackages(now)));
    expect("an empty list is left out", Pin.withoutLockPackages(empty).equals(legacy));
    expect("a pin without the list is unchanged", Pin.withoutLockPackages(legacy).equals(legacy));
    String last = "{\n    \"android_plugins\": [\n\n    ],\n    \"lock_packages\": [\n        \"meta 1.15.0\"\n    ]\n}\n";
    expect("the list as the last key is left out", Pin.withoutLockPackages(last).equals("{\n    \"android_plugins\": [\n\n    ]\n}\n"));
    expect(
        "other keys still differ",
        !Pin.withoutLockPackages(now).equals(Pin.withoutLockPackages(now.replace("\"00\"", "\"01\""))));
    extraInits();
    if (failures > 0) System.exit(1);
    System.out.println("ok");
  }
}
