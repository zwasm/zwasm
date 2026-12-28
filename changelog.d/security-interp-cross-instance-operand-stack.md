- **On the interpreter, a frame resumes on its own operands after a call into
  another instance ends in an error.** Before, the callee's values stayed on its
  instance's operand stack: a frame of that instance resuming below, after a
  caught exception, returned a wrong value or aborted the process, and repeated
  trapped calls left the instance refusing every call.
  [GHSA-cmp3-6xgr-jvrj](https://github.com/zwasm/zwasm/security/advisories/GHSA-cmp3-6xgr-jvrj).
