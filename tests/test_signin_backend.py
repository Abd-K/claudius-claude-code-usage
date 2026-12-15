"""The backend only reads the sign-in: it never renews it or writes the
Keychain, says "signed out" at once, and keeps an expired token apart from a
sign-out. All credentials, network and probes are replaced."""

import os
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import Mock, patch

TARGET = Path(os.environ.get(
    "CLAUDIUS_TEST_BACKEND", Path(__file__).resolve().parents[1] / "claude-usage"))
backend = {"__name__": "claudius_signin_test", "__file__": str(TARGET)}
exec(compile(TARGET.read_text(), str(TARGET), "exec"), backend)
NOW = datetime(2026, 12, 13, 9, 0, tzinfo=timezone.utc)
READING = {"five_hour": {"utilization": 40, "resets_at": (NOW + timedelta(hours=2)).isoformat()}}


def creds(expires_in_hours=4, token="tok-a"):
    return {"accessToken": token,
            "expiresAt": int((NOW + timedelta(hours=expires_in_hours)).timestamp() * 1000)}


class SignInTests(unittest.TestCase):
    def setUp(self):
        self.state = {}
        self.cache = (None, 0.0)
        self.keychain = [("ok", creds())]
        self.fetch = Mock(return_value=(READING, 200, None))
        self.auth = Mock(return_value=True)
        self.probe = Mock(return_value=(True, "ok"))
        stubs = patch.dict(
            backend,
            now_utc=lambda: NOW,
            load_state=lambda: dict(self.state),
            save_state=self.save,
            load_cache=lambda: self.cache,
            save_cache=lambda raw: None,
            keychain_lookup=self.lookup,
            fetch_usage=self.fetch,
            auth_status=self.auth,
            run_claude_probe=self.probe,
        )
        stubs.start()
        self.addCleanup(stubs.stop)

    def save(self, state):
        self.state = dict(state)

    def lookup(self):
        return self.keychain[0] if len(self.keychain) == 1 else self.keychain.pop(0)

    def cached_reading(self, minutes_old=10):
        self.cache = (READING, (NOW - timedelta(minutes=minutes_old)).timestamp())

    def read(self):
        return backend["get_usage"](True)

    def test_working_read(self):
        raw, status, _ = self.read()
        self.assertEqual((raw, status), (READING, "ok"))
        self.assertEqual(self.state["signin"], "ok")

    def test_no_keychain_item_is_signed_out_at_once(self):
        self.cached_reading()
        self.keychain = [("absent", None)]
        raw, status, _ = self.read()
        self.assertEqual((raw, status), (None, "no_credentials"))
        self.assertEqual(self.state["signin"], "out")

    def test_cleared_record_is_signed_out(self):
        self.keychain = [("ok", {"accessToken": ""})]
        self.assertEqual(self.read()[:2], (None, "no_credentials"))

    def test_refused_unexpired_token_is_signed_out_at_once(self):
        self.cached_reading()
        self.fetch.return_value = (None, 401, None)
        raw, status, _ = self.read()
        self.assertEqual((raw, status), (None, "signin_required"))
        self.assertEqual(self.state["signin"], "out")
        self.probe.assert_not_called()

    def test_refused_token_retries_once_with_a_newer_record(self):
        self.keychain = [("ok", creds(token="old")), ("ok", creds(5, token="new"))]
        self.fetch.side_effect = [(None, 401, None), (READING, 200, None)]
        self.assertEqual(self.read()[:2], (READING, "ok"))
        self.assertEqual(self.fetch.call_args.args[0], "new")

    def test_expired_token_is_not_a_sign_out_and_is_never_renewed(self):
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        self.assertEqual(self.read()[:2], (None, "token_expired"))
        self.assertEqual(self.state["signin"], "expired")
        self.cached_reading()
        self.assertEqual(self.read()[1], "stale")
        self.probe.assert_not_called()
        self.fetch.assert_not_called()

    def test_expired_token_when_logged_out_is_signed_out(self):
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        self.auth.return_value = False
        self.assertEqual(self.read()[:2], (None, "signin_required"))

    def test_rate_limited_while_logged_out_is_signed_out(self):
        self.fetch.return_value = (None, 429, None)
        self.auth.return_value = False
        self.assertEqual(self.read()[:2], (None, "signin_required"))

    def test_unreadable_keychain_says_nothing_about_the_sign_in(self):
        self.cached_reading()
        self.keychain = [("unreadable", None)]
        self.assertEqual(self.read()[1], "stale")
        self.assertNotIn("signin", self.state)

    def test_service_error_is_not_a_sign_out(self):
        self.fetch.return_value = (None, 503, None)
        self.assertEqual(self.read()[:2], (None, "http_error_503"))
        self.assertNotIn("signin", self.state)

    def test_nothing_writes_the_keychain_or_renews(self):
        source = TARGET.read_text()
        for word in ("add-generic-password", "delete-generic-password", "refresh_via_cli"):
            self.assertNotIn(word, source)


class KeychainLookupTests(unittest.TestCase):
    def lookup(self, returncode, stdout=""):
        result = Mock(returncode=returncode, stdout=stdout)
        with patch.object(backend["subprocess"], "run", return_value=result) as run:
            found = backend["keychain_lookup"]()
        self.assertEqual(run.call_args.args[0][1], "find-generic-password")
        return found

    def test_found(self):
        self.assertEqual(self.lookup(0, '{"claudeAiOauth": {"accessToken": "t"}}'),
                         ("ok", {"accessToken": "t"}))

    def test_absent(self):
        self.assertEqual(self.lookup(44), ("absent", None))

    def test_unreadable(self):
        self.assertEqual(self.lookup(51), ("unreadable", None))
        self.assertEqual(self.lookup(0, "not json"), ("unreadable", None))


if __name__ == "__main__":
    unittest.main()
