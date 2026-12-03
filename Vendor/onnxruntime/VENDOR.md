# ONNX Runtime 1.24.2, vendored

Upstream `github.com/microsoft/onnxruntime-swift-package-manager` and
`download.onnxruntime.ai` stopped resolving around 2026-11-17 (both measured
"Repository not found" / no connection here on 2026-11-25). Community mirrors
exist; none is used, because the removal was reportedly over a supply-chain
incident and a mirror is somebody else's bytes.

What is here, and where it came from:

- `objectivec/` and `LICENSE`: the package's own files at 1.24.2,
  b7fb7f7dea8a2469e6335d95a61b8f36d0dc83b2, from SwiftPM's clone in
  `~/moe-release/.build/repositories/` — unchanged, minus `test/` and
  `docs/`.
- `onnxruntime-1.24.2-macos.xcframework.zip`: made from
  `pod-archive-onnxruntime-c-1.24.2.zip` in SwiftPM's artifact cache
  (fetched 2026-11-12, before the removal). Its SHA-256 was
  `f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54`, the
  checksum Microsoft's own Package.swift pinned. The `ios-arm64` and
  `ios-arm64_x86_64-simulator` slices were deleted and their entries dropped
  from the xcframework's Info.plist; the macOS slice is byte-for-byte the
  archive's. Rezipped with `zip -qry`. SHA-256 of the result:
  `993b077050effcfd46db5518e80b66a16e15e9423348b1e3b1732a4df4e554c0`.

Checked: a clean `swift build` with no SwiftPM cache resolves and links, and
`Moe --turn-score` gives the installed app's exact Smart Turn
probabilities (0.988007 / 0.006176 on two `say` clips).
`scripts/test-vendor-ort.sh` fails if the archive's hash changes or a
remote ORT package comes back into Package.swift.
