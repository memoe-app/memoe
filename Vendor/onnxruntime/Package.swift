// swift-tools-version:5.9
// ONNX Runtime 1.24.2 for macOS, kept here because its upstream is gone.
//
// Microsoft removed github.com/microsoft/onnxruntime-swift-package-manager
// and download.onnxruntime.ai around 2026-11-17 (reportedly after a
// supply-chain incident). This is the package as it was at 1.24.2
// (b7fb7f7dea8a2469e6335d95a61b8f36d0dc83b2): the Objective-C bindings,
// unchanged, and the binary from the pod archive
// pod-archive-onnxruntime-c-1.24.2.zip, whose SHA-256 matched Microsoft's
// published f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54
// (cached by SwiftPM on this Mac on 2026-11-12, before the removal). Only the
// macos-arm64_x86_64 slice is kept; the iOS slices were removed from the
// xcframework and its Info.plist. VENDOR.md records how, and
// scripts/test-vendor-ort.sh checks the archive's hash. MIT (LICENSE).
// Not a third-party mirror: nothing here is fetched.
import PackageDescription

let package = Package(
    name: "onnxruntime",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "onnxruntime", type: .static, targets: ["OnnxRuntimeBindings"]),
    ],
    targets: [
        .target(name: "OnnxRuntimeBindings",
                dependencies: ["onnxruntime"],
                path: "objectivec",
                exclude: ["ReadMe.md", "format_objc.sh",
                          "ort_checkpoint.mm",
                          "ort_checkpoint_internal.h",
                          "ort_training_session_internal.h",
                          "ort_training_session.mm",
                          "include/ort_checkpoint.h",
                          "include/ort_training_session.h",
                          "include/onnxruntime_training.h"],
                cxxSettings: [.define("SPM_BUILD")]),
        .binaryTarget(name: "onnxruntime", path: "onnxruntime-1.24.2-macos.xcframework.zip"),
    ],
    cxxLanguageStandard: .cxx17
)
