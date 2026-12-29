load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

# Pairing with T3 Code servers and one reconnecting connection to each. Never TelegramCore, Postbox or MtProtoKit.
swift_library(
    name = "AgentsConnection",
    module_name = "AgentsConnection",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/AgentsClient/AgentsProtocol:AgentsProtocol",
    ],
    visibility = [
        "//visibility:public",
    ],
)

# Host (macOS) test. `swift test` in this folder runs the same tests, on Linux too.
# Run with `./build-input/bazel-9.2.0-darwin-arm64 test //submodules/AgentsClient/AgentsConnection:AgentsConnectionTests`.
swift_test(
    name = "AgentsConnectionTests",
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        ":AgentsConnection",
        "//submodules/AgentsClient/AgentsProtocol:AgentsProtocol",
    ],
)
