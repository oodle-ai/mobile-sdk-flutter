#include <jni.h>

// A real native fault of the fixture app (Faults.java).

JNIEXPORT void JNICALL
Java_ai_oodle_oodle_1flutter_1example_Faults_segv(JNIEnv *env, jclass cls) {
  volatile int *p = (volatile int *)0x10;
  *p = 1;
}
