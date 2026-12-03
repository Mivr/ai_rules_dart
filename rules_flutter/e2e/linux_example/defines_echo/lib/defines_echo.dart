/// A constant folded from another library's environment constants.
library;

import 'package:defines_env/defines_env.dart';

/// `//defines_env`'s define, and whether its defines file defines
/// `DEFCFG_NUM`.
const String defcfgEcho = 'echo:$defcfgFoo:$defcfgHasNum';
