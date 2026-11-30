package ai.oodle.oodle_rum_flutter_example

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // The fixture's native crash (lib/fixture_native.dart): an exception
        // on the main thread that no code catches, as a bug in a plugin or
        // in the app's platform code. It is thrown after the answer, from
        // its own message, so the crash does not go through the channel.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ai.oodle.fieldwork/native")
            .setMethodCallHandler { call, result ->
                if (call.method != "crash") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val message = call.argument<String>("message") ?: "Fixture native crash"
                result.success(null)
                Handler(Looper.getMainLooper()).post { throw IllegalStateException(message) }
            }
    }
}
