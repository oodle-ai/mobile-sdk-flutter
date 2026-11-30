// STUB(B2)
import 'package:flutter/widgets.dart';

/// Put above the app (above `MaterialApp`): it records taps and touches,
/// and is the root of the session replay.
class OodleRumApp extends StatelessWidget {
  const OodleRumApp({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => child;
}

/// Names the taps on its child.
class OodleActionName extends StatelessWidget {
  const OodleActionName({super.key, required this.name, required this.child});
  final String name;
  final Widget child;
  @override
  Widget build(BuildContext context) => child;
}
