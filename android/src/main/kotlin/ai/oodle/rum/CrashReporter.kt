package ai.oodle.rum

import android.content.Context
import android.os.Process
import org.json.JSONObject
import java.io.File
import kotlin.system.exitProcess

/**
 * Writes an uncaught JVM exception to disk before the process dies. Dart
 * sends it on the next start, on the session that crashed.
 *
 * A Dart error does not end the app and does not come here. This handler
 * sees exceptions in Kotlin and Java code: the app's own code, and the
 * native code of plugins.
 */
object CrashReporter {
  private const val CRASH_FILE = "crash.json"
  internal const val MAX_STACK_CHARS = 32_000
  internal const val MAX_CAUSE_DEPTH = 64

  @Volatile private var installed = false

  @Synchronized
  fun install(context: Context): Boolean {
    if (installed) return true
    val dir = Storage.directory(context)
    val previous = Thread.getDefaultUncaughtExceptionHandler()
    // unguarded: it must pass the crash on; its SDK part is in the try below.
    Thread.setDefaultUncaughtExceptionHandler { thread, error ->
      try {
        write(dir, thread, error)
      } catch (_: Throwable) {
        // the app's own handler must still run
      }
      if (previous != null) {
        previous.uncaughtException(thread, error)
      } else {
        Process.killProcess(Process.myPid())
        exitProcess(10)
      }
    }
    installed = true
    return true
  }

  /** The crash record that consumePendingCrash gives to Dart. */
  internal fun toJson(timestamp: Long, threadName: String, error: Throwable): JSONObject {
    val root = rootCause(error)
    val stack = error.stackTraceToString().let { if (it.length > MAX_STACK_CHARS) it.substring(0, MAX_STACK_CHARS) else it }
    val json = JSONObject()
    json.put("timestamp", timestamp)
    json.put("type", error.javaClass.name)
    json.put("message", error.message ?: root.message ?: error.javaClass.simpleName)
    json.put("stack", "Thread: $threadName\n$stack")
    json.put("source", "android")
    return json
  }

  /**
   * The last cause of [error]. Two exceptions can each be the cause of the
   * other (initCause() refuses only an exception that is its own cause).
   * The walk then has no end, and the crash handler would never pass the
   * crash on: so it stops after [MAX_CAUSE_DEPTH] steps.
   */
  internal fun rootCause(error: Throwable): Throwable {
    var root = error
    for (i in 0 until MAX_CAUSE_DEPTH) {
      val next = root.cause ?: break
      if (next === root) break
      root = next
    }
    return root
  }

  private fun write(dir: File, thread: Thread, error: Throwable) {
    val text = toJson(System.currentTimeMillis(), thread.name, error).toString()
    // A file cut short by the end of the process cannot be read, and
    // consume() deletes it: the crash is lost. The rename is atomic.
    val tmp = File(dir, "$CRASH_FILE.tmp")
    tmp.writeText(text, Charsets.UTF_8)
    if (!tmp.renameTo(File(dir, CRASH_FILE))) {
      File(dir, CRASH_FILE).writeText(text, Charsets.UTF_8)
      tmp.delete()
    }
  }

  /**
   * The JVM crash file wins. The system exit record is read in both cases,
   * so that its newest timestamp moves on and an exit is sent once only.
   */
  fun consume(context: Context): String? {
    val fromSystem = ExitReasons.consume(context.applicationContext)
    val f = File(Storage.directory(context), CRASH_FILE)
    if (!f.exists()) return fromSystem
    val text = f.readText(Charsets.UTF_8)
    f.delete()
    return text
  }
}
