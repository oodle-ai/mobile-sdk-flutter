/// The replay privacy level of a subtree, set with `OodlePrivacy`.
enum PrivacyLevel {
  /// The subtree is replaced by a "Hidden" placeholder.
  hidden,

  /// Text in the subtree is masked.
  mask,

  /// Text in the subtree is recorded, except sensitive inputs.
  allow,
}

/// The wire name of a level, as in the wireframe `pv` field.
String privacyLevelName(PrivacyLevel level) => level.name;
