package ai.oodle.oodle_flutter_example

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // The fixture's native faults (lib/fixture_native.dart): bugs as in a
        // plugin or in the app's platform code. Each comes after the answer,
        // from its own message on the main thread, so it does not go through
        // the channel.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ai.oodle.fieldwork/native")
            .setMethodCallHandler { call, result ->
                val fault: () -> Unit =
                    when (call.method) {
                        // An exception on the main thread that no code catches.
                        "crash" -> {
                            val message = call.argument<String>("message") ?: "Fixture native crash"
                            ({ throw IllegalStateException(message) })
                        }
                        "fault" ->
                            if (call.argument<String>("kind") == "segv") {
                                { Faults.segv() }
                            } else {
                                null
                            }
                        "block" -> {
                            val ms = (call.argument<Int>("ms") ?: 0).toLong()
                            ({ Thread.sleep(ms) })
                        }
                        else -> null
                    } ?: return@setMethodCallHandler result.notImplemented()
                result.success(null)
                Handler(Looper.getMainLooper()).post { fault() }
            }
    }
}
