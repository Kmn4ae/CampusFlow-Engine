import json
import threading
from types import SimpleNamespace
from typing import Any, cast

import pytest

pytest.importorskip("fastapi", reason="needs the [api] extra")

from fastapi import FastAPI
from fastapi.testclient import TestClient
from api import routes
from api.auth import ApiSettings, CurrentUser, get_current_user
from api.service import MAX_UPLOAD_BYTES, UserStores, get_user_stores
from engine.schemas import LineItem, ReceiptData, ReceiptValidation
from engine.supabase_store import DUPLICATE_RACE_MESSAGE, FILE_CHANGED_MESSAGE, SaveReceiptResult

USER = CurrentUser(user_id="user-1", access_token="tok")


def _receipt(*, balanced: bool = True, status: str = "pass", dup: int | None = None) -> ReceiptData:
    return ReceiptData(
        merchant_name="Cafe",
        business_number="1234567890",
        approval_number="A1",
        total_amount=1000,
        items=[LineItem(name="Latte", quantity=1, unit_price=1000, amount=1000)],
        validation=ReceiptValidation(
            items_sum=1000,
            expected_total=1000,
            diff_amount=0 if balanced else 5,
            is_balanced=balanced,
            has_low_confidence=False,
            format_status=status,
        ),
        duplicate_of_id=dup,
    )


_BY_CONTENT = {
    b"good": lambda: _receipt(),
    b"unbalanced": lambda: _receipt(balanced=False),
    b"reject": lambda: _receipt(status="reject"),
    b"dup": lambda: _receipt(dup=7),
}


class FakeEngine:
    def __init__(self) -> None:
        self.scoped_calls: list[dict[str, Any]] = []
        self.learn_calls: list[tuple[ReceiptData, dict[str, Any]]] = []

    def scoped(self, **stores: Any) -> "FakeEngine":
        self.scoped_calls.append(stores)
        return self

    def process(self, data: bytes, *, user_id: str | None = None) -> ReceiptData:
        assert user_id == USER.user_id
        if data == b"boom":
            raise RuntimeError("secret internal detail")
        return _BY_CONTENT[data]()

    def learn(self, receipt: ReceiptData, **kwargs: Any) -> SaveReceiptResult | None:
        self.learn_calls.append((receipt, kwargs))
        return None if kwargs.get("save_receipt") is False else SaveReceiptResult(receipt_id=42)


class FakeReceipts:
    def __init__(self) -> None:
        self.rows = {
            1: {"id": 1, "merchant_name": "Cafe", "image_path": "u/1.jpg", "total_amount": 1000,
                "items": [{"name": "Latte", "quantity": 1, "unit_price": 1000, "amount": 1000}]},
            2: {"id": 2, "merchant_name": "NoImage", "image_path": "", "items": []},
        }
        self.listed: tuple[int, int] | None = None

    def list_receipts(self, limit: int = 50, offset: int = 0) -> list[dict[str, Any]]:
        self.listed = (limit, offset)
        return [{k: v for k, v in r.items() if k != "items"} for r in self.rows.values()]

    def get_receipt_with_items(self, receipt_id: int) -> dict[str, Any] | None:
        return self.rows.get(receipt_id)

    def delete_receipt(self, receipt_id: int) -> bool:
        return self.rows.pop(receipt_id, None) is not None


class FakeStorage:
    def create_signed_url(self, path: str, *, expires_in: int = 3600) -> str:
        return f"https://signed.example/{path}?e={expires_in}"


class Env:
    def __init__(self, *, with_catalog_learn: bool = True) -> None:
        self.engine = FakeEngine()
        self.receipts = FakeReceipts()
        self.stores = UserStores(
            catalog_read=cast(Any, object()),
            receipts=cast(Any, self.receipts),
            storage=cast(Any, FakeStorage()),
            catalog_learn=cast(Any, object()) if with_catalog_learn else None,
        )
        app = FastAPI()
        app.include_router(routes.router)
        app.state.engine = self.engine
        app.state.ocr_lock = threading.Lock()
        app.state.settings = ApiSettings("http://supabase.test", "pk")
        app.dependency_overrides[get_current_user] = lambda: USER
        app.dependency_overrides[get_user_stores] = lambda: self.stores
        self.client = TestClient(app)


