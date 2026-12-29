load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

# T3 Code's wire types and RPC framing. Foundation only, and never TelegramCore, Postbox or MtProtoKit.
swift_library(
    name = "AgentsProtocol",
    module_name = "AgentsProtocol",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
    ],
    visibility = [
        "//visibility:public",
    ],
)

# Also for the tests of the modules built on this one.
filegroup(
    name = "Recordings",
    srcs = glob(["Tests/Fixtures/**"]),
    visibility = [
        "//submodules/AgentsClient:__subpackages__",
    ],
)

# Host (macOS) test. `swift test` in this folder runs the same tests, on Linux too.
# Run with `./build-input/bazel-9.2.0-darwin-arm64 test //submodules/AgentsClient/AgentsProtocol:AgentsProtocolTests`.
swift_test(
    name = "AgentsProtocolTests",
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    # The tests read the recordings (`#filePath` resolves in the runfiles).
    data = [":Recordings"],
    deps = [
        ":AgentsProtocol",
    ],
)
