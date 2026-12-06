- **A name lookup with more than 32 addresses returns** (#814). WASI 0.3
  `resolve-addresses` and the `wasi:http` send stopped at the 33rd address;
  now every address is returned. An `Io` that cannot run the lookup as a
  concurrent task answers a name with `other` (`resolve-addresses`) or
  `internal-error` (`wasi:http`); an IP literal still answers.
