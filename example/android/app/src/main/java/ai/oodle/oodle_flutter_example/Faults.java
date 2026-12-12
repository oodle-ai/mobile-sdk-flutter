package ai.oodle.oodle_flutter_example;

/** The native fault of the fixture app (src/main/cpp/faults.c). */
final class Faults {
  static {
    System.loadLibrary("fixturefaults");
  }

  static native void segv();

  private Faults() {}
}
