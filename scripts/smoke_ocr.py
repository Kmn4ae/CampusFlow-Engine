"""Reads two made-up receipts through a running server, with a stand-in for Supabase. CI runs it inside the server image:

    docker run -d --name api --network none -e SUPABASE_URL=http://127.0.0.1:54321 -e SUPABASE_PUBLISHABLE_KEY=smoke <image>
    docker exec -i api python - < scripts/smoke_ocr.py

The unit tests never load PaddleOCR, and /health answers before the models are loaded: nothing else shows that a Linux
server can read a receipt. Run it from the repository root (it draws with the bundled font).
"""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from io import BytesIO
import json
import os
import threading
import time
from typing import Any
from urllib.parse import urlsplit

import httpx
from PIL import Image, ImageDraw, ImageFont

API = f"http://127.0.0.1:{os.environ.get('PORT', '8000')}"
SUPABASE = os.environ.get("SUPABASE_URL", "http://127.0.0.1:54321")


class Supabase(BaseHTTPRequestHandler):
    """Every token is a signed-in officer whose user id is the token; the catalog is empty."""

    def do_GET(self) -> None:
        answer: Any = []
        if self.path.startswith("/auth/v1/user"):
            answer = {"id": self.headers["Authorization"].split()[-1]}
        elif self.path.startswith("/rest/v1/memberships"):
            answer = [{"id": 1}]
        body = json.dumps(answer).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: Any) -> None:
        pass


def photo(total: str) -> bytes:
    """A receipt that fills a 12-megapixel phone photo: the size the server needs the most memory for."""
    rows = [
        ("테스트상점",),
        ("사업자번호 123-45-67890",),
        ("2026-01-02 12:34:56",),
        ("상품명", "단가", "수량", "금액"),
        ("가상음료", "1,500", "2", "3,000"),
        ("가상과자", "4,500", "1", "4,500"),
        ("합계", "", "", total),
        ("승인번호 12345678",),
    ]
    page = Image.new("RGB", (3000, 4000), "white")
    draw, font = ImageDraw.Draw(page), ImageFont.truetype("engine/fonts/NotoSansKR-Regular.otf", 110)
    for n, row in enumerate(rows):
        for x, text in zip((300, 1300, 1900, 2300), row):
            draw.text((x, 400 + 380 * n), text, "black", font)
    jpeg = BytesIO()
    page.save(jpeg, "JPEG")
    return jpeg.getvalue()


def read(user: str, total: str) -> dict[str, Any]:
    image = photo(total)
    started = time.monotonic()
    answer = httpx.post(
        f"{API}/api/v1/receipts/ocr",
        headers={"Authorization": f"Bearer {user}"},
        files={"file": image},
        timeout=300,
    )
    print(f"{user}: HTTP {answer.status_code}, {time.monotonic() - started:.1f} s", flush=True)
    assert answer.status_code == 200, answer.text
    return answer.json()


def main() -> None:
    threading.Thread(
        target=ThreadingHTTPServer(("127.0.0.1", urlsplit(SUPABASE).port or 80), Supabase).serve_forever, daemon=True
    ).start()
    for _ in range(60):
        try:
            httpx.get(f"{API}/health").raise_for_status()
            break
        except httpx.HTTPError:
            time.sleep(1)

    good = read("first-call", "7,500")  # loads the models
    items = [(i["name"], i["unit_price"], i["quantity"], i["amount"]) for i in good["items"]]
    assert items == [("가상음료", 1500, 2, 3000), ("가상과자", 4500, 1, 4500)], good
    assert good["merchant_name"] == "테스트상점" and good["business_number"] == "123-45-67890", good
    assert good["transaction_date"] == "2026-01-02 12:34:56" and good["approval_number"] == "12345678", good
    assert good["total_amount"] == 7500 and good["validation"]["is_balanced"], good

    # A total that does not match makes the engine flatten the page and read it again: that loads the third model
    odd = read("total-is-off", "9,500")
    assert odd["total_amount"] == 9500 and not odd["validation"]["is_balanced"], odd
    assert not any("인식 실패" in warning for warning in odd["validation"]["warnings"]), odd


if __name__ == "__main__":
    main()
