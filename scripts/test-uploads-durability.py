#!/usr/bin/env python3
"""The uploads example acknowledges an upload only after it reached the disk (EP-299)."""

import importlib.util
import io
import os
import pathlib
import stat
import sys
import tempfile
import types
import unittest
from unittest import mock

sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parent.parent
SPEC = importlib.util.spec_from_file_location("uploads", ROOT / "cluster/examples/uploads-volume/app.py")


class Durability(unittest.TestCase):
    def setUp(self):
        self.app = importlib.util.module_from_spec(SPEC)
        SPEC.loader.exec_module(self.app)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app.UPLOADS = directory.name

    def upload(self):
        answers = []
        request = types.SimpleNamespace(
            path="/upload/a.txt",
            headers={"Content-Length": "5"},
            rfile=io.BytesIO(b"hello"),
            _send=lambda code, _body: answers.append(code),
        )
        self.app.Handler.do_POST(request)
        return answers

    def test_file_then_directory_are_synced_before_success(self):
        synced = []
        real = os.fsync

        def record(descriptor):
            synced.append(stat.S_ISDIR(os.fstat(descriptor).st_mode))
            real(descriptor)

        with mock.patch.object(self.app.os, "fsync", record):
            self.assertEqual(self.upload(), [201])
        self.assertEqual(synced, [False, True])
        self.assertEqual((pathlib.Path(self.app.UPLOADS) / "a.txt").read_bytes(), b"hello")

    def test_a_failed_sync_is_not_a_success(self):
        for failing in (0, 1):
            calls = []

            def fail(_descriptor):
                calls.append(None)
                if len(calls) == failing + 1:
                    raise OSError("disk error")

            with self.subTest(failing=failing), mock.patch.object(self.app.os, "fsync", fail):
                self.assertEqual(self.upload(), [500])


if __name__ == "__main__":
    unittest.main()