@pytest.fixture
def env() -> Env:
    return Env()


def _files(*items: tuple[str, bytes]) -> list[tuple[str, tuple[str, bytes]]]:
    return [("files", item) for item in items]


def test_single_ocr(env: Env):
    r = env.client.post("/api/v1/receipts/ocr", files={"file": ("a.jpg", b"good")})
    assert r.status_code == 200
    assert r.json()["merchant_name"] == "Cafe"
    assert env.engine.scoped_calls[0]["storage_store"] is None
    assert env.engine.learn_calls == []


def test_single_ocr_rejects_bad_extension_and_oversize(env: Env):
    assert env.client.post("/api/v1/receipts/ocr", files={"file": ("a.txt", b"good")}).status_code == 400
    big = env.client.post("/api/v1/receipts/ocr", files={"file": ("a.png", b"x" * (MAX_UPLOAD_BYTES + 1))})
    assert big.status_code == 413


def test_batch_isolates_each_file(env: Env):
    r = env.client.post(
        "/api/v1/receipts/batch",
        files=_files(
            ("good.jpg", b"good"),
            ("bad.txt", b"good"),
            ("big.png", b"x" * (MAX_UPLOAD_BYTES + 1)),
            ("boom.jpg", b"boom"),
            ("dup.jpg", b"dup"),
        ),
    )
    assert r.status_code == 200
    out = r.json()
    assert [o["status"] for o in out] == ["ok", "error", "error", "error", "duplicate"]
    assert out[0]["receipt"]["merchant_name"] == "Cafe" and out[0]["receipt_id"] is None
    assert out[4]["duplicate_of_id"] == 7
    assert out[3]["error"] and "secret" not in out[3]["error"]
    assert env.engine.learn_calls == []


def test_batch_rejects_more_than_20_files(env: Env):
    r = env.client.post("/api/v1/receipts/batch", files=_files(*[(f"{i}.jpg", b"good") for i in range(21)]))
    assert r.status_code == 400


def test_batch_auto_save_only_balanced_non_reject(env: Env):
    r = env.client.post(
        "/api/v1/receipts/batch",
        params={"auto_save": "true"},
        files=_files(("a.jpg", b"good"), ("b.jpg", b"unbalanced"), ("c.jpg", b"reject"), ("d.jpg", b"dup")),
    )
    out = r.json()
    assert [o["status"] for o in out] == ["ok", "skipped", "skipped", "duplicate"]
    assert [o["receipt_id"] for o in out] == [42, None, None, None]
    assert len(env.engine.learn_calls) == 1
    kwargs = env.engine.learn_calls[0][1]
    assert kwargs["user_id"] == "user-1" and kwargs["source_file"] == b"good" and kwargs["upload_image"] is True


_PAYLOAD = {
    "receipt": {
        "merchant_name": "Cafe",
        "business_number": "1234567890",
        "approval_number": "A1",
        "total_amount": 1000,
        "items": [{"name": "Latte", "unit_price": 1000, "amount": 1000}],
    },
    "update_if_duplicate": True,
    "user_id": "attacker",
}


def _confirm(env: Env, payload: dict[str, Any], **kwargs: Any):
    return env.client.post("/api/v1/receipts/confirm", data={"payload": json.dumps(payload)}, **kwargs)


def test_confirm_saves_with_user_id_from_token(env: Env):
    r = _confirm(env, _PAYLOAD, files={"file": ("a.jpg", b"img")})
    assert r.status_code == 200 and r.json()["receipt_id"] == 42
    receipt, kwargs = env.engine.learn_calls[0]
    assert receipt.merchant_name == "Cafe"
    assert kwargs["user_id"] == "user-1"
    assert kwargs["update_if_duplicate"] is True
    assert kwargs["source_file"] == b"img" and kwargs["upload_image"] is True
    assert env.engine.scoped_calls[0]["catalog_store"] is env.stores.catalog_learn


