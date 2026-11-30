package ai.oodle.rum

import android.annotation.TargetApi
import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import org.json.JSONObject
import java.io.InputStream

/**
 * Reads why the previous process ended, from the system record. The JVM
 * handler cannot see a crash in native code (a signal in the Flutter
 * engine, in the app's Dart code compiled to machine code, or in a native
 * library) or an ANR that the system ended, but the system records both.
 * Dart sends the result on the next start, as a crash.
 */
object ExitReasons {
  /** The newest exit already handled. Older exits are never sent again. */
  private const val LAST_EXIT_KEY = "last_exit_ts"
  internal const val MAX_TRACE_CHARS = 16_000
  private const val MAX_TRACE_READ_BYTES = 256_000

  internal enum class Kind { NATIVE_CRASH, ANR, OTHER }

  /** The part of a system exit record that the SDK uses. */
  internal class Exit(
    val timestamp: Long,
    val kind: Kind,
    val status: Int,
    val description: String?,
    /** The ANR trace. It is read only for the exit that is sent. */
    val trace: () -> String,
  )

  /**
   * [mark] is the new value of the last exit mark, or null to keep the
   * stored one. [exit] is the exit to send, or null.
   */
  internal class Choice(val mark: Long?, val exit: Exit?)

  fun consume(context: Context): String? {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
    return consumeR(context)
  }

  @TargetApi(Build.VERSION_CODES.R)
  private fun consumeR(context: Context): String? {
    val am = context.getSystemService(ActivityManager::class.java) ?: return null
    val processName = context.applicationInfo.processName ?: context.packageName
    val exits =
      am.getHistoricalProcessExitReasons(context.packageName, 0, 16)
        .filter { it.processName == processName }
        .map { info ->
          Exit(
            timestamp = info.timestamp,
            kind =
              when (info.reason) {
                ApplicationExitInfo.REASON_CRASH_NATIVE -> Kind.NATIVE_CRASH
                ApplicationExitInfo.REASON_ANR -> Kind.ANR
                else -> Kind.OTHER
              },
            status = info.status,
            description = info.description,
            trace = { readTrace(info) },
          )
        }
    val last = Storage.get(context, LAST_EXIT_KEY)?.trim()?.toLongOrNull()
    val choice = choose(exits, last, System.currentTimeMillis())
    choice.mark?.let { Storage.set(context, LAST_EXIT_KEY, it.toString()) }
    return choice.exit?.let { toJson(it).toString() }
  }

  /**
   * Selects the exit to send. Each exit is sent once: the mark moves to
   * the newest exit seen, and only exits after the old mark are sent.
   */
  internal fun choose(exits: List<Exit>, last: Long?, now: Long): Choice {
    val newest = exits.maxOfOrNull { it.timestamp } ?: 0L
    // On the first start with the SDK, the exits are from before the SDK
    // was installed and have no session to attach to. The mark is set even
    // when there are none (a new install), or the first crash after it
    // would be taken for one from before the SDK, and dropped.
    if (last == null) return Choice(maxOf(newest, now), null)
    val exit =
      exits
        .filter { it.timestamp > last }
        .filter { it.kind != Kind.OTHER }
        .maxByOrNull { it.timestamp }
    return Choice(if (newest > last) newest else null, exit)
  }

  internal fun toJson(exit: Exit): JSONObject {
    val json = JSONObject()
    json.put("timestamp", exit.timestamp)
    val description = exit.description?.takeIf { it.isNotBlank() }
    if (exit.kind == Kind.ANR) {
      json.put("type", "ANR")
      json.put("message", description ?: "Application Not Responding: the system ended the app")
      json.put("stack", safe("") { mainThreadBlock(exit.trace()) })
      json.put("source", "anr")
    } else {
      val signal = signalName(exit.status)
      json.put("type", signal)
      json.put("message", "Native crash: $signal" + (description?.let { " ($it)" } ?: ""))
      json.put("stack", "")
      json.put("source", "native")
    }
    return json
  }

  @TargetApi(Build.VERSION_CODES.R)
  private fun readTrace(exit: ApplicationExitInfo): String =
    try {
      exit.traceInputStream?.use { readCapped(it) } ?: ""
    } catch (_: Throwable) {
      ""
    }

  /** Reads at most [MAX_TRACE_READ_BYTES]. An ANR trace has all threads and can be large. */
  internal fun readCapped(input: InputStream): String {
    val buf = ByteArray(MAX_TRACE_READ_BYTES)
    var n = 0
    while (n < buf.size) {
      val r = input.read(buf, n, buf.size - n)
      if (r < 0) break
      n += r
    }
    return String(buf, 0, n, Charsets.UTF_8)
  }

  /** The "main" thread block of the ANR trace, which shows where it was stuck. */
  internal fun mainThreadBlock(text: String): String {
    val start = text.indexOf("\"main\"")
    val block =
      if (start < 0) {
        text
      } else {
        val end = text.indexOf("\n\n", start)
        if (end < 0) text.substring(start) else text.substring(start, end)
      }
    return if (block.length > MAX_TRACE_CHARS) block.substring(0, MAX_TRACE_CHARS) else block
  }

  internal fun signalName(status: Int): String =
    when (status) {
      4 -> "SIGILL"
      5 -> "SIGTRAP"
      6 -> "SIGABRT"
      7 -> "SIGBUS"
      8 -> "SIGFPE"
      11 -> "SIGSEGV"
      else -> "Signal $status"
    }
}
