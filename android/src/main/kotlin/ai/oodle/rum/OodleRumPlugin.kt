package ai.oodle.rum

import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Native half of the SDK, on the channel `ai.oodle.rum/native`.
 * `lib/src/core/native.dart` is the contract: the method names, the
 * arguments and the JSON forms of the results.
 *
 * Every method answers a fallback instead of an exception: a failure in
 * monitoring code must never reach the app. Each method answers once,
 * also when it fails, because Dart waits for the answer.
 *
 * Flutter calls the handler on the main thread, and Dart runs on that
 * thread too. So a method that reads files or asks the system runs on a
 * background thread, and its answer goes back on the main thread, as
 * Flutter requires.
 */
class OodleRumPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
  private var channel: MethodChannel? = null
  private var context: Context? = null
  private var application: Application? = null
  private val main = Handler(Looper.getMainLooper())

  /**
   * The watchdog and the vitals sampler run only in the foreground. Each
   * engine has its own plugin object, and these calls are safe to repeat.
   */
  private val lifecycle =
    object : Application.ActivityLifecycleCallbacks {
      override fun onActivityResumed(activity: Activity) {
        safely { onForeground() }
      }

      override fun onActivityPaused(activity: Activity) {
        safely { onBackground() }
      }

      override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}

      override fun onActivityStarted(activity: Activity) {}

      override fun onActivityStopped(activity: Activity) {}

      override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}

      override fun onActivityDestroyed(activity: Activity) {}
    }

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    safely {
      context = binding.applicationContext
      val ch = MethodChannel(binding.binaryMessenger, CHANNEL)
      ch.setMethodCallHandler(this)
      channel = ch
    }
    safely {
      val app = binding.applicationContext as? Application
      app?.registerActivityLifecycleCallbacks(lifecycle)
      application = app
    }
    safely { synchronized(Companion) { attachedPlugins++ } }
    // An engine can start without an activity (a background isolate).
    // Then no activity callback comes until the app is opened.
    safely { if (isForeground()) onForeground() else onBackground() }
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    safely { channel?.setMethodCallHandler(null) }
    safely { application?.unregisterActivityLifecycleCallbacks(lifecycle) }
    channel = null
    application = null
    context = null
    // The watchdog and the vitals sampler belong to the process, and only
    // the lifecycle callbacks of an attached plugin pause them. After the
    // last engine goes, nothing would pause them in the background, so
    // they stop. The Dart side of a new engine starts them again.
    safely {
      val last = synchronized(Companion) { attachedPlugins = maxOf(0, attachedPlugins - 1); attachedPlugins == 0 }
      if (last) {
        Watchdog.stop()
        Watchdog.pause()
        Vitals.stop()
        Vitals.pause()
      }
    }
  }

  override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
    val reply = Reply(result)
    try {
      dispatch(call, reply)
    } catch (t: Throwable) {
      logInternalError(t)
      reply.fail(t)
    }
  }

  private fun dispatch(call: MethodCall, reply: Reply) {
    when (call.method) {
      "getDeviceInfo" -> answer(reply, "{}", OFF_MAIN) { DeviceInfo.collect(requireContext()).toString() }
      "getStorageDir" ->
        answer(reply, null, OFF_MAIN) {
          val dir = Storage.directory(requireContext())
          if (dir.isDirectory) dir.absolutePath else null
        }
      "enableCrashReporting" -> answer(reply, false, OFF_MAIN) { CrashReporter.install(requireContext()) }
      "consumePendingCrash" -> answer(reply, null, OFF_MAIN) { CrashReporter.consume(requireContext()) }
      "startWatchdog" ->
        answer(reply, false, ON_MAIN) {
          val threshold = (call.argument<Any?>("thresholdMs") as? Number)?.toLong() ?: 0L
          Watchdog.start(threshold)
        }
      "stopWatchdog" -> answer(reply, false, ON_MAIN) { Watchdog.stop() }
      "drainNativeEvents" -> answer(reply, "[]", ON_MAIN) { NativeEvents.drain() }
      "startVitals" -> answer(reply, false, ON_MAIN) { Vitals.start() }
      "stopVitals" -> answer(reply, false, ON_MAIN) { Vitals.stop() }
      "collectVitals" -> answer(reply, "{}", OFF_MAIN) { Vitals.collect() }
      "getConnectivity" -> answer(reply, "unknown", OFF_MAIN) { Connectivity.current(requireContext()) }
      // Android has no background task to ask for. A process in the
      // background can finish its uploads while the system lets it run.
      "beginBackgroundTask" -> answer(reply, -1, ON_MAIN) { -1 }
      "endBackgroundTask" -> answer(reply, false, ON_MAIN) { true }
      else -> reply.notImplemented()
    }
  }

  /**
   * Runs [work] in safe(fallback) { } and answers its value. With
   * [offMain], the work runs on the SDK's background thread.
   */
  private fun <T> answer(reply: Reply, fallback: T, offMain: Boolean, work: () -> T) {
    if (!offMain) {
      reply.success(safe(fallback, work))
      return
    }
    try {
      worker.execute {
        safely {
          val value = safe(fallback, work)
          main.post { safely { reply.success(value) } }
        }
      }
    } catch (t: Throwable) {
      logInternalError(t)
      reply.success(fallback)
    }
  }

  private fun requireContext(): Context = context ?: throw IllegalStateException("plugin is not attached")

  private fun onForeground() {
    safely { Vitals.resume() }
    safely { Watchdog.resume() }
  }

  private fun onBackground() {
    safely { Vitals.pause() }
    safely { Watchdog.pause() }
  }

  private fun isForeground(): Boolean {
    val info = ActivityManager.RunningAppProcessInfo()
    ActivityManager.getMyMemoryState(info)
    return info.importance <= ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
  }

  /** Sends one answer only. A second answer makes Flutter throw. */
  private class Reply(private val result: MethodChannel.Result) {
    private val done = AtomicBoolean(false)

    fun success(value: Any?) {
      if (done.compareAndSet(false, true)) safely { result.success(value) }
    }

    /** Dart turns an error into the fallback of the method. */
    fun fail(t: Throwable) {
      if (done.compareAndSet(false, true)) safely { result.error("internal", t.message ?: t.javaClass.name, null) }
    }

    fun notImplemented() {
      if (done.compareAndSet(false, true)) safely { result.notImplemented() }
    }
  }

  companion object {
    const val CHANNEL = "ai.oodle.rum/native"
    private const val OFF_MAIN = true
    private const val ON_MAIN = false

    /** The plugin objects attached to an engine now. Guarded by Companion. */
    private var attachedPlugins = 0

    /** One thread for all engines: the calls are short and few. */
    private val worker: ExecutorService by lazy {
      Executors.newSingleThreadExecutor { r -> Thread(r, "oodle-rum-native").apply { isDaemon = true } }
    }
  }
}
