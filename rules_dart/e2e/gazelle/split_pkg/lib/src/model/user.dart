import '../core/ids.dart';
import '../core/text.dart';
import 'order.dart';

part 'user_json.dart';

class User {
  User(this.name) : id = nextId(0);

  final int id;
  final String name;

  String describe() => '${label(name)} #$id has ${orderCount()} order';
}
