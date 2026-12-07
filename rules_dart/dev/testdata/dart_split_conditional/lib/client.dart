import 'stub.dart'
    if (dart.library.io) 'io_impl.dart'
    if (dart.library.html) 'web_impl.dart';
export 'stub.dart' if (dart.library.io) 'io_impl.dart';
