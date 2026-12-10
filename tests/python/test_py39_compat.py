#!/usr/bin/env python3
#
# tests/python/test_py39_compat.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Static Python 3.9 compatibility: grammar, no post-3.9 stdlib names, no runtime-evaluated PEP 604 unions."""

import ast
import os
import unittest
from pathlib import Path

from support import DOCKER, HERE

# Attribute or name references that do not exist in Python 3.9.
POST_39_NAMES = {
    "pairwise",
    "bit_count",
    "StrEnum",
    "UTC",
    "tomllib",
    "TypeAlias",
    "ParamSpec",
    "Self",
    "TypeGuard",
    "LiteralString",
    "Never",
    "assert_never",
    "ExceptionGroup",
    "BaseExceptionGroup",
    "TaskGroup",
    "aclosing",
    "aiter",
    "anext",
    "stdlib_module_names",
    "EncodingWarning",
    "kw_only",
    "batched",
    "NoDefault",
    "override",
    "process_cpu_count",
    "Required",
    "NotRequired",
    "Unpack",
    "TypeVarTuple",
    "reveal_type",
    "assert_type",
}
POST_39_KEYWORDS = {
    ("dataclass", "slots"),
    ("dataclass", "kw_only"),
    ("zip", "strict"),
    ("dataclass", "match_args"),
    ("open", "encoding_warning"),
}


def python_files():
    for base in (str(Path(DOCKER, "uos_diagnostics")), HERE):
        for root, _, names in os.walk(base):
            for name in names:
                path = str(Path(root, name))
                if name.endswith(".py"):
                    yield path


def annotations(tree):
    for node in ast.walk(tree):
        if isinstance(node, ast.arg) and node.annotation:
            yield node.annotation
        elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.returns:
            yield node.returns
        elif isinstance(node, ast.AnnAssign):
            yield node.annotation


class Python39Test(unittest.TestCase):
    def parse(self, path):
        with Path(path).open(encoding="utf-8") as handle:
            return ast.parse(handle.read(), filename=path, feature_version=(3, 9))

    def test_files_were_found(self):
        self.assertGreater(len(list(python_files())), 20)

    def test_every_file_parses_with_python_39_grammar(self):
        for path in python_files():
            with self.subTest(path=path):
                self.parse(path)

    def test_no_match_statement_or_exception_groups(self):
        for path in python_files():
            tree = self.parse(path)
            for node in ast.walk(tree):
                self.assertNotEqual(type(node).__name__, "Match", path)
                self.assertNotEqual(type(node).__name__, "TryStar", path)

    def test_no_post_39_stdlib_names(self):
        for path in python_files():
            tree = self.parse(path)
            for node in ast.walk(tree):
                name = node.attr if isinstance(node, ast.Attribute) else node.id if isinstance(node, ast.Name) else None
                if name in POST_39_NAMES and not path.endswith("test_py39_compat.py"):
                    self.fail(f"{path}:{node.lineno} uses {name}, which is not available in Python 3.9")
                if isinstance(node, ast.ImportFrom):
                    for alias in node.names:
                        self.assertNotIn(alias.name, POST_39_NAMES, f"{path} imports {alias.name}")
                if isinstance(node, ast.Call):
                    func = node.func.attr if isinstance(node.func, ast.Attribute) else getattr(node.func, "id", "")
                    for keyword in node.keywords:
                        self.assertNotIn((func, keyword.arg), POST_39_KEYWORDS, f"{path}:{node.lineno}")

    def test_no_union_operator_in_annotations(self):
        for path in python_files():
            tree = self.parse(path)
            for annotation in annotations(tree):
                for node in ast.walk(annotation):
                    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr):
                        self.fail(f"{path}:{node.lineno} uses X | Y in an annotation")

    def test_no_future_annotations_import(self):
        for path in python_files():
            tree = self.parse(path)
            for node in ast.walk(tree):
                if isinstance(node, ast.ImportFrom) and node.module == "__future__":
                    self.fail(f"{path} relies on a __future__ import")

    def test_only_standard_library_is_imported(self):
        local = {"uos_diagnostics", "support", "checks"}
        stdlib = {
            "ast",
            "collections",
            "contextlib",
            "dataclasses",
            "datetime",
            "enum",
            "glob",
            "io",
            "ipaddress",
            "os",
            "pathlib",
            "platform",
            "re",
            "selectors",
            "shlex",
            "shutil",
            "signal",
            "socket",
            "subprocess",
            "sys",
            "tempfile",
            "time",
            "traceback",
            "typing",
            "unittest",
            "difflib",
            "hashlib",
            "zipfile",
        }
        for path in python_files():
            tree = self.parse(path)
            for node in ast.walk(tree):
                modules = []
                if isinstance(node, ast.Import):
                    modules = [alias.name for alias in node.names]
                elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
                    modules = [node.module]
                for module in modules:
                    root = module.split(".")[0]
                    self.assertTrue(root in stdlib or root in local, f"{path} imports {module}")


if __name__ == "__main__":
    unittest.main()
