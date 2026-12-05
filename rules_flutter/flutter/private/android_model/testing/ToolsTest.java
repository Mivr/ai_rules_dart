// What the build tools of the Android model do that needs AGP's libraries, checked against the
// libraries of the pin of the workspace this test is built in: `tool_lib` is compiled there, so a
// workspace pinned with Android Gradle plugin 8 shows that the tools compile and run against it
// (the R8 setters and the resource parser of plugin 9 are optional), and one pinned with plugin 9
// that they still use them.
//
//   ToolsTest [--verbose-synthetic-names true|false]
//
// `--verbose-synthetic-names` says whether this pin's R8 has `setEnableVerboseSyntheticNames` (R8 of
// plugin 9 does, plugin 8's does not); the test checks the tools agree.
package rules_flutter.android;

import com.android.ide.common.symbols.SymbolTable;
import com.android.tools.r8.D8Command;
import com.android.utils.StdLogger;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.zip.ZipEntry;
import java.util.zip.ZipFile;
import java.util.zip.ZipOutputStream;

public final class ToolsTest {
  private static final List<String> failures = new ArrayList<>();

  private static void check(boolean ok, String message) {
    if (!ok) failures.add(message);
  }

  /** A builder with the setter, and one without. */
  public static final class WithSetter {
    boolean value;

    public WithSetter setFlag(boolean v) {
      value = v;
      return this;
    }
  }

  public static final class WithoutSetter {}

  public static final class Throwing {
    public Throwing setFlag(boolean v) {
      throw new IllegalArgumentException("refused " + v);
    }
  }

  private static void optionalSetters(String verbose) {
    WithSetter with = new WithSetter();
    check(AndroidTool.optionalSetter(with, "setFlag", true) && with.value, "a setter the builder has is called");
    check(!AndroidTool.optionalSetter(new WithoutSetter(), "setFlag", true), "a setter the builder lacks is skipped");
    try {
      AndroidTool.optionalSetter(new Throwing(), "setFlag", true);
      check(false, "a setter that throws fails the command");
    } catch (IllegalStateException e) {
      check(e.getMessage().contains("setFlag") && e.getMessage().contains("refused"), "the failure names the setter and why: " + e.getMessage());
    }
    // The real thing: R8's builders.
    boolean has = true;
    try {
      D8Command.Builder.class.getMethod("setEnableVerboseSyntheticNames", boolean.class);
    } catch (NoSuchMethodException e) {
      has = false;
    }
    check(AndroidTool.optionalSetter(D8Command.builder(), "setEnableVerboseSyntheticNames", true) == has,
        "setEnableVerboseSyntheticNames is called exactly when this R8 has it (has: " + has + ")");
    if (verbose != null) check(has == Boolean.parseBoolean(verbose), "this pin's R8 " + (has ? "has" : "lacks") + " setEnableVerboseSyntheticNames, expected " + verbose);
  }

  private static void resourceParser(Path tmp) throws Exception {
    Path values = Files.createDirectories(tmp.resolve("parse/res/values"));
    Files.writeString(values.resolve("strings.xml"), "<resources><string name=\"app_name\">x</string></resources>");
    SymbolTable platform = SymbolTable.builder().tablePackage("android").build();
    SymbolTable t = Resources.parseSourceSet(tmp.resolve("parse/res").toFile(), platform, "com.example", new StdLogger(StdLogger.Level.ERROR));
    check(t.getSymbols().values().stream().anyMatch(s -> s.getName().equals("app_name")), "the resource parser finds app_name");
  }

  private static void packagingPatterns() {
    Apk.Patterns p = new Apk.Patterns(List.of("lib/arm64-v8a/libc++_shared.so", "/META-INF/LICENSE", "**/*.kotlin_module", "META-INF/*.version"));
    check(p.matches("lib/arm64-v8a/libc++_shared.so"), "a pattern without the leading slash matches");
    check(p.matches("META-INF/LICENSE"), "a pattern with the leading slash matches");
    check(p.matches("META-INF/a/b.kotlin_module"), "a pattern that starts with ** matches at any depth");
    check(p.matches("META-INF/x.version"), "a one-level glob without the slash matches");
    check(!p.matches("lib/x86_64/libc++_shared.so"), "another ABI does not match");
    check(!p.matches("META-INF/a/x.version"), "* does not cross a directory");
    check(!p.matches("x/lib/arm64-v8a/libc++_shared.so"), "a pattern is anchored at the root");
  }

