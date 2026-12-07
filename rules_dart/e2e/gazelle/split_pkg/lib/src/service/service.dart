import '../model/order.dart';
import '../model/user.dart';

String run() {
  final u = User('ada');
  return '${u.describe()} ${userJson(u)} ${owner(u)}';
}
