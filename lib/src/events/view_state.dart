/// The screen on display. It is kept apart from `views.dart`, so the
/// event context can read it without an import cycle.
library;

class ViewInfo {
  ViewInfo({
    required this.id,
    required this.key,
    required this.name,
    required this.startMs,
    this.url = '',
    this.path = '',
  });
  final String id;
  final String key;
  final String name;
  final int startMs;

  /// `app://<service>/<Screen>` (`viewUrlFor`).
  final String url;
  final String path;
}

ViewInfo? _current;
String _previousName = '';

void setCurrentViewInfo(ViewInfo? next) {
  final c = _current;
  if (c != null && next != null && c.id != next.id) _previousName = c.name;
  _current = next;
}

ViewInfo? getCurrentViewInfo() => _current;

/// The screen shown before the current one (`app_screen_previous_name`).
String getPreviousScreenName() => _previousName;

/// Test hook.
void resetViewInfo() {
  _current = null;
  _previousName = '';
}
