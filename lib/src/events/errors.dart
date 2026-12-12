/// Errors: Flutter and Dart errors, errors that the app reports, console
/// lines, the native crash of the last run, and native stalls.
///
/// A Dart error does not end the app, so each one is sent at once as
/// `error_is_crash: 0`. Only a native crash, read at the next start, is a
/// crash.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/clock.dart';
import '../core/config.dart';
import '../core/context.dart';
import '../core/guard.dart';
import '../core/logger.dart';
import '../core/native.dart';
import 'emit.dart';
import 'held_tap.dart';

const int _maxStackChars = 16000;
const int _maxMessageChars = 4000;
const int _maxConsoleChars = 8000;

/// Where an error was seen (`error_source`).
abstract final class ErrorSource {
  static const String source = 'source';
  static const String custom = 'custom';
  static const String console = 'console';
  static const String network = 'network';
  static const String native = 'native';
  static const String anr = 'anr';
  static const String appHang = 'app_hang';
}

String _clip(String s, int max) =>
    s.length > max ? '${s.substring(0, max)}…' : s;

class NormalizedError {
  const NormalizedError({
    required this.message,
    required this.type,
    required this.stack,
  });
  final String message;

  /// The Dart type name (`exception.type`).
  final String type;
  final String stack;
}

String _typeName(Object error) {
  final s = error.runtimeType.toString();
  // A generic type keeps its base name, so one error type groups as one.
  final cut = s.indexOf('<');
  return cut > 0 ? s.substring(0, cut) : s;
}

/// The message, Dart type and stack of any thrown value.
NormalizedError normalizeError(Object? error, [StackTrace? stackTrace]) {
  if (error is FlutterErrorDetails) {
    return normalizeError(error.exception, error.stack ?? stackTrace);
  }
  if (error == null) {
    return NormalizedError(
      message: 'null',
      type: 'Null',
      stack: _clip(stackTrace?.toString() ?? '', _maxStackChars),
    );
  }
  var message = '';
  try {
    message = error.toString();
  } catch (_) {
    // A toString of the app that throws.
  }
  var type = 'Error';
  try {
    type = _typeName(error);
  } catch (_) {
    // Keep the generic name.
  }
  var stack = stackTrace?.toString() ?? '';
  if (stack.isEmpty && error is Error) {
    stack = error.stackTrace?.toString() ?? '';
  }
  return NormalizedError(
    message: _clip(message.isEmpty ? type : message, _maxMessageChars),
    type: type,
    stack: _clip(stack, _maxStackChars),
  );
}

/// Records an error. Errors that the app reports itself are handled; the
/// rest reached a global handler.
void addError(
  Object error, {
  StackTrace? stackTrace,
  String source = 'custom',
  Map<String, Object?>? attributes,
}) {
  final n = normalizeError(error, stackTrace);
  final data = <String, Object?>{
    'event_type': 'error',
    'exception_message': n.message,
    'exception_type': n.type,
    'exception_stacktrace': n.stack,
    'error_source': source,
    // A Dart error does not end the app.
    'error_is_crash': 0,
    'error_handling': source == ErrorSource.custom ? 'handled' : 'unhandled',
  };
  final attrs = attributesJson(attributes);
  if (attrs.isNotEmpty) data['event_attributes'] = attrs;
  emit(data);
}

/// Records an uncaught error of another isolate. The isolate sends only
/// the text of the error and of its stack, not the error object.
void addIsolateError(String text, String stack) {
  if (!(getConfig()?.trackErrors ?? false)) return;
  emit({
    'event_type': 'error',
    'exception_message': _clip(
      text.isEmpty ? 'IsolateError' : text,
      _maxMessageChars,
    ),
    'exception_type': 'IsolateError',
    'exception_stacktrace': _clip(stack, _maxStackChars),
    'error_source': ErrorSource.source,
    'error_is_crash': 0,
    'error_handling': 'unhandled',
  });
}

// --- Global handlers ---

bool _errorTrackingInstalled = false;

/// The last error that a global handler recorded, with its stack. An app
/// handler can pass that error on to the zone (`Zone.handleUncaughtError`)
/// and so to the zone handler of `OodleRum.runApp`, which then does not
/// record it again.
Object? _lastRecorded;
StackTrace? _lastRecordedStack;

void _recordGlobal(Object error, StackTrace? stack) {
  _lastRecorded = error;
  _lastRecordedStack = stack;
  addError(error, stackTrace: stack, source: ErrorSource.source);
}

FlutterExceptionHandler? _previousFlutterHandler;
FlutterExceptionHandler? _ourFlutterHandler;
bool Function(Object, StackTrace)? _previousPlatformHandler;
bool Function(Object, StackTrace)? _ourPlatformHandler;

/// True while the app's own error handler runs. It prints the error
/// (`FlutterError.presentError`), and the error is already recorded, so
/// those console lines are not.
bool _inErrorHandler = false;

bool _skipSilent(FlutterErrorDetails details) =>
    details.silent && !(getConfig()?.reportSilentFlutterErrors ?? false);

