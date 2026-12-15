"""Exercise the real entrypoint resolver without initializing a database."""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROFILES = (ROOT / 'container/crypto-profiles.conf').read_text()
FUNCTIONS = (ROOT / 'container/entrypoint.sh').read_text().split('if test "${1:-}" = postgres;')[0]


class CryptoProfilesTest(unittest.TestCase):
    def resolve(self, profiles=PROFILES, **env):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'profiles.conf'
            path.write_text(profiles)
            path.chmod(0o444)
            script = FUNCTIONS.replace('/usr/local/share/postgresql-ubi/crypto-profiles.conf', str(path))
            script += '\nresolve_crypto_profile\nprintf "%s|%s|%s\\n" "$crypto_profile" "$crypto_groups" "$crypto_minimum"\n'
            clean_env = {key: value for key, value in os.environ.items() if not key.startswith('POSTGRESQL_')}
            return subprocess.run(['sh', '-c', script], env=clean_env | env, text=True, capture_output=True)

    def test_default_and_classical_selection(self):
        default = self.resolve()
        self.assertEqual(default.returncode, 0, default.stderr)
        self.assertEqual(default.stdout.strip(), 'hybrid-pq|X25519MLKEM768:X25519:prime256v1|TLSv1.3')
        classical = self.resolve(POSTGRESQL_CRYPTO_PROFILE='classical-compat')
        self.assertEqual(classical.returncode, 0, classical.stderr)
        self.assertEqual(classical.stdout.strip(), 'classical-compat|X25519:prime256v1|TLSv1.3')

    def test_unknown_empty_and_future_profile_fail(self):
        for profile in ('', 'unknown', 'cnsa2', 'hybrid-pq\n'):
            with self.subTest(profile=profile):
                self.assertNotEqual(self.resolve(POSTGRESQL_CRYPTO_PROFILE=profile).returncode, 0)

    def test_external_exception_is_explicit(self):
        self.assertTrue(self.resolve(POSTGRESQL_TLS_LEGACY_OUTSIDE_CLIENTS='outside-only').stdout.endswith('|TLSv1.2\n'))
        for value in ('', 'true', 'on', 'TLSv1.2'):
            self.assertNotEqual(self.resolve(POSTGRESQL_TLS_LEGACY_OUTSIDE_CLIENTS=value).returncode, 0)

    def test_invalid_profiles_fail_closed(self):
        for old, new in (
            ('X25519:prime256v1', 'unknown:prime256v1'),
            ('X25519:prime256v1', 'X25519:X25519'),
            ('X25519:prime256v1', 'X25519:'),
            ('X25519:prime256v1', ':X25519'),
            ('X25519:prime256v1', 'X25519::prime256v1'),
            ('X25519:prime256v1', 'secp192r1'),
            ('TLS_AES_256_GCM_SHA384', 'TLS_UNKNOWN'),
            ('TLS_AES_256_GCM_SHA384', 'TLS_AES_256_GCM_SHA384:TLS_AES_256_GCM_SHA384'),
            ('ECDHE-RSA-AES256-GCM-SHA384', 'AES128-SHA'),
            ('TLSv1.3|TLSv1.3', 'TLSv1.2|TLSv1.3'),
            ('|1|', '|2|'),
            ('X25519MLKEM768:X25519:prime256v1', 'X25519:prime256v1'),
            ('X25519MLKEM768:X25519:prime256v1', 'X25519MLKEM768'),
        ):
            with self.subTest(replacement=new):
                result = self.resolve(PROFILES.replace(old, new))
                self.assertNotEqual(result.returncode, 0, result.stdout)
        for invalid in (PROFILES + PROFILES, PROFILES + 'unknown|1|X25519', PROFILES.replace('|1|', '|1|extra|'), PROFILES.replace('TLSv1.3|TLSv1.3', 'TLSv1.3|TLSv1.3|'), ''):
            self.assertNotEqual(self.resolve(invalid).returncode, 0)

    def test_config_can_rotate_supported_algorithms(self):
        changed = PROFILES.replace('TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256', 'TLS_AES_256_GCM_SHA384')
        result = self.resolve(changed)
        self.assertEqual(result.returncode, 0, result.stderr)
