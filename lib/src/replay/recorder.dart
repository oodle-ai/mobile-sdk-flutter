// STUB(B3)
import 'package:flutter/widgets.dart';

import '../core/session.dart';

void initReplay() {}
void syncRecording() {}
void startRecording() {}
void stopRecording() {}
bool isRecording() => false;
String replayIdForEvents() => '';
void onSegmentDropped() {}
void onViewChanged() {}
void onReplaySessionRenew(SessionData? previous) {}
void onReplayBackground() {}
void onReplayForeground() {}
void flushReplay() {}

/// The element under which the walker captures the screen. `OodleRumApp`
/// sets it.
void setReplayRoot(Element? root) {}
bool isOverPrivateArea(double x, double y) => false;
void recordTouchStart(double x, double y) {}
void recordTouchMove(double x, double y) {}
void recordTouchEnd(double x, double y, {required bool tap}) {}
