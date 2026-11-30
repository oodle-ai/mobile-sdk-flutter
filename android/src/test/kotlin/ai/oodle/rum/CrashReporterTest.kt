package ai.oodle.rum

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

internal class CrashReporterTest {
  @Test
  fun crashJsonHasTheContractFields() {
    val error = IllegalStateException("outer", RuntimeException("root cause"))
    val json = CrashReporter.toJson(42, "main", error)
    assertEquals(42L, json.getLong("timestamp"))
    assertEquals("java.lang.IllegalStateException", json.getString("type"))
    assertEquals("outer", json.getString("message"))
    assertEquals("android", json.getString("source"))
    val stack = json.getString("stack")
    assertTrue(stack.startsWith("Thread: main\njava.lang.IllegalStateException: outer"))
    assertTrue(stack.contains("Caused by: java.lang.RuntimeException: root cause"))
  }

  @Test
  fun messageFallsBackToTheRootCauseThenTheClassName() {
    val withRoot = CrashReporter.toJson(1, "t", IllegalStateException(null, RuntimeException("deep")))
    assertEquals("deep", withRoot.getString("message"))

    val bare = CrashReporter.toJson(1, "t", NullPointerException())
    assertEquals("NullPointerException", bare.getString("message"))
  }

  @Test
  fun stackIsCapped() {
    val error = RuntimeException("x".repeat(CrashReporter.MAX_STACK_CHARS * 2))
    val stack = CrashReporter.toJson(1, "worker", error).getString("stack")
    assertEquals("Thread: worker\n".length + CrashReporter.MAX_STACK_CHARS, stack.length)
  }

  @Test
  fun stopsOnALoopOfCauses() {
    val a = IllegalStateException("a")
    val b = RuntimeException("b", a)
    a.initCause(b)
    val json = CrashReporter.toJson(1, "t", a)
    assertEquals("a", json.getString("message"))
    assertTrue(CrashReporter.rootCause(a) === a || CrashReporter.rootCause(a) === b)
  }
}
