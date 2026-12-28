- **`zwasm serve` frees the instances and memories of the component it
  rebuilds after a handler traps.** Before, each rebuild kept the old build's
  instances, their memories included, until the server stopped, so requests
  that made the handler trap grew the server's memory until it ended. Since
  2.11.0, where `serve` was added.
