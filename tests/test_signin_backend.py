"""The backend only reads the sign-in: it never writes the Keychain, says
"signed out" at once, and keeps an expired token apart from a sign-out. Asked
to, it runs Claude Code once so that Claude Code renews an expired one. All credentials, network and probes are replaced."""

import contextlib
import io
import json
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

    def read(self, renew=False):
        return backend["get_usage"](renew)

    def renews(self, ok=True):
        """A message after which the Keychain holds a renewed sign-in."""
        def message():
            self.keychain = [("ok", creds(8, token="renewed"))]
            return ok, "ok" if ok else "limit reached"
        self.probe.side_effect = message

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

    def test_expired_token_is_renewed_at_once_when_asked(self):
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        self.cached_reading()
        self.renews()
        self.assertEqual(self.read(renew=True)[:2], (READING, "ok"))
        self.assertEqual(self.fetch.call_args.args[0], "renewed")
        self.probe.assert_called_once()
        self.assertNotIn("renew_useless", self.state)
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        self.state["last_renew"] = NOW.timestamp() - 8 * 3600
        self.assertEqual(self.read(renew=True)[1], "ok")
        self.assertEqual(self.probe.call_count, 2)

    def test_message_refused_for_a_used_up_limit_still_renews(self):
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        self.renews(ok=False)
        self.assertEqual(self.read(renew=True)[:2], (READING, "ok"))

    def sends_again_after(self, minutes):
        before = self.probe.call_count
        self.state["last_renew"] = NOW.timestamp() - minutes * 60
        self.read(renew=True)
        return self.probe.call_count > before

    def message_that_left_it_expired(self, ok):
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        self.probe.return_value = (ok, "")
        self.assertEqual(self.read(renew=True)[1], "token_expired")
        self.assertEqual(self.read(renew=True)[1], "token_expired")
        self.probe.assert_called_once()

    def test_failed_message_waits_half_an_hour(self):
        self.message_that_left_it_expired(ok=False)
        self.assertFalse(self.sends_again_after(29))
        self.assertTrue(self.sends_again_after(31))

    def test_message_that_did_not_help_waits_a_day(self):
        self.message_that_left_it_expired(ok=True)
        self.assertFalse(self.sends_again_after(23 * 60))
        self.assertTrue(self.sends_again_after(25 * 60))

    def test_token_refused_on_and_off_gets_one_message_in_half_an_hour(self):
        self.renews()
        for _ in range(5):
            self.fetch.side_effect = [(None, 401, None), (READING, 200, None)]
            self.read(renew=True)
        self.probe.assert_called_once()

    def test_wait_left_by_a_wrong_clock_is_ignored(self):
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        self.state["last_renew"] = NOW.timestamp() + 90 * 86400
        self.renews()
        self.assertEqual(self.read(renew=True)[1], "ok")

    def test_refused_unexpired_token_is_renewed_when_asked(self):
        self.fetch.side_effect = [(None, 401, None), (READING, 200, None)]
        self.renews()
        self.assertEqual(self.read(renew=True)[:2], (READING, "ok"))
        self.probe.assert_called_once()

    def test_refused_even_after_renewing_is_signed_out(self):
        self.fetch.return_value = (None, 401, None)
        self.assertEqual(self.read(renew=True)[:2], (None, "signin_required"))
        self.probe.assert_called_once()

    def test_sign_in_cleared_while_renewing_is_signed_out(self):
        self.keychain = [("ok", creds(expires_in_hours=-1))]
        def message():
            self.keychain = [("ok", {"accessToken": ""})]
            return False, "please log in"
        self.probe.side_effect = message
        self.assertEqual(self.read(renew=True)[:2], (None, "no_credentials"))

    def test_signed_out_is_never_sent_a_message(self):
        for keychain, signed_in in (([("absent", None)], True), ([("ok", creds(-1))], False)):
            self.keychain, self.auth.return_value = keychain, signed_in
            self.assertIsNone(self.read(renew=True)[0])
        self.probe.assert_not_called()

    def test_anchor_keeps_what_its_read_changed(self):
        self.state["renew_useless"] = True
        ended = {"five_hour": {"utilization": 40, "resets_at": (NOW - timedelta(minutes=1)).isoformat()}}
        self.fetch.return_value = (ended, 200, None)
        with patch.dict(backend, log_anchor=lambda _: None), \
                contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit):
            backend["run_anchor"](False, True)
        self.probe.assert_called_once()
        self.assertNotIn("renew_useless", self.state)

    def anchor(self, force):
        out = io.StringIO()
        with patch.dict(backend, log_anchor=lambda _: None), \
                contextlib.redirect_stdout(out), self.assertRaises(SystemExit) as stop:
            backend["run_anchor"](force, True)
        return stop.exception.code, json.loads(out.getvalue())

    def test_anchor_signed_out_refuses_in_the_words_the_app_knows(self):
        for keychain, signed_in, word in (([("absent", None)], True, "no_credentials"),
                                          ([("ok", creds(-1))], False, "signin_required")):
            self.keychain, self.auth.return_value = keychain, signed_in
            self.assertEqual(self.anchor(False), (2, {
                "status": "error", "message": f"can't read usage ({word})"}))
        self.probe.assert_not_called()

    def test_forced_anchor_signed_out_reports_what_claude_code_did(self):
        self.keychain = [("absent", None)]
        self.probe.return_value = (False, "probe exit 1")
        self.assertEqual(self.anchor(True), (5, {"status": "error", "message": "probe exit 1"}))
        self.probe.assert_called_once()
        self.probe.return_value = (True, "ok")
        code, said = self.anchor(True)
        self.assertEqual((code, said["status"]), (0, "sent"))
        self.assertEqual(self.probe.call_count, 2)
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

    def test_nothing_writes_the_keychain(self):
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
