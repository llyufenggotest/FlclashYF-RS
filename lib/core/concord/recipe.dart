/// A profile the Core composes from parts (`ApplySource.compose`).
///
/// Upstream FlClash builds this from its own profile models. FlClashYF applies
/// whole profile files by path, so it only needs the wire shape here; nothing
/// in the app constructs one yet.
abstract interface class Recipe {
  Map<String, Object?> toJson();
}
