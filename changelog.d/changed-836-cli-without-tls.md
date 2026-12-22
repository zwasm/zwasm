- **The `zwasm` CLI no longer carries std's TLS client** (#836). The outgoing
  `wasi:http` client sends `http` only, so the code was never reached. The
  stripped ReleaseSmall binary on x86_64 Linux is 11.5% smaller (2.36 MB to
  2.09 MB). A Zig embedder sets `http_disable_tls` in its own root file.
