- **On the JIT, an instance whose instantiation fails after its start function
  ran is kept until its store is deleted, as the interpreter keeps it.**
  Before, it was freed at once, and calling one of its functions from an
  instance the start had handed it to could end the process.
