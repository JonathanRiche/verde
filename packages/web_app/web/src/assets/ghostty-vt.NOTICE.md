# ghostty-vt.wasm

Official pre-built libghostty-vt WebAssembly artifact, vendored verbatim.

- Upstream: https://github.com/ghostty-org/ghostty
- Tag: `vt-1.0.2`
- Pin: `573c4a21e02311ae87844af26b6a7a179f82858e`
- Source URL (immutable): https://tip.files.ghostty.org/573c4a21e02311ae87844af26b6a7a179f82858e/ghostty-vt.wasm
- SHA-256: `62210e602d6fac2019937f8d4f4b50a1923a08e33448d57907267f1785c0a9ab`
- Requires WebAssembly SIMD128 (no scalar fallback build).

To bump the pin: replace the commit hash in the URL, verify the new SHA-256,
update this file and the header comment in `../lib/ghostty_vt.ts`, and re-run
the binding's functional test against the new artifact before shipping.

## Licenses

This binary embeds the following third-party works:

- **Ghostty** — MIT License, © Mitchell Hashimoto
  https://github.com/ghostty-org/ghostty/blob/main/LICENSE
- **simdutf** — MIT License (dual MIT/Apache-2.0)
  https://github.com/simdutf/simdutf
- **Google Highway** — Apache License 2.0
  https://github.com/google/highway/blob/master/LICENSE
