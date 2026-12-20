- **The Zig API can attach a debugger to the interpreter, in a build with
  `-Ddebugger`** (#452, ADR-0240). `Engine.attachDebugger` takes a callback
  called before each instruction and one called on a trap; while either runs,
  the guest is stopped and the callback reads frames, locals, operands, memory,
  globals and module bytes across instances. `.abort` ends the call with
  `error.Interrupted`. JIT-backed instances are not seen. In such a build an
  interpreter instance keeps its module's bytes until its Store is deleted. The
  option is off by default, and the default build is unchanged.
