import 'package:flutter/foundation.dart';

/// SDK console output level.
enum Verbosity { debug, warn, error, none }

const String logPrefix = '[oodle_rum_flutter]';

Verbosity _level = Verbosity.warn;

void setVerbosity(Verbosity? v) {
  _level = v ?? Verbosity.warn;
}

/// The SDK writes with debugPrint and not with print, so its own lines do
/// not come back to the console tracker as app events.
class Logger {
  const Logger();

  void debug(Object? message, [Object? error]) {
    if (_level.index <= Verbosity.debug.index) _write('debug', message, error);
  }

  void warn(Object? message, [Object? error]) {
    if (_level.index <= Verbosity.warn.index) _write('warn', message, error);
  }

  void error(Object? message, [Object? error]) {
    if (_level.index <= Verbosity.error.index) _write('error', message, error);
  }

  void _write(String level, Object? message, Object? error) {
    try {
      debugPrint(
        '$logPrefix $level: $message${error == null ? '' : ' $error'}',
      );
    } catch (_) {
      // A log call must never throw into SDK or app code.
    }
  }
}

const Logger logger = Logger();
