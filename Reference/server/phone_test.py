"""Private camera test for iPhone Safari. Serve over tailnet HTTPS only."""

import os
from pathlib import Path

import httpx
from fastapi import FastAPI, Request, Response
from fastapi.responses import FileResponse
from fastapi.staticfiles import StaticFiles

root = Path(__file__).parent
assets = root / "vendor/phone-test"
upstream = f'http://{os.environ["LIPSYNC_HOST"]}:8765'
app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
app.mount("/wasm", StaticFiles(directory=assets / "package/wasm"), name="wasm")


@app.get("/")
def index():
    return FileResponse(root / "phone/index.html", headers={
        "Cache-Control": "no-store", "Permissions-Policy": "camera=(self), microphone=()",
        "Content-Security-Policy": "default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; "
                                   "style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'",
    })


@app.get("/camera.js")
def camera():
    return FileResponse(root / "phone/camera.js", media_type="text/javascript", headers={"Cache-Control": "no-store"})


@app.get("/vision.mjs")
def vision():
    return FileResponse(assets / "package/vision_bundle.mjs", media_type="text/javascript")


@app.get("/face.task")
def model():
    return FileResponse(assets / "face_landmarker.task")


@app.api_route("/health", methods=["GET"])
@app.api_route("/v1/calibration", methods=["GET"])
@app.api_route("/v1/calibrate", methods=["POST"])
@app.api_route("/v1/correct", methods=["POST"])
@app.api_route("/v1/train", methods=["POST"])
@app.api_route("/v1/preview", methods=["POST"])
@app.api_route("/v1/decode", methods=["POST"])
async def forward(request: Request):
    # Let the inference server check the supplied bearer. Never hand out its token.
    headers = {"Authorization": request.headers.get("authorization", "")}
    body = None
    if request.method == "POST":
        if not request.headers.get("content-type", "").startswith("multipart/form-data"):
            return Response(status_code=415)
        headers["Content-Type"] = request.headers["content-type"]
        body = bytearray()
        limit = 100 * 88 * 88 + 16384 if request.url.path == "/v1/preview" else 3_600_000
        async for chunk in request.stream():
            if len(body) + len(chunk) > limit:
                return Response(status_code=413)
            body.extend(chunk)
        body = bytes(body)
    try:
        async with httpx.AsyncClient(trust_env=False, timeout=48) as client:
            reply = await client.request(request.method, upstream + request.url.path, headers=headers, content=body)
        return Response(reply.content, reply.status_code, media_type="application/json",
                        headers={"Cache-Control": "no-store"})
    except httpx.HTTPError:
        return Response(status_code=503)
