import 'config.dart';

Map<String, String> _tags = {};

/// Config tags are the base, not a reset: shared code can call setTags()
/// before init() runs, and an explicit setTags() wins on a key both set.
void initTags(Map<String, String> base) {
  _tags = {...base, ..._tags};
}

void setTags(Map<String, Object?> next) {
  _tags = {..._tags, ...stringifyTags(next)};
}

void removeTag(String key) {
  if (!_tags.containsKey(key)) return;
  final copy = Map<String, String>.of(_tags)..remove(key);
  _tags = copy;
}

/// The tags now. The map is replaced on each change, never changed in
/// place, so an event that holds it keeps the tags of its time.
Map<String, String> getTags() => _tags;

/// Test hook.
void resetTags() {
  _tags = {};
}
