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

  public static void main(String[] args) throws Exception {
    String verbose = args.length == 2 && args[0].equals("--verbose-synthetic-names") ? args[1] : null;
    Path tmp = Files.createTempDirectory("tools-test");
    optionalSetters(verbose);
    resourceParser(tmp);
    resourceDirectories(tmp);
    dexing(tmp);
    if (!failures.isEmpty()) {
      for (String f : failures) System.err.println("FAIL: " + f);
      System.exit(1);
    }
    System.out.println("ok");
  }
}
