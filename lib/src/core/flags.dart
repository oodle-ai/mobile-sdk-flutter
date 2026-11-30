import 'dart:convert';

final Map<String, String> _flags = {};

void addFeatureFlag(String name, Object? value) {
  if (name.isEmpty) return;
  String text;
  if (value is String) {
    text = value;
  } else {
    try {
      text = jsonEncode(value);
    } catch (_) {
      text = value.toString();
    }
  }
  _flags[name] = text;
}

/// The flags, or null when there are none.
Map<String, String>? getFeatureFlags() {
  if (_flags.isEmpty) return null;
  return Map<String, String>.of(_flags);
}

/// Test hook.
void clearFeatureFlags() {
  _flags.clear();
}
