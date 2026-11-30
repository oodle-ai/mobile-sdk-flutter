import 'package:flutter/widgets.dart';

import '../core/clock.dart';
import '../core/guard.dart';
import '../events/actions.dart';
import '../events/held_tap.dart';
import '../replay/recorder.dart';

/// Put above the app (above `MaterialApp`): it records taps and touches,
/// and is the root of the session replay.
///
/// It listens to each pointer with a translucent [Listener], and never
/// takes part in the gesture arena, so it does not change how any touch
/// is handled.
class OodleRumApp extends StatefulWidget {
  const OodleRumApp({super.key, required this.child});
  final Widget child;

  @override
  State<OodleRumApp> createState() => _OodleRumAppState();
}

class _OodleRumAppState extends State<OodleRumApp> {
  /// The pointers that are down now.
  final Set<int> _down = {};

  /// The first pointer of the current touch, which the replay follows.
  int? _primary;

  /// The start of a touch that can still be a tap. A second finger turns
  /// the gesture into a pinch, not a tap.
  ({int pointer, TouchPoint point})? _start;

  /// The element that this state gave as the replay root.
  Element? _root;

  @override
  void initState() {
    super.initState();
    guardVoid(() {
      installHeldTap();
      final root = _root = context as Element;
      setReplayRoot(root);
    });
  }

  @override
  void dispose() {
    // When the widget above changes, a new OodleRumApp mounts before this
    // one goes. The root is then the new element, and must stay: cleared
    // here, the replay would stop until the app starts again.
    final root = _root;
    if (root != null) guardVoid(() => releaseReplayRoot(root));
    super.dispose();
  }

  TouchPoint _point(PointerEvent e) =>
      TouchPoint(e.position.dx, e.position.dy, nowMs());

  void _onDown(PointerDownEvent e) {
    _down.add(e.pointer);
    final p = _point(e);
    if (_down.length == 1) {
      _primary = e.pointer;
      _start = (pointer: e.pointer, point: p);
      recordTouchStart(p.x, p.y);
    } else {
      _start = null;
    }
  }

  void _onMove(PointerMoveEvent e) {
    if (e.pointer != _primary) return;
    recordTouchMove(e.position.dx, e.position.dy);
  }

  void _onUp(PointerUpEvent e) {
    final single = _down.length <= 1;
    _down.remove(e.pointer);
    if (e.pointer != _primary) return;
    _primary = null;
    final p = _point(e);
    final s = _start;
    _start = null;
    final tap = s != null && s.pointer == e.pointer && single;
    if (tap && mounted) {
      guardVoid(() => touchEnded(context as Element, s.point, p));
    }
    recordTouchEnd(p.x, p.y, tap: tap);
  }

  void _onCancel(PointerCancelEvent e) {
    _down.remove(e.pointer);
    if (e.pointer != _primary) return;
    _primary = null;
    _start = null;
    recordTouchEnd(e.position.dx, e.position.dy, tap: false);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: guarded1(_onDown),
      onPointerMove: guarded1(_onMove),
      onPointerUp: guarded1(_onUp),
      onPointerCancel: guarded1(_onCancel),
      child: widget.child,
    );
  }
}

/// Names the taps on its child: `Button(<name>)`. The name is set by the
/// app developer, so it is sent also where the replay masks text.
class OodleActionName extends StatelessWidget {
  const OodleActionName({super.key, required this.name, required this.child});
  final String name;
  final Widget child;
  @override
  Widget build(BuildContext context) => child;
}
