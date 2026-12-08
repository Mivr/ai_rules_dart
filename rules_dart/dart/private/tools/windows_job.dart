import 'dart:ffi';

/// A Windows Job Object that kills every process in it when the last handle to
/// it closes.
///
/// Windows has no signals, so ending the launcher (`TerminateProcess` from
/// `bazel run` being stopped, `taskkill`, a CI runner cleaning up) cannot be
/// forwarded to the VM it started: the VM would stay behind, holding its port.
/// The launcher puts itself in a job before it starts the VM; the VM and
/// whatever it starts join the job, and the operating system closes the job's
/// only handle when the launcher dies, for whatever reason, which ends them
/// all.
final class WindowsJob {
  WindowsJob._(this._job, this._info);

  /// Puts the running process in a new job that kills its members on close.
  ///
  /// Throws a [WindowsJobException] naming the call that failed (for example
  /// when an older Windows refuses to nest the job in the caller's own job).
  factory WindowsJob.adoptCurrentProcess() {
    final int job = _createJobObject(0, 0);
    if (job == 0) throw WindowsJobException('CreateJobObjectW');
    final int info = _localAlloc(_lptr, _infoSize);
    if (info == 0) throw WindowsJobException('LocalAlloc');
    final result = WindowsJob._(job, info);
    result._setFlags(_killOnClose, 'SetInformationJobObject (kill on close)');
    if (_assign(job, _currentProcess()) == 0) {
      throw WindowsJobException('AssignProcessToJobObject');
    }
    return result;
  }

  /// `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`.
  static const int _killOnClose = 0x2000;

  /// `JobObjectExtendedLimitInformation`.
  static const int _extendedLimitInformation = 9;

  /// `sizeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)` on 64-bit Windows.
  static const int _infoSize = 144;

  /// Offset of `BasicLimitInformation.LimitFlags` in that structure.
  static const int _limitFlagsOffset = 16;

  /// `LPTR`: `LocalAlloc` zero-initialised fixed memory.
  static const int _lptr = 0x40;

  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

  /// [name] once `kernel32.dll` is known to export it; otherwise a
  /// [WindowsJobException] naming it, so a missing function is reported like
  /// any other failed call and not as the argument error a lookup would throw.
  static String _symbol(String name) {
    if (!_kernel32.providesSymbol(name)) {
      throw WindowsJobException('$name (not exported by kernel32.dll)');
    }
    return name;
  }

  static final int Function(int, int) _createJobObject = _kernel32
      .lookupFunction<IntPtr Function(IntPtr, IntPtr), int Function(int, int)>(
        _symbol('CreateJobObjectW'),
      );
  static final int Function(int, int, int, int) _setInformation = _kernel32
      .lookupFunction<
        Int32 Function(IntPtr, Int32, IntPtr, Uint32),
        int Function(int, int, int, int)
      >(_symbol('SetInformationJobObject'));
  static final int Function(int, int) _assign = _kernel32
      .lookupFunction<Int32 Function(IntPtr, IntPtr), int Function(int, int)>(
        _symbol('AssignProcessToJobObject'),
      );
  static final int Function() _currentProcess = _kernel32
      .lookupFunction<IntPtr Function(), int Function()>(
        _symbol('GetCurrentProcess'),
      );
  static final int Function(int, int) _localAlloc = _kernel32
      .lookupFunction<IntPtr Function(Uint32, IntPtr), int Function(int, int)>(
        _symbol('LocalAlloc'),
      );

  final int _job;
  final int _info;

  /// The job no longer kills its members when it closes: the VM has exited and
  /// the launcher leaves what the program started on purpose as it found it.
  void disarm() => _setFlags(0, 'SetInformationJobObject (disarm)');

  void _setFlags(int flags, String call) {
    Pointer<Uint32>.fromAddress(_info + _limitFlagsOffset).value = flags;
    if (_setInformation(_job, _extendedLimitInformation, _info, _infoSize) ==
        0) {
      throw WindowsJobException(call);
    }
  }
}

/// A Job Object call failed.
final class WindowsJobException implements Exception {
  /// Names the failed Windows call.
  WindowsJobException(this.call);

  /// The Windows API function (and purpose) that returned failure.
  final String call;

  @override
  String toString() => 'WindowsJobException: $call failed';
}