void _onFlutterError(FlutterErrorDetails details) {
  // An SDK failure here must never stop the app's own handler.
  guardVoid(() {
    if (_skipSilent(details)) return;
    _recordGlobal(details.exception, details.stack);
  });
  final next = _previousFlutterHandler;
  if (next == null) return;
  _inErrorHandler = true;
  try {
    // unguarded: the app's handler (by default the one that prints the
    // error), and its exception is the app's.
    next(details);
  } finally {
    _inErrorHandler = false;
  }
}

bool _onPlatformError(Object error, StackTrace stack) {
  guardVoid(() => _recordGlobal(error, stack));
  final next = _previousPlatformHandler;
  // unguarded: the app's handler. Without one, false keeps the default
  // handling of the error.
  return next == null ? false : next(error, stack);
}

/// Records an error that reached the zone handler of `OodleRum.runApp`.
/// Such an error does not reach the global handlers. An error that a
/// global handler recorded and the app passed on to the zone is not
/// recorded again.
void recordZoneError(Object error, StackTrace stack) {
  if (!(getConfig()?.trackErrors ?? false)) return;
  final seen = _lastRecorded;
  if (seen != null &&
      identical(seen, error) &&
      (identical(_lastRecordedStack, stack) || _lastRecordedStack == null)) {
    _lastRecorded = null;
    _lastRecordedStack = null;
    return;
  }
  addError(error, stackTrace: stack, source: ErrorSource.source);
}

/// Chains the Flutter and the platform error handlers. The handlers that
/// were set before keep their work: the SDK records the error, then
/// calls them.
void installErrorTracking() {
  installHeldTap();
  if (_errorTrackingInstalled) return;
  _previousFlutterHandler = FlutterError.onError;
  _ourFlutterHandler = _onFlutterError;
  FlutterError.onError = _ourFlutterHandler;
  final dispatcher = PlatformDispatcher.instance;
  _previousPlatformHandler = dispatcher.onError;
  _ourPlatformHandler = _onPlatformError;
  dispatcher.onError = _ourPlatformHandler;
  _errorTrackingInstalled = true;
}

/// Puts the previous handlers back, when nothing replaced the SDK's
/// handlers since. A handler that the app set after the SDK stays.
void uninstallErrorTracking() {
  if (!_errorTrackingInstalled) return;
  if (FlutterError.onError == _ourFlutterHandler) {
    FlutterError.onError = _previousFlutterHandler;
  }
  final dispatcher = PlatformDispatcher.instance;
  if (dispatcher.onError == _ourPlatformHandler) {
    dispatcher.onError = _previousPlatformHandler;
  }
  _previousFlutterHandler = null;
  _previousPlatformHandler = null;
  _ourFlutterHandler = null;
  _ourPlatformHandler = null;
  _errorTrackingInstalled = false;
}

// --- Console ---

final RegExp _errorWords = RegExp(
  r'\b(error|exception|fatal|failed|failure)\b',
  caseSensitive: false,
);
final RegExp _warnWords = RegExp(r'\b(warn|warning)\b', caseSensitive: false);

/// A zone value that marks the SDK's own printing of a line that it has
/// already seen (a `debugPrint` line goes on to `print`).
final Object _quietKey = Object();

bool _inConsole = false;
bool _consoleInstalled = false;
DebugPrintCallback? _originalDebugPrint;
DebugPrintCallback? _ourDebugPrint;

bool _trackConsole() => getConfig()?.trackConsole ?? false;

void _recordConsole(String level, String text) {
  if (_inConsole || _inErrorHandler || text.startsWith(logPrefix)) return;
  _inConsole = true;
  try {
    // A log line is not user activity.
    emit({
      'event_type': 'console',
      'console_level': level,
      'console_message': _clip(text, _maxConsoleChars),
    }, activity: false);
  } finally {
    _inConsole = false;
  }
}

/// The level of a line, from its words, or null for a line without error
/// or warning words.
String? consoleLevelOf(String line) {
  if (_errorWords.hasMatch(line)) return 'error';
  if (_warnWords.hasMatch(line)) return 'warn';
  return null;
}

/// A `print` line is recorded when it has error or warning words: apps
/// and libraries print much that is not a problem.
void _onPrint(String line) {
  if (!_trackConsole()) return;
  final level = consoleLevelOf(line);
  if (level != null) _recordConsole(level, line);
}

/// A `debugPrint` line is the app's log line, and is always recorded.
void _onDebugPrint(String? message) {
  if (!_trackConsole() || message == null) return;
  _recordConsole(consoleLevelOf(message) ?? 'log', message);
}

void _debugPrintWrapper(String? message, {int? wrapWidth}) {
  guardVoid(() => _onDebugPrint(message));
  final original = _originalDebugPrint ?? debugPrintThrottled;
  // The default debugPrint writes with print. The line is recorded
  // already, so print in this zone does not record it again.
  // unguarded: the app's debugPrint.
  Zone.current
      .fork(zoneValues: {_quietKey: true})
      .run(() => original(message, wrapWidth: wrapWidth));
}