def test_confirm_maps_learn_conflicts_to_409(env: Env, monkeypatch: pytest.MonkeyPatch):
    for exc in (ValueError(FILE_CHANGED_MESSAGE), RuntimeError(DUPLICATE_RACE_MESSAGE)):
        monkeypatch.setattr(env.engine, "learn", lambda receipt, _e=exc, **kw: (_ for _ in ()).throw(_e))
        r = _confirm(env, _PAYLOAD, files={"file": ("a.jpg", b"img")})
        assert r.status_code == 409 and r.json()["detail"] == str(exc)
    monkeypatch.setattr(env.engine, "learn", lambda receipt, **kw: (_ for _ in ()).throw(ValueError("other")))
    with pytest.raises(ValueError):  # unrelated errors are not turned into 409
        _confirm(env, _PAYLOAD)


def test_confirm_without_file_does_not_upload(env: Env):
    assert _confirm(env, _PAYLOAD).status_code == 200
    kwargs = env.engine.learn_calls[0][1]
    assert kwargs["source_file"] is None and kwargs["upload_image"] is False


def test_confirm_reject_is_422_unless_catalog_only(env: Env):
    rejected = {**_PAYLOAD, "receipt": {**_PAYLOAD["receipt"], "approval_number": ""}}
    assert _confirm(env, rejected).status_code == 422
    assert _confirm(env, {**rejected, "learn_catalog_only": True}).status_code == 200
    assert env.engine.learn_calls[0][1]["save_receipt"] is False
    assert len(env.engine.learn_calls) == 1

    no_learn = Env(with_catalog_learn=False)
    assert _confirm(no_learn, {**rejected, "learn_catalog_only": True}).status_code == 422
    assert no_learn.engine.learn_calls == []


def test_confirm_invalid_payload_is_422(env: Env):
    r = env.client.post("/api/v1/receipts/confirm", data={"payload": "{not json"})
    assert r.status_code == 422


def test_list_get_delete(env: Env):
    r = env.client.get("/api/v1/receipts", params={"limit": 5, "offset": 2})
    assert r.status_code == 200 and len(r.json()) == 2 and env.receipts.listed == (5, 2)
    assert env.client.get("/api/v1/receipts", params={"limit": 101}).status_code == 422

    assert env.client.get("/api/v1/receipts/1").json()["items"][0]["name"] == "Latte"
    assert env.client.get("/api/v1/receipts/999").status_code == 404

    assert env.client.delete("/api/v1/receipts/1").status_code == 204
    assert env.client.delete("/api/v1/receipts/1").status_code == 404
    assert env.client.get("/api/v1/receipts/1").status_code == 404


def test_image_url(env: Env):
    r = env.client.get("/api/v1/receipts/1/image-url")
    assert r.status_code == 200
    assert r.json() == {"url": "https://signed.example/u/1.jpg?e=3600", "expires_in": 3600}
    assert env.client.get("/api/v1/receipts/2/image-url").status_code == 404
    assert env.client.get("/api/v1/receipts/999/image-url").status_code == 404


def test_export_excel_returns_xlsx(env: Env):
    r = env.client.post("/api/v1/receipts/export-excel", json={"receipt_ids": [1, 2]})
    assert r.status_code == 200
    assert r.content.startswith(b"PK")
    assert r.headers["content-type"] == "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
    assert "attachment" in r.headers["content-disposition"]


def test_export_excel_404_if_any_missing(env: Env):
    assert env.client.post("/api/v1/receipts/export-excel", json={"receipt_ids": [1, 999]}).status_code == 404
    assert env.client.post("/api/v1/receipts/export-excel", json={"receipt_ids": []}).status_code == 422


def test_requests_without_valid_auth_are_401():
    class FakeHttp:
        def get(self, *_a: Any, **_k: Any) -> Any:
            return SimpleNamespace(status_code=401)

    app = FastAPI()
    app.include_router(routes.router)
    app.state.settings = ApiSettings("http://supabase.test", "pk")
    app.state.http = FakeHttp()
    client = TestClient(app)
    assert client.get("/api/v1/receipts").status_code == 401
    assert client.get("/api/v1/receipts", headers={"Authorization": "Bearer nope"}).status_code == 401
