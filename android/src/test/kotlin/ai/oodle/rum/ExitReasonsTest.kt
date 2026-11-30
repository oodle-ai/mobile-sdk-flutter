package ai.oodle.rum

import ai.oodle.rum.ExitReasons.Exit
import ai.oodle.rum.ExitReasons.Kind
import java.io.ByteArrayInputStream
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue

internal class ExitReasonsTest {
  private fun exit(ts: Long, kind: Kind, status: Int = 0, description: String? = null, trace: String = "") =
    Exit(ts, kind, status, description) { trace }

  @Test
  fun firstStartSetsTheMarkAndSendsNothing() {
    val exits = listOf(exit(100, Kind.NATIVE_CRASH), exit(200, Kind.ANR))
    val choice = ExitReasons.choose(exits, last = null, now = 150)
    assertNull(choice.exit)
    assertEquals(200L, choice.mark)
  }

  @Test
  fun firstStartWithNoExitsSetsTheMarkToNow() {
    val choice = ExitReasons.choose(emptyList(), last = null, now = 500)
    assertNull(choice.exit)
    assertEquals(500L, choice.mark)
  }

  @Test
  fun sendsTheNewestCrashAfterTheMark() {
    val older = exit(150, Kind.NATIVE_CRASH)
    val newer = exit(180, Kind.ANR)
    val exits = listOf(exit(90, Kind.NATIVE_CRASH), older, newer, exit(190, Kind.OTHER))
    val choice = ExitReasons.choose(exits, last = 100, now = 1000)
    assertSame(newer, choice.exit)
    assertEquals(190L, choice.mark)
  }

  @Test
  fun sendsEachExitOnce() {
    val exits = listOf(exit(150, Kind.NATIVE_CRASH))
    val first = ExitReasons.choose(exits, last = 100, now = 1000)
    assertEquals(150L, first.mark)
    val second = ExitReasons.choose(exits, last = first.mark, now = 2000)
    assertNull(second.exit)
    assertNull(second.mark)
  }

  @Test
  fun otherExitsMoveTheMarkButAreNotSent() {
    val choice = ExitReasons.choose(listOf(exit(150, Kind.OTHER)), last = 100, now = 1000)
    assertNull(choice.exit)
    assertEquals(150L, choice.mark)
  }

  @Test
  fun nativeCrashJson() {
    val json = ExitReasons.toJson(exit(123, Kind.NATIVE_CRASH, status = 11, description = "crash in libflutter.so"))
    assertEquals(123L, json.getLong("timestamp"))
    assertEquals("SIGSEGV", json.getString("type"))
    assertEquals("Native crash: SIGSEGV (crash in libflutter.so)", json.getString("message"))
    assertEquals("", json.getString("stack"))
    assertEquals("native", json.getString("source"))
  }

  @Test
  fun nativeCrashJsonWithoutDescription() {
    val json = ExitReasons.toJson(exit(1, Kind.NATIVE_CRASH, status = 99, description = " "))
    assertEquals("Signal 99", json.getString("type"))
    assertEquals("Native crash: Signal 99", json.getString("message"))
  }

  @Test
  fun anrJsonTakesTheMainThreadBlock() {
    val trace = "\"Signal Catcher\" daemon\n  at a\n\n\"main\" prio=5 tid=1 Blocked\n  at b.c(D.java:1)\n\n\"other\"\n  at e\n"
    val json = ExitReasons.toJson(exit(7, Kind.ANR, trace = trace))
    assertEquals("ANR", json.getString("type"))
    assertEquals("Application Not Responding: the system ended the app", json.getString("message"))
    assertEquals("\"main\" prio=5 tid=1 Blocked\n  at b.c(D.java:1)", json.getString("stack"))
    assertEquals("anr", json.getString("source"))
  }

  @Test
  fun anrJsonKeepsTheSystemDescription() {
    val json = ExitReasons.toJson(exit(7, Kind.ANR, description = "user request after error"))
    assertEquals("user request after error", json.getString("message"))
  }

  @Test
  fun anrTraceThatFailsGivesAnEmptyStack() {
    val e = Exit(7, Kind.ANR, 0, null) { throw IllegalStateException("no trace") }
    assertEquals("", ExitReasons.toJson(e).getString("stack"))
  }

  @Test
  fun mainThreadBlockWithoutMainGivesAllTextCapped() {
    val text = "x".repeat(ExitReasons.MAX_TRACE_CHARS + 10)
    assertEquals(ExitReasons.MAX_TRACE_CHARS, ExitReasons.mainThreadBlock(text).length)
    assertEquals("\"main\" tail", ExitReasons.mainThreadBlock("head\n\"main\" tail"))
  }

  @Test
  fun signalNames() {
    assertEquals("SIGILL", ExitReasons.signalName(4))
    assertEquals("SIGTRAP", ExitReasons.signalName(5))
    assertEquals("SIGABRT", ExitReasons.signalName(6))
    assertEquals("SIGBUS", ExitReasons.signalName(7))
    assertEquals("SIGFPE", ExitReasons.signalName(8))
    assertEquals("SIGSEGV", ExitReasons.signalName(11))
    assertEquals("Signal 0", ExitReasons.signalName(0))
  }

  @Test
  fun readCappedStopsAtTheCap() {
    val big = ByteArray(300_000) { 'a'.code.toByte() }
    val text = ExitReasons.readCapped(ByteArrayInputStream(big))
    assertTrue(text.length in 1..256_000)
    assertEquals("abc", ExitReasons.readCapped(ByteArrayInputStream("abc".toByteArray())))
  }
}
