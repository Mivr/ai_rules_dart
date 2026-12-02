// What a zip part stores rather than deflates (see NoCompress.java), checked on any host: the debug
// kernel, whatever the app is called, and media as AGP stores it; not an app's own `.bin` asset.
package rules_flutter.android;

public final class NoCompressTest {
  private static int failures = 0;

  private static void expect(String name, boolean stored) {
    if (NoCompress.stored(name) != stored) {
      System.err.println("FAIL: " + name + " should " + (stored ? "" : "not ") + "be stored");
      failures++;
    }
  }

  public static void main(String[] args) {
    expect("assets/flutter_assets/kernel_blob.bin", true);
    expect("kernel_blob.bin", true);
    expect("assets/flutter_assets/assets/photo.PNG", true);
    expect("assets/flutter_assets/assets/model.tflite", true);
    expect("assets/flutter_assets/assets/weights.bin", false);
    expect("assets/flutter_assets/AssetManifest.bin", false);
    expect("assets/flutter_assets/NOTICES.Z", false);
    expect("assets/flutter_assets/isolate_snapshot_data", false);
    expect("assets/flutter_assets/fonts/MaterialIcons-Regular.otf", false);
    expect("assets/dir.png/readme", false);
    if (failures > 0) System.exit(1);
    System.out.println("ok");
  }
}
