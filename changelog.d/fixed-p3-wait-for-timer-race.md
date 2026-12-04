- **A WASI 0.3 component that waits on a timer is woken when it comes due**
  (#799). If a timer came due between the scheduler's poll and its next clock
  read, the runner fired it there but did not count it as progress: with no
  other timer armed the run ended with `AsyncDeadlock`, and with one armed
  the event waited for that later deadline.
