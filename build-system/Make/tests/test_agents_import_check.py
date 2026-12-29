"""Tests for AgentsImportCheck.

Run: python3 -m unittest discover -s build-system/Make/tests -v
"""

import os
import shutil
import sys
import tempfile
import unittest

MAKE = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')
sys.path.insert(0, MAKE)

import AgentsImportCheck  # noqa: E402

ROOT = 'submodules/AgentsClient/'


class CheckTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.root)

    def errors(self, path, text):
        """The problems of a tree with just this file."""
        full = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, 'w', encoding='utf-8') as f:
            f.write(text)
        errors = AgentsImportCheck.check(self.root, use_git=False)
        os.remove(full)
        return errors

    def test_forbidden_imports_fail_in_every_base_module(self):
        for module in ('AgentsProtocol', 'AgentsConnection', 'AgentsStore', 'AgentsAddedLater'):
            for line in ('import TelegramCore', 'import Postbox', 'import MtProtoKit', 'import AgentsUI',
                         '@testable import Postbox', 'internal import struct TelegramCore.Peer', 'import Postbox;'):
                errors = self.errors(ROOT + module + '/Sources/File.swift', 'import Foundation\n' + line + '\n')
                self.assertEqual(len(errors), 1, (module, line))
                self.assertIn(module + '/Sources/File.swift:2: imports ', errors[0])

    def test_tests_and_tools_count_too(self):
        self.assertEqual(len(self.errors(ROOT + 'AgentsStore/Tests/File.swift', 'import Postbox\n')), 1)
        self.assertEqual(len(self.errors(ROOT + 'AgentsConnection/Check/Sources/main.swift', 'import Postbox\n')), 1)

    def test_other_imports_pass(self):
        text = 'import Foundation\nimport AgentsProtocol\nimport CryptoKit\nimport PostboxLike\n' \
               '// import Postbox\n/*\nimport TelegramCore\n*/\nlet s = """\nimport Postbox\n"""\n'
        self.assertEqual(self.errors(ROOT + 'AgentsStore/Sources/File.swift', text), [])

    def test_modules_inside_telegrams_ui_are_exempt(self):
        for module in ('AgentsUI', 'AgentsChatList'):
            self.assertEqual(self.errors(ROOT + module + '/Sources/File.swift', 'import TelegramCore\n'), [])
            self.assertEqual(self.errors(ROOT + module + '/BUILD', 'x(deps = ["//submodules/Postbox:Postbox"])\n'), [])

    def test_other_modules_are_out_of_scope(self):
        self.assertEqual(self.errors('submodules/ChatListUI/Sources/File.swift', 'import Postbox\n'), [])

    def test_a_dependency_on_the_rest_of_the_repository_fails(self):
        # Also one that is not Telegram's core itself: it may depend on it.
        for label in ('//submodules/Postbox:Postbox', '//submodules/TelegramPresentationData', '@//submodules/Postbox',
                      '@@//submodules/Postbox', '//submodules/AgentsClient/AgentsUI', '//third-party/sqlcipher'):
            text = 'swift_library(\n    name = "A",\n    deps = [\n        "{}",\n    ],\n)\n'.format(label)
            errors = self.errors(ROOT + 'AgentsStore/BUILD', text)
            self.assertEqual(len(errors), 1, label)
            self.assertIn('AgentsStore/BUILD:4: refers to ' + label, errors[0])

    def test_dependencies_in_a_condition_and_a_variable_fail(self):
        text = 'D = ["//submodules/Postbox"]\nx(deps = select({"@a//b": ["//submodules/TelegramCore"]}) + D)\n'
        self.assertEqual(len(self.errors(ROOT + 'AgentsStore/BUILD.bazel', text)), 2)

    def test_allowed_build_files_pass(self):
        text = '''load("//build-system/bazel-utils:x.bzl", "x")
package(default_visibility = ["//submodules/TelegramUI:__subpackages__"])
# "//submodules/Postbox"
x(
    name = "A",
    srcs = glob(["Sources/**/*.swift"]),
    deps = [":B", "//submodules/AgentsClient/AgentsProtocol", "//submodules/AgentsClient/AgentsProtocol:C", "@crypto//:Crypto"],
    visibility = ["//visibility:public", "//Telegram:__pkg__"],
)
'''
        self.assertEqual(self.errors(ROOT + 'AgentsStore/BUILD', text), [])

    def test_a_build_file_it_cannot_read_fails(self):
        self.assertEqual(len(self.errors(ROOT + 'AgentsStore/BUILD', 'x(deps = [\n')), 1)

    def test_package_paths(self):
        package = '.package(path: "{}"), .package(url: "https://example.com/a.git", exact: "1.0.0"), .target(path: "Sources")'
        for path in ('../AgentsProtocol', '../AgentsConnection'):
            self.assertEqual(self.errors(ROOT + 'AgentsStore/Package.swift', package.format(path)), [])
        for path in ('../../Postbox', '../AgentsUI', '../..', '/tmp/Postbox'):
            self.assertEqual(len(self.errors(ROOT + 'AgentsStore/Package.swift', package.format(path))), 1, path)


class RepositoryTests(unittest.TestCase):
    ROOT = os.path.abspath(os.path.join(MAKE, '..', '..'))

    def test_this_repository_passes(self):
        self.assertEqual(AgentsImportCheck.check(self.ROOT), [])

    def test_every_base_module_is_read(self):
        read = AgentsImportCheck.files(self.ROOT)
        for module in ('AgentsProtocol', 'AgentsConnection', 'AgentsStore'):
            for name in ('BUILD', 'Package.swift'):
                self.assertIn(ROOT + module + '/' + name, read)
            self.assertTrue(any(path.startswith(ROOT + module + '/Sources/') for path in read))


if __name__ == '__main__':
    unittest.main()
