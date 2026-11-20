// swift-tools-version: 6.0
import PackageDescription

/// Backbone: XNNPACK (CPU, int8). The published MLX programs (v1.0.0) were exported for
/// Software Mansion's ExecuTorch 1.4.1 fork and fail to execute on upstream 1.5/1.6
/// (`scatter_add_axis` op-order mismatch), so the MLX delegate is not linked.
/// Codec: Core ML (inside .pte) via backend_coreml.
///
/// ExecuTorch registers its backends and kernels from static initializers, so every
/// object in their static archives has to be linked or loading a program fails with
/// "backend not registered" / "missing operator". Executables in this package link
/// with `-all_load`; an app embedding ReverbKit sets the same in OTHER_LDFLAGS.
let package = Package(
    name: "ReverbKit",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "ReverbKit", targets: ["ReverbKit"]),
        .executable(name: "reverb-cli", targets: ["reverb-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/pytorch/executorch.git", branch: "swiftpm-1.6.0"),
    ],
    targets: [
        .target(
            name: "ReverbKit",
            dependencies: [
                .product(name: "executorch", package: "executorch"),
                .product(name: "backend_coreml", package: "executorch"),
                .product(name: "backend_xnnpack", package: "executorch"),
                .product(name: "kernels_optimized", package: "executorch"),
                .product(name: "kernels_quantized", package: "executorch"),
            ],
            resources: [
                .copy("Resources/tokenizer.json"),
                .copy("Resources/voices"),
            ]
        ),
        .executableTarget(
            name: "reverb-cli",
            dependencies: ["ReverbKit", .product(name: "executorch", package: "executorch")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-all_load"])]
        ),
        .testTarget(
            name: "ReverbKitTests",
            dependencies: ["ReverbKit"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-all_load"])]
        ),
    ]
)