/// Records `debugPrint` lines. The SDK's own log lines start with
/// [logPrefix], and are not recorded.
void installConsoleTracking() {
  if (_consoleInstalled) return;
  // The function that was set before, so the app's own debugPrint and the
  // SDK logger keep working through it.
  _originalDebugPrint = debugPrint;
  _ourDebugPrint = _debugPrintWrapper;
  debugPrint = _ourDebugPrint!;
  _consoleInstalled = true;
}

void uninstallConsoleTracking() {
  if (!_consoleInstalled) return;
  if (debugPrint == _ourDebugPrint && _originalDebugPrint != null) {
    debugPrint = _originalDebugPrint!;
  }
  _originalDebugPrint = null;
  _ourDebugPrint = null;
  _consoleInstalled = false;
}

/// Runs [body] in a zone that records `print` lines as console events,
/// and records `debugPrint` lines when console tracking is on. The line
/// goes on to the zone above as before.
R runWithConsoleTracking<R>(R Function() body) {
  final spec = guard<ZoneSpecification?>(() {
    if (_trackConsole()) installConsoleTracking();
    return ZoneSpecification(
      print: (self, parent, zone, line) {
        if (zone[_quietKey] != true) guardVoid(() => _onPrint(line));
        // unguarded: the app's print goes on as without the SDK.
        parent.print(zone, line);
      },
    );
  }, null);
  if (spec == null) return body();
  // unguarded: the app's code.
  return runZoned(body, zoneSpecification: spec);
}

// --- Crash from the previous run, and native stalls ---

/// Sends the native crash that ended the last run, on the session it
/// happened in. [pending] is the crash when init() read it already, at
/// the same time as its other native calls.
Future<void> reportPendingCrash([Future<NativeCrash?>? pending]) async {
  final crash = await (pending ?? native.consumePendingCrash());
  if (crash == null) return;
  final last = loadLastContext();
  if (last != null && !last.sampled) return;
  final user = last?.user;
  String userField(String key) {
    final v = user?[key];
    return v == null || v == '' ? '' : v.toString();
  }

  final fields = staticFields();
  final lastVersion = last?.version ?? '';
  final lastBuild = (last?.appBuildId ?? '').isNotEmpty
      ? last!.appBuildId
      : (last?.appBuild ?? '').isNotEmpty
      ? last!.appBuild!
      : appBuild();
  emitRaw({
    ...fields,
    'service_version': lastVersion.isNotEmpty
        ? lastVersion
        : fields['service_version'],
    'app_build_id': lastBuild,
    'session_id': last?.sessionId ?? '',
    'user_id': userField('id'),
    'user_name': userField('name'),
    'user_email': userField('email'),
    'user_status': user != null ? 'identified' : 'anonymous',
    'timestamp': isoTime(crash.timestamp > 0 ? crash.timestamp : nowMs()),
    'app_screen_name': last?.appScreenName ?? '',
    'view_id': last?.viewId ?? '',
    'tags': last?.tags ?? const <String, String>{},
    'event_type': 'error',
    'exception_message': _clip(
      crash.message.isNotEmpty ? crash.message : crash.type,
      _maxMessageChars,
    ),
    'exception_type': crash.type,
    'exception_stacktrace': _clip(crash.stack, _maxStackChars),
    // An ANR or a hang that ended the app counts as a crash too.
    'error_source': crash.source == 'anr' || crash.source == 'app_hang'
        ? crash.source
        : ErrorSource.native,
    'error_is_crash': 1,
    'error_handling': 'unhandled',
  });
}

/// Turns ANR and hang records from the native watchdog into error events.
/// A blocked main thread is not user activity: it neither keeps a session
/// open nor starts one.
Future<void> drainNativeEvents() async {
  final events = await native.drainNativeEvents();
  for (final e in events) {
    guardVoid(() => _emitNativeEvent(e));
  }
}

void _emitNativeEvent(NativeEvent e) {
  if (e.type == 'anr' || e.type == 'app_hang') {
    final anr = e.type == 'anr';
    final duration = e.durationMs ?? 0;
    final message = e.message ?? '';
    emit({
      'event_type': 'error',
      'timestamp': isoTime(e.timestamp),
      'exception_message': message.isNotEmpty
          ? message
          : anr
          ? 'Application Not Responding: main thread blocked for $duration ms'
          : 'App hang: main thread blocked for $duration ms',
      'exception_type': anr ? 'ANR' : 'AppHang',
      'exception_stacktrace': _clip(e.stack ?? '', _maxStackChars),
      'error_source': e.type,
      'error_is_crash': 0,
      'error_handling': 'unhandled',
      'long_task_duration_ms': duration,
    }, activity: false);
  } else if (e.type == 'memory_warning') {
    final message = e.message ?? '';
    emit({
      'event_type': 'error',
      'timestamp': isoTime(e.timestamp),
      'exception_message': message.isNotEmpty ? message : 'Memory warning',
      'exception_type': 'MemoryWarning',
      'error_source': ErrorSource.native,
      'error_is_crash': 0,
    }, activity: false);
  }
}

/// Test hook.
void resetErrors() {
  uninstallErrorTracking();
  uninstallConsoleTracking();
  _inConsole = false;
  _inErrorHandler = false;
  _lastRecorded = null;
  _lastRecordedStack = null;
}
