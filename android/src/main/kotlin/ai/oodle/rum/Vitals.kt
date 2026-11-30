package ai.oodle.rum

import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.system.Os
import android.system.OsConstants
import org.json.JSONObject
import java.io.File

/**
 * Memory and CPU statistics for the time since the last collect(). Dart
 * collects at view boundaries, so each view gets its own. Dart measures
 * the frames from Flutter's frame timings, so native code does not count
 * frames.
 */
object Vitals {
  private const val MEMORY_SAMPLE_MS = 1000L

  private val lock = Any()
  private var started = false
  private var memSum = 0.0
  private var memSamples = 0
  private var memMax = 0L
  private var intervalStartMs = 0L
  private var cpuStartTicks = -1L
  private var sampler: Handler? = null
  /** The memory sampler runs. Guarded by lock. */
  private var sampling = false
  /** No memory samples in the background. */
  @Volatile private var foreground = true

  private val sampleTask =
    object : Runnable {
      override fun run() {
        safely { sampleMemory() }
        safely { synchronized(lock) { if (sampling) sampler?.postDelayed(this, MEMORY_SAMPLE_MS) } }
      }
    }

  fun start(): Boolean {
    synchronized(lock) {
      if (started) return true
      started = true
      intervalStartMs = SystemClock.uptimeMillis()
      cpuStartTicks = cpuTicks()
    }
    if (foreground) begin()
    return true
  }

  /** The session is not sampled: its vitals would not be sent. */
  fun stop(): Boolean {
    synchronized(lock) {
      if (!started) return true
      started = false
    }
    halt()
    return true
  }

  /** Nothing is sent in the background: the memory sampler would only wake the CPU. */
  fun pause() {
    foreground = false
    halt()
  }

  fun resume() {
    foreground = true
    synchronized(lock) { if (!started) return }
    begin()
  }

  private fun begin() {
    synchronized(lock) {
      if (sampling) return
      sampling = true
      val h =
        sampler ?: Handler(HandlerThread("oodle-rum-vitals").apply { start() }.looper).also { sampler = it }
      h.removeCallbacks(sampleTask)
      h.post(sampleTask)
    }
  }

  private fun halt() {
    synchronized(lock) {
      sampling = false
      sampler?.removeCallbacks(sampleTask)
    }
  }

  private fun residentBytes(): Long {
    val parts = File("/proc/self/statm").readText().trim().split(Regex("\\s+"))
    return parts[1].toLong() * Os.sysconf(OsConstants._SC_PAGESIZE)
  }

  private fun sampleMemory() {
    try {
      val rss = residentBytes()
      synchronized(lock) {
        memSum += rss.toDouble()
        memSamples++
        if (rss > memMax) memMax = rss
      }
    } catch (_: Throwable) {
    }
  }

  /** utime + stime of this process, in clock ticks. */
  private fun cpuTicks(): Long =
    try {
      parseCpuTicks(File("/proc/self/stat").readText())
    } catch (_: Throwable) {
      -1L
    }

  /** utime + stime from the text of /proc/self/stat. */
  internal fun parseCpuTicks(stat: String): Long {
    // Fields after the command name, which is in parentheses and may hold spaces.
    val fields = stat.substring(stat.lastIndexOf(')') + 2).split(' ')
    return fields[11].toLong() + fields[12].toLong()
  }

  /** CPU time per second of wall time, in milliseconds. */
  internal fun cpuMsPerSec(ticks: Long, hz: Long, durationMs: Long): Double {
    val cpuMs = ticks * 1000.0 / hz
    return cpuMs * 1000.0 / durationMs
  }

  fun collect(): String {
    val json = JSONObject()
    synchronized(lock) {
      val now = SystemClock.uptimeMillis()
      val duration = now - intervalStartMs
      if (memSamples > 0) json.put("memory_avg_bytes", (memSum / memSamples).toLong())
      if (memMax > 0) json.put("memory_max_bytes", memMax)
      val ticks = cpuTicks()
      if (ticks >= 0 && cpuStartTicks >= 0 && duration > 0) {
        val hz = Os.sysconf(OsConstants._SC_CLK_TCK).takeIf { it > 0 } ?: 100L
        json.put("cpu_ms_per_sec", cpuMsPerSec(ticks - cpuStartTicks, hz, duration))
      }
      memSum = 0.0
      memSamples = 0
      memMax = 0
      intervalStartMs = now
      cpuStartTicks = ticks
    }
    return json.toString()
  }
}
