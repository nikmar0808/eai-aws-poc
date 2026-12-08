"""notification-service's process: the web endpoint (FastAPI) and the Kafka consumer on a thread of its own.

    GET /health                   200 {"status": "UP", ...} while the consumer runs and the database answers; else 503
    GET /api/v1/notices           the newest notices; ?meter_id=... for one meter; ?limit=... (1 to 500, default 50)

Started by uvicorn (the Dockerfile's CMD). FastAPI's lifespan function runs once at start-up, before the first request,
and its code after "yield" once at shutdown: the consumer thread is started and stopped there.
"""

import logging
import threading
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from typing import Any

from fastapi import FastAPI, Query
from fastapi.responses import JSONResponse

from app import store
from app.config import load
from app.consumer import NoticeConsumer

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
log = logging.getLogger("notification")

settings = load()
consumer = NoticeConsumer(settings)


@asynccontextmanager
async def lifespan(_app: FastAPI) -> AsyncIterator[None]:
    thread = None
    if settings.NOTIFICATION_CONSUMER_ENABLED:
        # daemon=True: the thread never keeps the process alive on its own.
        thread = threading.Thread(target=consumer.run, name="kafka-consumer", daemon=True)
        thread.start()
    else:
        consumer.state = "disabled"
    yield                                              # the application serves requests here
    consumer.stop_event.set()                          # the loop sees it within one poll (1 s)
    if thread is not None:
        thread.join(timeout=15)


app = FastAPI(title="notification-service", version="1.0.0", lifespan=lifespan)


@app.get("/health")
def health() -> JSONResponse:
    """UP only when the consumer runs (or is switched off on purpose) and the database answers. Compose's health check
    reads the status code: a consumer that stopped after a failed dead-letter write makes the service unhealthy."""
    body: dict[str, Any] = {"consumer": consumer.state}
    try:
        with store.connect(settings) as conn:
            store.ping(conn)
        body["database"] = "UP"
    except Exception as e:
        body["database"] = f"DOWN: {type(e).__name__}"
    ok = body["database"] == "UP" and consumer.state in ("starting", "running", "disabled")
    if consumer.last_error:
        body["last_error"] = consumer.last_error
    body["status"] = "UP" if ok else "DOWN"
    return JSONResponse(body, status_code=200 if ok else 503)


@app.get("/api/v1/notices")
def list_notices(meter_id: str | None = None, limit: int = Query(default=50, ge=1, le=500)) -> list[dict[str, Any]]:
    """Read-only, internal (published on 127.0.0.1 only), like usage-service's endpoint: notices change only through
    events. FastAPI writes the UUIDs and the timestamp as JSON text."""
    with store.connect(settings) as conn:
        return store.notices(conn, meter_id, limit)