  private static void zip(Path out, String... namesAndContents) throws Exception {
    try (ZipOutputStream z = new ZipOutputStream(Files.newOutputStream(out))) {
      for (int i = 0; i < namesAndContents.length; i += 2) {
        z.putNextEntry(new ZipEntry(namesAndContents[i]));
        z.write(namesAndContents[i + 1].getBytes(StandardCharsets.UTF_8));
        z.closeEntry();
      }
    }
  }

  private static List<String> names(Path zip) throws Exception {
    List<String> out = new ArrayList<>();
    try (ZipFile z = new ZipFile(zip.toFile())) {
      z.stream().forEach(e -> out.add(e.getName()));
    }
    return out;
  }

  private static void javaResources(Path tmp) throws Exception {
    // Two AARs served under a .jar name: R.txt differs, as the issue's two artifacts do.
    Path aar1 = tmp.resolve("aar1.jar");
    Path aar2 = tmp.resolve("aar2.jar");
    Path lib = tmp.resolve("lib.jar");
    zip(aar1, "AndroidManifest.xml", "<manifest/>", "classes.jar", "one", "R.txt", "one");
    zip(aar2, "AndroidManifest.xml", "<manifest/>", "classes.jar", "two", "R.txt", "two");
    zip(lib, "META-INF/services/x.Y", "x.Z", "AndroidManifest.xml", "a jar with a manifest and no classes.jar is a jar", "R.txt", "kept");
    Path out = tmp.resolve("res.jar");
    Apk.mergeJavaResources(out, List.of(aar1.toString(), aar2.toString(), lib.toString()), List.of(), List.of(), List.of(), Apk.DEFLATE_FAST);
    List<String> got = names(out);
    check(got.contains("META-INF/services/x.Y"), "a jar's resources are kept: " + got);
    check(got.contains("R.txt") && got.contains("AndroidManifest.xml"), "only an archive with classes.jar is an AAR: " + got);
    try (ZipFile z = new ZipFile(out.toFile())) {
      check(new String(z.getInputStream(z.getEntry("R.txt")).readAllBytes(), StandardCharsets.UTF_8).equals("kept"), "R.txt is the jar's, not an AAR's");
    }
    check(!got.contains("classes.jar"), "classes.jar of an AAR is not a Java resource: " + got);
  }

  private static void resourceDirectories(Path tmp) throws Exception {
    Path base = tmp.resolve("rc/main/res/values");
    Path overlay = tmp.resolve("rc/uk/res/values");
    Files.createDirectories(base);
    Files.createDirectories(overlay);
    Files.writeString(base.resolve("styles.xml"), "<resources>\n<style name=\"LaunchTheme\"/>\n<style name=\"NormalTheme\"/>\n</resources>\n");
    Files.writeString(overlay.resolve("styles.xml"), "<resources>\n<style name=\"NormalTheme\"/>\n</resources>\n");
    Files.writeString(overlay.resolve("other.xml"), "<resources>\n<string name=\"s\">x</string>\n</resources>\n");
    Path out = tmp.resolve("rc/out.flata.zip");
    ByteArrayOutputStream err = new ByteArrayOutputStream();
    int code = Resources.rescompile(List.of("--out", out.toString(), "--aapt2", "none",
        base.resolve("styles.xml").toString(), overlay.resolve("other.xml").toString(), overlay.resolve("styles.xml").toString()), new PrintStream(err));
    check(code == 0, "rescompile fails: " + err);
    List<String> got = names(out);
    List<String> want = List.of("000_values_styles.arsc.flat", "001_values_other.arsc.flat", "001_values_styles.arsc.flat");
    check(got.equals(want), "the zip holds each source set's files under its own prefix, in order: " + got);
    try (ZipFile z = new ZipFile(out.toFile())) {
      byte[] first = z.getInputStream(z.getEntry("000_values_styles.arsc.flat")).readAllBytes();
      byte[] second = z.getInputStream(z.getEntry("001_values_styles.arsc.flat")).readAllBytes();
      check(!java.util.Arrays.equals(first, second), "the base file's resources are not replaced by the overlay file");
      check(new String(first, StandardCharsets.ISO_8859_1).contains("LaunchTheme"), "the base file still has LaunchTheme");
    }
  }

  private static Path script(Path tmp, String name, String body) throws Exception {
    Path s = tmp.resolve(name);
    Files.writeString(s, "#!/bin/sh\n" + body + "\n");
    s.toFile().setExecutable(true);
    return s;
  }

