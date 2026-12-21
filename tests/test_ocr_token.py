import base64
import json
import unittest
from typing import Any

from api import ocr_token
from api.ocr_token import OcrTokenError

SECRET = "unit-test-secret-" + "k" * 24
FIELDS: dict[str, Any] = dict(user_id="user-1", file_hash="ab" * 32, format_status="pass", total_amount=1000, business_number="1234567890", transaction_date="2026-03-01")


def _claims_of(token: str) -> dict:
    payload = token.split(".")[0]
    return json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))


def _resign(payload: Any, secret: str = SECRET) -> str:
    """A token carrying `payload`, signed the way the server signs: for testing what verify does with a valid signature."""
    p = ocr_token._b64(json.dumps(payload).encode())
    return f"{p}.{ocr_token._sign(secret, p)}"


class TestOcrToken(unittest.TestCase):
    def reason(self, token: str, **kw) -> str:
        with self.assertRaises(OcrTokenError) as ctx:
            ocr_token.verify(kw.pop("secret", SECRET), token, user_id=kw.pop("user_id", "user-1"), **kw)
        return ctx.exception.reason

    def test_round_trip_carries_the_agreed_claims(self) -> None:
        token = ocr_token.issue(SECRET, now=1000, **FIELDS)
        claims = ocr_token.verify(SECRET, token, user_id="user-1", now=1001)
        self.assertEqual(
            {k: claims[k] for k in ("v", "uid", "fh", "fs", "ta", "bn", "td", "exp")},
            {"v": 1, "uid": "user-1", "fh": "ab" * 32, "fs": "pass", "ta": 1000, "bn": "1234567890", "td": "2026-03-01", "exp": 4600},
        )
        self.assertEqual(len(claims["jti"]), 16)  # 12 random bytes, URL-safe base64
        self.assertEqual(token.count("."), 1)
        self.assertNotRegex(token, r"[=+/\s]")

    def test_every_token_is_unique(self) -> None:
        self.assertNotEqual(ocr_token.issue(SECRET, **FIELDS), ocr_token.issue(SECRET, **FIELDS))

    def test_a_missing_amount_is_allowed(self) -> None:
        token = ocr_token.issue(SECRET, **{**FIELDS, "total_amount": None})
        self.assertIsNone(ocr_token.verify(SECRET, token, user_id="user-1")["ta"])

    def test_tampering_with_the_payload_or_signature_is_refused(self) -> None:
        token = ocr_token.issue(SECRET, **FIELDS)
        payload, sig = token.split(".")
        forged = dict(_claims_of(token), fs="pass", ta=999999)
        forged_payload = ocr_token._b64(json.dumps(forged).encode())
        self.assertEqual(self.reason(f"{forged_payload}.{sig}"), "signature")  # new payload, old signature
        flipped = ("A" if sig[0] != "A" else "B") + sig[1:]
        self.assertEqual(self.reason(f"{payload}.{flipped}"), "signature")
        self.assertEqual(self.reason(f"{payload}."), "signature")  # signature removed

    def test_a_token_signed_with_another_key_is_refused(self) -> None:
        self.assertEqual(self.reason(ocr_token.issue("another-secret-" + "z" * 24, **FIELDS)), "signature")

    def test_an_expired_token_is_refused_at_the_second_it_ends(self) -> None:
        token = ocr_token.issue(SECRET, now=1000, **FIELDS)
        ocr_token.verify(SECRET, token, user_id="user-1", now=4599)
        self.assertEqual(self.reason(token, now=4600), "expired")

    def test_another_users_token_is_refused(self) -> None:
        self.assertEqual(self.reason(ocr_token.issue(SECRET, **FIELDS), user_id="user-2"), "user")

    def test_malformed_input_is_refused_without_an_exception_leaking(self) -> None:
        for token in ("", "nodot", "a.b.c", ".", "한글.한글", "x" * 3000, "e30.", "e30"):
            with self.subTest(token=token[:20]):
                self.assertIn(self.reason(token), ("missing", "malformed", "signature"))
        self.assertEqual(self.reason(""), "missing")

    def test_a_correctly_signed_but_odd_payload_is_refused(self) -> None:
        good = _claims_of(ocr_token.issue(SECRET, **FIELDS))
        for name, payload, expected in (
            ("version", {**good, "v": 2}, "malformed"),
            ("not an object", [1, 2], "malformed"),
            ("exp as text", {**good, "exp": "9999999999"}, "expired"),
            ("exp as bool", {**good, "exp": True}, "expired"),
            ("unknown verdict", {**good, "fs": "warn"}, "malformed"),  # the design note's typo: only pass/review/reject exist
            ("no jti", {k: v for k, v in good.items() if k != "jti"}, "malformed"),
            ("no hash", {k: v for k, v in good.items() if k != "fh"}, "malformed"),
        ):
            with self.subTest(name):
                self.assertEqual(self.reason(_resign(payload)), expected)

    def test_an_oversized_token_is_refused_before_any_signature_work(self) -> None:
        self.assertEqual(self.reason("A" * 3000 + ".B"), "malformed")  # not "signature": the HMAC is never computed
        long_but_real = ocr_token.issue(SECRET, **{**FIELDS, "business_number": "9" * 3000})
        self.assertEqual(self.reason(long_but_real), "malformed")

    def test_an_empty_secret_never_verifies(self) -> None:
        # HMAC with an empty key is valid maths: anyone could forge, so verify must refuse before computing
        forged = ocr_token.issue("", **FIELDS)
        self.assertEqual(self.reason(forged, secret=""), "no_secret")

    def test_the_signature_is_compared_in_constant_time(self) -> None:
        import hmac
        from unittest import mock

        token = ocr_token.issue(SECRET, **FIELDS)
        with mock.patch("api.ocr_token.hmac.compare_digest", wraps=hmac.compare_digest) as compare:
            ocr_token.verify(SECRET, token, user_id="user-1")
        self.assertGreaterEqual(compare.call_count, 2)  # the signature and the user id


if __name__ == "__main__":
    unittest.main()
