load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

# The local cache of agent sessions. Foundation only, and never TelegramCore, Postbox or MtProtoKit.
swift_library(
    name = "AgentsStore",
    module_name = "AgentsStore",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    deps = [
        "//submodules/AgentsClient/AgentsProtocol",
    ],
    visibility = [
        "//visibility:public",
    ],
)

# Host (macOS) test. `swift test` in this folder runs the same tests, on Linux too.
# Run with `./build-input/bazel-9.2.0-darwin-arm64 test //submodules/AgentsClient/AgentsStore:AgentsStoreTests`.
swift_test(
    name = "AgentsStoreTests",
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    # Read through `#filePath`, which resolves in the runfiles.
    data = ["//submodules/AgentsClient/AgentsProtocol:Recordings"],
    deps = [
        ":AgentsStore",
        "//submodules/AgentsClient/AgentsProtocol",
    ],
)
