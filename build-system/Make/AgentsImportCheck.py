#!/usr/bin/env python3
"""Keeps the agent sessions' base modules independent of Telegram.

What an agent session holds must never mix with Telegram's data (docs/agents-client/architecture.md, "Main decisions").
So every module in submodules/AgentsClient/ may depend on nothing of this repository but other such modules, except for
the ones that draw inside Telegram's UI (TELEGRAM_SIDE). A new module is a base module unless it is added there.

Of each base module this fails on:

- a Swift file that imports one of FORBIDDEN_MODULES or a module of TELEGRAM_SIDE;
- a label of this repository in a BUILD file that is outside the base modules, which catches every other module and what
  it would bring along. `load` and visibility do not count, nor do external repositories (`@name//...`);
- a path in a Package.swift that leads outside the base modules. Packages from a URL are fine.

Make.py runs this before `build` and `test`, and its tests run it on this repository. To run it alone:
    python3 build-system/Make/AgentsImportCheck.py [repository root]
"""

import ast
import os
import posixpath
import re
import subprocess
import sys

from PostboxImportCheck import strip_comments_and_strings

SCAN_ROOT = 'submodules/AgentsClient/'

# They show agent sessions inside Telegram's screens, so they need its modules.
TELEGRAM_SIDE = ('AgentsUI', 'AgentsChatList')

FORBIDDEN_MODULES = ('TelegramCore', 'Postbox', 'MtProtoKit', 'TelegramApi') + TELEGRAM_SIDE

BUILD_FILE_NAMES = ('BUILD', 'BUILD.bazel')

VISIBILITY_ARGUMENTS = ('visibility', 'default_visibility')

_IMPORT_RE = re.compile(
    r'^[ \t]*'
    r'(?:@[A-Za-z_]\w*(?:\([^)\n]*\))?[ \t]+)*'
    r'(?:(?:public|package|internal|fileprivate|private)[ \t]+)?'
    r'import[ \t]+'
    r'(?:(?:class|struct|enum|protocol|typealias|func|var|let)[ \t]+)?'
    r'(' + '|'.join(FORBIDDEN_MODULES) + r')(?=[.\s;/]|$)',
    re.MULTILINE,
)

_PACKAGE_PATH_RE = re.compile(r'\bpath[ \t]*:\s*"([^"\n]*)"')


def is_in_base_module(path):
    """Whether a path relative to the repository is in a base module, or is one."""
    if not path.startswith(SCAN_ROOT):
        return False
    module = path[len(SCAN_ROOT):].split('/')[0]
    return module != '' and module not in TELEGRAM_SIDE


def _line(text, position):
    return text.count('\n', 0, position) + 1


def _swift_problems(path, text):
    for match in _IMPORT_RE.finditer(strip_comments_and_strings(text)):
        yield _line(text, match.start(1)), 'imports ' + match.group(1)


def _package_problems(path, text):
    for match in _PACKAGE_PATH_RE.finditer(text):
        # A path in a comment is reported too: better than telling a `//` in a URL from one.
        if not is_in_base_module(posixpath.normpath(posixpath.join(posixpath.dirname(path), match.group(1)))):
            yield _line(text, match.start(1)), 'uses the path ' + match.group(1)


def _strings(node):
    """Every string in a parsed BUILD file but those of `load` and of visibility."""
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        yield node
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == 'load':
        return
    for child in ast.iter_child_nodes(node):
        if not (isinstance(child, ast.keyword) and child.arg in VISIBILITY_ARGUMENTS):
            yield from _strings(child)


def _build_problems(path, text):
    try:
        tree = ast.parse(text)  # Starlark's syntax is a subset of Python's.
    except SyntaxError as error:
        yield error.lineno or 1, 'cannot be parsed'
        return
    for node in _strings(tree):
        # `@//` and `@@//` are this repository too.
        label = node.value.lstrip('@') if node.value.startswith(('@//', '@@//')) else node.value
        if label.startswith('//') and not is_in_base_module(label[2:].split(':')[0]):
            yield node.lineno, 'refers to ' + node.value


def _problems(path):
    name = posixpath.basename(path)
    if name == 'Package.swift':
        return _package_problems
    if name.endswith('.swift'):
        return _swift_problems
    if name in BUILD_FILE_NAMES:
        return _build_problems
    return None


def _git_paths(base_path):
    try:
        completed = subprocess.run(
            ['git', 'ls-files', '-z', '--cached', '--others', '--exclude-standard', '--', SCAN_ROOT],
            cwd=base_path, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    return [path for path in completed.stdout.decode('utf-8', 'surrogateescape').split('\0') if path]


def _walked_paths(base_path):
    paths = []
    for directory, subdirectories, filenames in os.walk(os.path.join(base_path, SCAN_ROOT)):
        # `.build` holds the packages that SwiftPM downloaded.
        subdirectories[:] = sorted(name for name in subdirectories if not name.startswith('.'))
        for name in filenames:
            paths.append(os.path.relpath(os.path.join(directory, name), base_path).replace(os.sep, '/'))
    return paths


def files(base_path, use_git=None):
    """The files of the base modules that this check reads."""
    if use_git is None:
        use_git = os.path.exists(os.path.join(base_path, '.git'))
    paths = _git_paths(base_path) if use_git else None
    if paths is None:
        paths = _walked_paths(base_path)
    return sorted(path for path in set(paths)
                  if is_in_base_module(path) and _problems(path) and os.path.isfile(os.path.join(base_path, path)))


def check(base_path, use_git=None):
    """Every problem found, one printable line each. An empty list means the check passed."""
    errors = []
    for path in files(base_path, use_git=use_git):
        with open(os.path.join(base_path, path), 'rb') as f:
            text = f.read().decode('utf-8', 'replace')
        errors += ['{}:{}: {}. The agent sessions\' base modules may use only each other of this repository; what needs '
                   'Telegram\'s code belongs in {}.'.format(path, line, problem, ' or '.join(TELEGRAM_SIDE))
                   for line, problem in _problems(path)(path, text)]
    return errors


def _emit(line):
    encoding = getattr(sys.stderr, 'encoding', None) or 'ascii'
    sys.stderr.write(line.encode(encoding, 'backslashreplace').decode(encoding) + '\n')


def run(base_path):
    """Print any problems to stderr and return the exit status (0 means the check passed)."""
    errors = check(base_path)
    if not errors:
        return 0
    _emit('AgentsImportCheck: {} problem(s):'.format(len(errors)))
    for error in errors:
        _emit('  ' + error)
    return 1


if __name__ == '__main__':
    sys.exit(run(sys.argv[1] if len(sys.argv) > 1 else os.getcwd()))