  private static void strip(Path tmp) throws Exception {
    if (System.getProperty("os.name").toLowerCase().contains("win")) return;
    Path lib = tmp.resolve("libx.so");
    Files.writeString(lib, "library");
    // llvm-strip: `--strip-unneeded -o out in`.
    Path works = script(tmp, "strip_ok", "cp \"$4\" \"$3\"; printf '!' >> \"$3\"");
    Path fails = script(tmp, "strip_bad", "echo 'error: section header is malformed' >&2; printf 'partial' > \"$3\"; exit 1");
    ByteArrayOutputStream err = new ByteArrayOutputStream();
    Path out = tmp.resolve("ok.so");
    Apk.stripLibrary(works.toString(), lib, out, new PrintStream(err));
    check(Files.readString(out).equals("library!") && err.size() == 0, "a library the tool strips is the tool's output, with no warning");
    Path outBad = tmp.resolve("bad.so");
    Apk.stripLibrary(fails.toString(), lib, outBad, new PrintStream(err));
    String warning = err.toString(StandardCharsets.UTF_8);
    check(Files.readString(outBad).equals("library"), "a library the tool cannot strip is packaged as it is");
    check(warning.contains("warning: Unable to strip library") && warning.contains("error 1") && warning.contains("malformed"), "the warning names the library and the tool's message: " + warning);
    try {
      Apk.stripLibrary(tmp.resolve("no-such-llvm-strip").toString(), lib, tmp.resolve("x.so"), new PrintStream(err));
      check(false, "a strip program that cannot be started fails");
    } catch (java.io.IOException expected) {
      // An error naming the program, not a warning.
    }
  }

  /** One class, as bytecode: what D8 dexes below. */
  private static byte[] helloClass() {
    org.objectweb.asm.ClassWriter w = new org.objectweb.asm.ClassWriter(0);
    w.visit(org.objectweb.asm.Opcodes.V11, org.objectweb.asm.Opcodes.ACC_PUBLIC, "p/Hello", null, "java/lang/Object", null);
    org.objectweb.asm.MethodVisitor m = w.visitMethod(org.objectweb.asm.Opcodes.ACC_PUBLIC, "<init>", "()V", null, null);
    m.visitCode();
    m.visitVarInsn(org.objectweb.asm.Opcodes.ALOAD, 0);
    m.visitMethodInsn(org.objectweb.asm.Opcodes.INVOKESPECIAL, "java/lang/Object", "<init>", "()V", false);
    m.visitInsn(org.objectweb.asm.Opcodes.RETURN);
    m.visitMaxs(1, 1);
    m.visitEnd();
    w.visitEnd();
    return w.toByteArray();
  }

  /** D8 through the tool, with the builder options of this pin's R8. */
  private static void dexing(Path tmp) throws Exception {
    Path jar = tmp.resolve("hello.jar");
    try (ZipOutputStream z = new ZipOutputStream(Files.newOutputStream(jar))) {
      z.putNextEntry(new ZipEntry("p/Hello.class"));
      z.write(helloClass());
      z.closeEntry();
    }
    Path out = tmp.resolve("hello-dex.zip");
    Dexing.dex(List.of("--min-api", "24", "--output", out.toString(), "--globals", tmp.resolve("globals").toString(), jar.toString()), System.err);
    check(names(out).equals(List.of("classes.dex")), "D8 writes classes.dex: " + names(out));
  }

  private static void nativeAssets(Path tmp) throws Exception {
    String[] targets = {"android_arm", "android_arm64", "android_x64"};
    List<String> args = new ArrayList<>(List.of("--out", tmp.resolve("merged.json").toString()));
    for (String t : targets) {
      Path dir = Files.createDirectories(tmp.resolve("na/" + t));
      Files.writeString(dir.resolve("NativeAssetsManifest.json"),
          "{\"format-version\":[1,0,0],\"native-assets\":{\"" + t + "\":{\"package:jni/jni.dart\":[\"relative\",\"libdartjni.so\"]}}}");
      args.add(dir.toString());
    }
    ByteArrayOutputStream err = new ByteArrayOutputStream();
    check(Apk.nativeAssets(args, new PrintStream(err)) == 0, "nativeassets fails: " + err);
    JsonObject merged = JsonParser.parseString(Files.readString(tmp.resolve("merged.json"))).getAsJsonObject();
    JsonObject assets = merged.getAsJsonObject("native-assets");
    for (String t : targets) check(assets.has(t), "the merged manifest lists " + t + ": " + merged);
    check(merged.get("format-version").toString().equals("[1,0,0]"), "the format version is kept: " + merged);
    check(assets.keySet().size() == targets.length, "the merged manifest lists nothing else: " + merged);
    Path none = Files.createDirectories(tmp.resolve("na/none"));
    try {
      Apk.nativeAssets(List.of("--out", tmp.resolve("x.json").toString(), none.toString()), new PrintStream(err));
      check(false, "a payload without a manifest fails");
    } catch (java.io.IOException e) {
      check(e.getMessage().contains("NativeAssetsManifest.json"), "the failure names the file: " + e.getMessage());
    }
  }

