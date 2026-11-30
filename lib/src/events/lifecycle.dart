/// The app going to the background and coming back.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/config.dart';
import '../core/context.dart';
import '../core/guard.dart';
import '../core/logger.dart';
import '../core/native.dart';
import '../core/session.dart';
import '../core/timers.dart';
import '../core/transport.dart';
import 'emit.dart';
import 'errors.dart' as errors;
import 'longtasks.dart' as longtasks;
import 'views.dart';

/// How often ANR and hang records are collected from native code.
const int nativeDrainMs = 5000;

/// The longest time that the SDK keeps the app running in the background
/// for its uploads (iOS). The system gives about 30 s; a task that is not
/// ended in time makes the system end the app.
const int backgroundTaskMaxMs = 25000;

/// Steps of the app that the lifecycle runs in its order.
class LifecycleHooks {
  const LifecycleHooks({this.onBackground, this.onForeground});
  final void Function()? onBackground;
  final void Function(bool newSession)? onForeground;
}

class _Observer with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    guardVoid(() => onAppLifecycleState(state));
  }
}

_Observer? _observer;
Timer? _drainTimer;
bool _foreground = true;
LifecycleHooks _hooks = const LifecycleHooks();
int _backgroundTaskId = -1;

bool isForeground() => _foreground;

/// The app state field of the OpenTelemetry `device.app.lifecycle` event
/// (`android.app.state` or `ios.app.state`). The collector maps the state
/// to the visibility that the replay player shows.
String _appStateField() =>
    platformOS() == 'ios' ? 'ios_app_state' : 'android_app_state';

void _drain() {
  guardFuture(errors.drainNativeEvents());
}

/// The native records (ANRs, hangs) arrive through an async channel
/// call, after the flush and the outbox write of the way to the
/// background. So they get a flush and a write of their own when they
/// arrive. Without it, a record that native code gave up is lost when the
/// OS ends the app in the background.
void _drainToBackground() {
  guardFuture(
    errors.drainNativeEvents().whenComplete(() {
      if (_foreground) return;
      guardVoid(flush);
      guardVoid(() => persistOutbox(sync: true));
    }),
  );
}

void _startDrain() {
  if (_drainTimer != null) return;
  _drainTimer = runEvery(const Duration(milliseconds: nativeDrainMs), _drain);
}

void _stopDrain() {
  _drainTimer?.cancel();
  _drainTimer = null;
}

/// Asks the system for time to finish the uploads (iOS). The task ends
/// when no body waits for an answer, or after [backgroundTaskMaxMs].
void _beginBackgroundTask() {
  guardFuture(
    sdkZone.run(() async {
      final id = await native.beginBackgroundTask();
      if (id < 0) return;
      if (_foreground) {
        // The app came back before the answer.
        await native.endBackgroundTask(id);
        return;
      }
      _backgroundTaskId = id;
      final done = Completer<void>();
      final timer = runLater(
        const Duration(milliseconds: backgroundTaskMaxMs),
        () {
          if (!done.isCompleted) done.complete();
        },
      );
      guardFuture(
        whenSendsSettled().then((_) {
          if (!done.isCompleted) done.complete();
        }),
      );
      await done.future;
      timer.cancel();
      _endBackgroundTask(id);
    }),
  );
}

void _endBackgroundTask(int id) {
  if (_backgroundTaskId != id) return;
  _backgroundTaskId = -1;
  guardFuture(native.endBackgroundTask(id));
}

/// Each step runs in a guard of its own: a step that fails does not stop
/// the steps after it. The last step writes the outbox, which must run.
void _toBackground() {
  if (!_foreground) return;
  _foreground = false;
  guardVoid(longtasks.stopLongTaskTracking);
  guardVoid(_stopDrain);
  guardVoid(_drainToBackground);
  // The open tap goes into the outbox that is written below.
  guardVoid(releaseHeldTap);
  guardVoid(flushActiveView);
  guardVoid(
    () => emit({
      'event_type': 'visibility',
      _appStateField(): 'background',
    }, activity: false),
  );
  guardVoid(pauseViews);
  guardVoid(() => _hooks.onBackground?.call());
  guardVoid(() => saveLastContext(sync: true));
  guardVoid(flushSession);
  // The request for background time goes before the sends, so the system
  // keeps the app running while they wait for their answers.
  guardVoid(_beginBackgroundTask);
  guardVoid(flush);
  // The OS can end a background app without warning, and a backgrounded
  // app can get so little CPU that a write on the I/O threads does not
  // run before that: the events of this moment, sent just now and not
  // answered yet, were then lost. The write is done now, while the UI
  // isolate runs; the app draws no frames in the background.
  guardVoid(() => persistOutbox(sync: true));
}

/// As [_toBackground], each step in a guard of its own.
void _toForeground() {
  if (_foreground) return;
  _foreground = true;
  final task = _backgroundTaskId;
  if (task >= 0) guardVoid(() => _endBackgroundTask(task));
  final newSession = guard(isSessionExpired, false);
  guardVoid(() => guardFuture(refreshConnectivity()));
  // In a new session the hide belongs to the old one, so there is no
  // return to pair it with.
  if (!newSession) {
    guardVoid(
      () => emit({'event_type': 'visibility', _appStateField(): 'foreground'}),
    );
  }
  guardVoid(resumeViews);
  guardVoid(() => _hooks.onForeground?.call(newSession));
  guardVoid(_drain);
  guardVoid(_startDrain);
  guardVoid(longtasks.startLongTaskTracking);
}

/// The lifecycle state of the app changed. Only `paused` (and `detached`)
/// count as leaving: `inactive` and `hidden` come also for the app
/// switcher and system sheets, while the app can still be on screen.
void onAppLifecycleState(AppLifecycleState state) {
  logger.debug('app state ${state.name}');
  if (!canRecord()) return;
  switch (state) {
    case AppLifecycleState.paused:
    case AppLifecycleState.detached:
      _toBackground();
    case AppLifecycleState.resumed:
      _toForeground();
    case AppLifecycleState.inactive:
    case AppLifecycleState.hidden:
      break;
  }
}

void installLifecycle(LifecycleHooks hooks) {
  _hooks = hooks;
  if (_observer != null) return;
  final binding = WidgetsBinding.instance;
  final state = binding.lifecycleState;
  _foreground =
      state != AppLifecycleState.paused && state != AppLifecycleState.detached;
  final observer = _observer = _Observer();
  binding.addObserver(observer);
  if (_foreground) {
    _startDrain();
    guardVoid(longtasks.startLongTaskTracking);
  }
}

void uninstallLifecycle() {
  final observer = _observer;
  if (observer != null) {
    guardVoid(() => WidgetsBinding.instance.removeObserver(observer));
  }
  _observer = null;
  _stopDrain();
  guardVoid(longtasks.stopLongTaskTracking);
  _hooks = const LifecycleHooks();
  _foreground = true;
  _backgroundTaskId = -1;
}
