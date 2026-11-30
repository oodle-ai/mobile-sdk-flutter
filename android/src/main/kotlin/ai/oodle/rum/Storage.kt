package ai.oodle.rum

import android.content.Context
import java.io.File

/**
 * The SDK directory. Dart reads and writes the SDK files in it (unsent
 * events, the session, the saved user). Native code writes only its own
 * small files there: the crash file and the mark of the last system exit.
 * These names are kept for native code, and Dart must not use them:
 * "crash.json", "crash.json.tmp", "last_exit_ts", "last_exit_ts.tmp".
 */
object Storage {
  const val DIR = "oodle-rum"

  // The crash handler and the method calls can write at the same time.
  private val LOCK = Any()

  /**
   * The SDK files are not in backups: a backup restored on another device
   * would send its events again and go on with its session there. An SDK
   * cannot change the backup rules of the app, so the files are in
   * noBackupFilesDir, which Android never backs up.
   */
  fun directory(context: Context): File = File(context.applicationContext.noBackupFilesDir, DIR).apply { mkdirs() }

  private fun file(context: Context, key: String) =
    File(directory(context), key.replace(Regex("[^A-Za-z0-9_.-]"), "_"))

  /** A small file of native code, or null when it does not exist. */
  fun get(context: Context, key: String): String? =
    synchronized(LOCK) {
      val f = file(context, key)
      if (f.exists()) f.readText(Charsets.UTF_8) else null
    }

  /**
   * Writes through a temporary file and a rename, so a process that dies
   * mid-write leaves the previous value instead of a torn one.
   */
  fun set(context: Context, key: String, value: String): Boolean =
    synchronized(LOCK) {
      val target = file(context, key)
      val tmp = File(target.parentFile, target.name + ".tmp")
      tmp.writeText(value, Charsets.UTF_8)
      tmp.renameTo(target) || run {
        target.delete()
        tmp.renameTo(target)
      }
    }
}
