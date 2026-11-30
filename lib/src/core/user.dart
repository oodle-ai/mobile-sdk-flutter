import 'tags.dart';

/// The user of the app.
class UserInfo {
  const UserInfo({
    required this.id,
    this.name,
    this.email,
    this.extraInfo = const {},
  });

  final String id;
  final String? name;
  final String? email;

  /// Other user attributes. They are sent as `usr.<key>` tags.
  final Map<String, Object?> extraInfo;

  /// The form saved in the context of the last run.
  Map<String, Object?> toJson() => {
    'id': id,
    if (name != null) 'name': name,
    if (email != null) 'email': email,
    for (final e in extraInfo.entries)
      if (e.key != 'id' && e.key != 'name' && e.key != 'email') e.key: e.value,
  };
}

UserInfo? _user;
List<String> _extraKeys = [];

void setUser(UserInfo next) {
  clearUser();
  _user = next;
  final extra = <String, Object?>{};
  next.extraInfo.forEach((k, v) {
    if (k == 'id' || k == 'name' || k == 'email') return;
    if (v == null) return;
    extra['usr.$k'] = v;
  });
  _extraKeys = extra.keys.toList();
  setTags(extra);
}

void clearUser() {
  _user = null;
  for (final k in _extraKeys) {
    removeTag(k);
  }
  _extraKeys = [];
}

UserInfo? getUser() => _user;

Map<String, String> userFields() {
  final u = _user;
  return {
    'user_id': u != null && u.id.isNotEmpty ? u.id : '',
    'user_name': u?.name ?? '',
    'user_email': u?.email ?? '',
    'user_status': u != null ? 'identified' : 'anonymous',
  };
}

/// Test hook.
void resetUser() {
  _user = null;
  _extraKeys = [];
}
