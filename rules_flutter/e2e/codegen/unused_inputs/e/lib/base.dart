/// A super class whose const constructor gives [value] its value.
class Base {
  /// Creates a [Base].
  const Base();

  /// The value a constant of a subclass keeps.
  // The field initializer is the shape under test: a dependant's constant
  // keeps what it evaluates to.
  // ignore: avoid_field_initializers_in_const_classes
  final int value = 42;
}