  /** A debug split's payload packed from where its files are is the APK of the zip part it replaces, byte for byte. */
  private static void storedPayload(Path tmp) throws Exception {
    Path assets = Files.createDirectories(tmp.resolve("sp/assets"));
    Files.createDirectories(assets.resolve("fonts"));
    Files.writeString(assets.resolve("AssetManifest.bin"), "manifest");
    Files.writeString(assets.resolve("zz.txt"), "last");
    Files.writeString(assets.resolve("fonts/a.ttf"), "font");
    Files.writeString(assets.resolve("NativeAssetsManifest.json"), "{\"one\":1}");
    Files.writeString(assets.resolve("kernel_blob.bin"), "stale kernel the overlay replaces");
    Path na = Files.writeString(tmp.resolve("sp/na.json"), "{\"all\":3}");
    Path kernel = Files.writeString(tmp.resolve("sp/kernel"), "the kernel");
    Path vm = Files.writeString(tmp.resolve("sp/vm"), "vm snapshot");
    Path merged = Files.createDirectories(tmp.resolve("sp/merged"));
    for (String f : List.of("AssetManifest.bin", "zz.txt", "fonts/a.ttf", "NativeAssetsManifest.json")) {
      Files.createDirectories(merged.resolve(f).getParent());
      Files.copy(assets.resolve(f), merged.resolve(f));
    }
    Files.copy(kernel, merged.resolve("kernel_blob.bin"));
    Files.copy(vm, merged.resolve("vm_snapshot_data"));
    String prefix = "assets/flutter_assets";
    Path part = tmp.resolve("sp/part.zip");
    Apk.zip(List.of("--store", "--out", part.toString(), prefix + "/NativeAssetsManifest.json=" + na, prefix + "=" + merged));
    Path viaZip = tmp.resolve("sp/via-zip.apk");
    Apk.pack(List.of("--unsigned", "--out", viaZip.toString(), "--zip", part.toString()));
    Path direct = tmp.resolve("sp/direct.apk");
    Apk.pack(List.of("--unsigned", "--out", direct.toString(),
        "--stored-file", prefix + "/NativeAssetsManifest.json=" + na,
        "--stored-tree", prefix + "=" + assets,
        "--stored-overlay", prefix + "/kernel_blob.bin=" + kernel,
        "--stored-overlay", prefix + "/vm_snapshot_data=" + vm));
    check(Arrays.equals(Files.readAllBytes(viaZip), Files.readAllBytes(direct)),
        "the payload packed directly is the zip part's, byte for byte: " + names(viaZip) + " against " + names(direct));
    check(names(direct).equals(List.of(prefix + "/NativeAssetsManifest.json", prefix + "/AssetManifest.bin", prefix + "/fonts/a.ttf",
        prefix + "/kernel_blob.bin", prefix + "/vm_snapshot_data", prefix + "/zz.txt")),
        "the files of a payload are the files first, then the rest by name: " + names(direct));
    try (ZipFile z = new ZipFile(direct.toFile())) {
      check(z.stream().allMatch(e -> e.getMethod() == ZipEntry.STORED), "every file of a payload is stored");
      check(new String(z.getInputStream(z.getEntry(prefix + "/kernel_blob.bin")).readAllBytes(), StandardCharsets.UTF_8).equals("the kernel"),
          "an overlay replaces the tree's file of its name");
    }
  }

  public static void main(String[] args) throws Exception {
    String verbose = args.length == 2 && args[0].equals("--verbose-synthetic-names") ? args[1] : null;
    Path tmp = Files.createTempDirectory("tools-test");
    optionalSetters(verbose);
    resourceParser(tmp);
    packagingPatterns();
    javaResources(tmp);
    resourceDirectories(tmp);
    dexing(tmp);
    strip(tmp);
    nativeAssets(tmp);
    storedPayload(tmp);
    if (!failures.isEmpty()) {
      for (String f : failures) System.err.println("FAIL: " + f);
      System.exit(1);
    }
    System.out.println("ok");
  }
}
