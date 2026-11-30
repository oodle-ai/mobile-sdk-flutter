// STUB(B1)
import 'view_state.dart';

void startView(String key, {String? name, Map<String, Object?>? attributes}) {}
void stopView([String? key]) {}
ViewInfo? getActiveView() => null;
void reportViewLoaded({bool overwrite = false}) {}
void reportAppFullyDisplayed() {}
void addViewAttributes(Map<String, Object?> attributes) {}
void onViewStart(void Function(ViewInfo view) fn) {}
void flushActiveView() {}
void pauseViews() {}
void resumeViews() {}
