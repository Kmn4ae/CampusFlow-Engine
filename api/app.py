"""FastAPI application: `uvicorn api.app:app` (needs SUPABASE_URL and SUPABASE_PUBLISHABLE_KEY)."""

import asyncio
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
import logging
import os

import httpx
from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from starlette.datastructures import MutableHeaders
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from engine import EngineConfig, ReceiptOcrEngine
from engine.supabase_store import load_dotenv

from .auth import ApiSettings, env_flag, new_http_client
from .bank import router as bank_router
from .routes import router
from .service import MAX_PARALLEL_JPEG
from .settlement import router as settlement_router
from .settlement_pdf import router as settlement_pdf_router

logger = logging.getLogger(__name__)


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncGenerator[None, None]:
    app.state.settings = ApiSettings.from_env()
    app.state.http = new_http_client()
    # One PaddleOCR model per process: requests use scoped() clones and take ocr_lock around OCR.
    # enable_normalizer=False keeps this base engine from opening service-role stores from the env.
    app.state.engine = ReceiptOcrEngine(EngineConfig(enable_normalizer=False))
    app.state.ocr_lock = asyncio.Lock()
    app.state.jpeg_slots = asyncio.Semaphore(MAX_PARALLEL_JPEG)
    # Loads the unwarp model now: a first scoped() outside ocr_lock could otherwise load it twice
    app.state.engine.scoped(catalog_store=None, receipt_store=None, storage_store=None)
    try:
        yield
    finally:
        app.state.engine.close()
        await app.state.http.aclose()


class SecurityHeaders:
    """Adds the same hardening headers to every HTTP response (plain ASGI: no body buffering, no per-request task)."""

    def __init__(self, app: ASGIApp, *, hsts: bool) -> None:
        self.app = app
        self.headers = {
            "X-Content-Type-Options": "nosniff",
            "X-Frame-Options": "DENY",
            "Referrer-Policy": "strict-origin-when-cross-origin",
        }
        if hsts:  # only behind HTTPS: a browser that sees this over plain HTTP would be pinned to a scheme that fails
            self.headers["Strict-Transport-Security"] = "max-age=31536000; includeSubDomains"

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        async def send_with_headers(message: Message) -> None:
            if message["type"] == "http.response.start":
                headers = MutableHeaders(scope=message)
                for name, value in self.headers.items():
                    headers[name] = value
            await send(message)

        await self.app(scope, receive, send_with_headers)


load_dotenv()  # CORS_ORIGINS and ENABLE_HSTS are read at import time, before the lifespan runs
app = FastAPI(title="CampusFlow Receipt API", lifespan=lifespan)
_origins = [o.strip() for o in os.environ.get("CORS_ORIGINS", "").split(",") if o.strip()]
if _origins:
    app.add_middleware(
        CORSMiddleware,
        allow_origins=_origins,
        allow_methods=["GET", "POST", "DELETE", "OPTIONS"],
        allow_headers=["Authorization", "Content-Type"],
        expose_headers=["Content-Disposition"],  # so a browser can read the Excel file name
    )
# Wrap the whole stack, not add_middleware(): Starlette builds the 500 page of an unhandled exception outside every
# added middleware, and that page needs the headers too. CORS preflight answers sit inside, so they get them as well.
_hsts = env_flag("ENABLE_HSTS", False)
_build_stack = app.build_middleware_stack
app.build_middleware_stack = lambda: SecurityHeaders(_build_stack(), hsts=_hsts)  # type: ignore[method-assign]
app.include_router(router)
app.include_router(bank_router)
app.include_router(settlement_router)
app.include_router(settlement_pdf_router)


@app.exception_handler(httpx.HTTPStatusError)
async def supabase_error(request: Request, exc: httpx.HTTPStatusError) -> JSONResponse:
    """A Supabase call failed: map the status, never echo its body (it can carry SQL details)."""
    status = exc.response.status_code
    if status == 401:  # the user's token expired between our check and the Supabase call
        return JSONResponse({"detail": "Session expired or invalid."}, 401, headers={"WWW-Authenticate": "Bearer"})
    if status == 409:
        return JSONResponse({"detail": "Conflicts with an existing receipt."}, 409)
    logger.warning("Supabase %s %s returned %s", exc.request.method, exc.request.url.path, status)
    return JSONResponse({"detail": "Upstream Supabase request failed."}, 502)


@app.exception_handler(httpx.RequestError)
async def supabase_unreachable(request: Request, exc: httpx.RequestError) -> JSONResponse:
    """Supabase was unreachable (timeout, DNS, connection reset): log method and path only, never the URL."""
    logger.warning("Supabase request failed for %s %s: %s", request.method, request.url.path, type(exc).__name__)
    return JSONResponse({"detail": "Upstream Supabase request failed."}, 502)


@app.get("/health")
async def health() -> dict[str, str]:
    return {"status": "ok"}
