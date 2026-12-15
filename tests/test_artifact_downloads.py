"""Mocked network tests for bounded artifact acquisition and integrity."""
from __future__ import annotations

import hashlib
import io
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
import artifacts  # noqa: E402

URL = 'https://download.postgresql.org/test.rpm'
DATA = b'locked artifact'
SHA = hashlib.sha256(DATA).hexdigest()


class Response(io.BytesIO):
    def geturl(self):
        return URL


class DownloadTest(unittest.TestCase):
    def download(self, responses, size=len(DATA), digest=SHA):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'test.rpm'
            with patch.object(artifacts.urllib.request, 'build_opener') as opener, patch.object(artifacts.time, 'sleep') as sleep:
                opener.return_value.open.side_effect = responses
                error = None
                try:
                    artifacts.download(URL, output, size, digest)
                except (OSError, artifacts.LockError) as exc:
                    error = exc
                result = output.read_bytes() if output.exists() else None
                self.assertFalse(output.with_suffix('.rpm.partial').exists())
                return error, result, opener.return_value.open.call_count, sleep.call_args_list

    def test_retries_transient_errors(self):
        for error in (TimeoutError(), ConnectionError(), urllib.error.URLError('connection reset'),
                      urllib.error.HTTPError(URL, 429, 'rate limit', {}, None),
                      urllib.error.HTTPError(URL, 503, 'unavailable', {}, None)):
            with self.subTest(error=error):
                exc, data, calls, sleeps = self.download([error, error, Response(DATA)])
                self.assertIsNone(exc)
                self.assertEqual(data, DATA)
                self.assertEqual(calls, 3)
                self.assertEqual([call.args for call in sleeps], [(1,), (2,)])

    def test_never_retries_other_http_errors(self):
        for code in (400, 401, 403, 404, 408, 410):
            error = urllib.error.HTTPError(URL, code, 'permanent', {}, None)
            exc, data, calls, sleeps = self.download([error])
            self.assertIs(exc, error)
            self.assertIsNone(data)
            self.assertEqual(calls, 1)
            self.assertEqual(sleeps, [])

    def test_stops_after_three_attempts(self):
        exc, data, calls, _ = self.download([TimeoutError()] * 3)
        self.assertIsInstance(exc, TimeoutError)
        self.assertIsNone(data)
        self.assertEqual(calls, 3)

    def test_integrity_checked_on_retried_response(self):
        for content in (b'short', DATA + b'extra', b'X' * len(DATA)):
            with self.subTest(content=content):
                exc, data, calls, _ = self.download([TimeoutError(), Response(content)])
                self.assertIsInstance(exc, artifacts.LockError)
                self.assertIsNone(data)
                self.assertEqual(calls, 2)
