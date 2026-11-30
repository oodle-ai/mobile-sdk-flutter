// Synthetic data in the shape of the Fieldwork One demo. No real
// people, places or orders.

enum Role { driver, dispatcher, admin }

class User {
  const User(this.id, this.name, this.role);
  final String id;
  final String name;
  final Role role;
}

enum OrderStatus {
  scheduled('scheduled'),
  enRoute('en route'),
  done('done');

  const OrderStatus(this.label);
  final String label;
}

class Order {
  const Order(this.id, this.customer, this.window, this.status);
  final String id;
  final String customer;
  final String window;
  final OrderStatus status;
}

class Message {
  const Message(this.id, this.from, this.text);
  final String id;
  final String from;
  final String text;
}

const User demoUser = User('driver-ava', 'Ava Chen', Role.driver);

const List<Order> orders = [
  Order('FW-1042', 'Harbor Environmental', '09:00-10:00', OrderStatus.enRoute),
  Order('FW-1043', 'Northside Clinic', '10:30-11:30', OrderStatus.scheduled),
  Order('FW-1044', 'Bayview Labs', '13:00-14:00', OrderStatus.scheduled),
  Order('FW-1039', 'Pier 7 Storage', '08:00-08:30', OrderStatus.done),
];

const List<Message> messages = [
  Message(
    'm1',
    'Dispatch',
    'FW-1043 asked for a call 10 minutes before arrival.',
  ),
  Message(
    'm2',
    'Dispatch',
    'Gate code for Bayview Labs is in the order notes.',
  ),
];

/// The text of the input that OodlePrivacy hides (screens/comms.dart).
/// scripts/ci/check-collector.mjs fails when a replay holds it.
const String driverNote = 'Gate code 4471';

/// The password that the sign-in form holds (screens/more.dart).
/// scripts/ci/check-collector.mjs fails when a replay holds it.
const String demoPassword = 'fieldwork-pass-2291';

/// An error of the fixture. Its text is its message only, so each SDK
/// reports the same message and the comparison can match them
/// (scripts/compare/parity.mjs).
class FixtureError implements Exception {
  const FixtureError(this.message);
  final String message;
  @override
  String toString() => message;
}
