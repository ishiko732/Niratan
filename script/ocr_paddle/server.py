"""PaddleOCR-VL 1.6 spotting, loopback by default, with original-pixel coordinates."""
import argparse
import base64
import binascii
import io
import json
import logging
import os
from pathlib import Path
import re
import shutil
import socket
import time
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer

MODEL_ID = "PaddlePaddle/PaddleOCR-VL-1.6"
REVISION = "c5630abae1d940eafe0697512a0325494b02ab42"
MAX_IMAGE = 20 * 1024 * 1024
MAX_BODY = 28 * 1024 * 1024
MAX_OUTPUT = 4 * 1024 * 1024
MAX_FAILURE_CAPTURES = 50
MAX_PIXELS = 640 * 640
CUDA_MAX_PIXELS = 1_605_632
MIN_PIXELS = MAX_PIXELS * 7 // 8
ATTENTION = "sdpa"
TRANSFORM = "native-high-context-retry-device-budget-v7"
LOGGER = logging.getLogger("paddle_ocr")
CAPTURE_ROOT = Path(__file__).resolve().parent / "failure-captures"
CONFIG_PATH = Path(__file__).resolve().parent / "config.json"
LOC = r"<\|LOC_(\d+)\|>"
WRAPPED = re.compile(r"<\|TEXT_START\|>(.*?)<\|TEXT_END\|>\s*<\|LOC_BEGIN\|>((?:" + LOC + r"){8})<\|LOC_END\|>", re.S)
BARE = re.compile(r"([^<>]+?)((?:" + LOC + r"){8})", re.S)


def failure_capture_enabled():
    try:
        with CONFIG_PATH.open(encoding="utf-8-sig") as config_file:
            source = config_file.read(8193)
        if len(source) > 8192:
            return False
        config = json.loads(source)
        return isinstance(config, dict) and config.get("captureFailures") is True and sum(p.is_dir() for p in CAPTURE_ROOT.glob("case-*")) < MAX_FAILURE_CAPTURES
    except (OSError, ValueError):
        return False


def capture_failure(image, raw, details):
    if not failure_capture_enabled():
        return
    folder = None
    try:
        encoded = io.BytesIO()
        image.save(encoded, format="PNG")
        if encoded.tell() > MAX_IMAGE or len(raw.encode("utf-8")) > MAX_OUTPUT:
            LOGGER.warning("failure_capture_skipped reason=size_limit")
            return
        CAPTURE_ROOT.mkdir(exist_ok=True)
        candidate = CAPTURE_ROOT / ("case-" + uuid.uuid4().hex)
        # Inherit the operator-configured capture ACL, including diagnostic read access.
        candidate.mkdir()
        folder = candidate
        (folder / "input.png").write_bytes(encoded.getvalue())
        (folder / "raw.txt").write_text(raw, encoding="utf-8")
        (folder / "metadata.json").write_text(json.dumps({
            **details, "capturedAt": time.time(), "modelRevision": REVISION,
            "inputTransform": TRANSFORM, "maxPixels": details.get("maxPixels", MAX_PIXELS),
        }, ensure_ascii=False, indent=2), encoding="utf-8")
        LOGGER.warning("failure_capture_saved case=%s", folder.name)
    except (OSError, ValueError) as error:
        if folder is not None:
            shutil.rmtree(folder, ignore_errors=True)
        LOGGER.error("failure_capture_failed exception=%s", type(error).__name__)


def parse_spotting(raw, width, height, complete=True):
    if not complete:
        raise ValueError("generation_incomplete")
    if len(raw.encode("utf-8")) > MAX_OUTPUT:
        raise ValueError("output_too_large")
    if not raw.strip():
        return []
    pattern = WRAPPED if "<|TEXT_START|>" in raw else BARE
    blocks, end = [], 0
    for match in pattern.finditer(raw):
        if raw[end:match.start()].strip():
            raise ValueError("malformed_spotting")
        text = match.group(1).strip()
        coords = [int(n) for n in re.findall(LOC, match.group(2))]
        if not text or len(text) > 16384 or any(n > 1000 for n in coords):
            raise ValueError("invalid_spotting")
        xs, ys = coords[::2], coords[1::2]
        x, y = min(xs) / 1000 * width, min(ys) / 1000 * height
        w, h = (max(xs) - min(xs)) / 1000 * width, (max(ys) - min(ys)) / 1000 * height
        if w <= 0 or h <= 0:
            raise ValueError("invalid_spotting_box")
        blocks.append({"box": [x, y, w, h], "text": text, "isVertical": h > w * 1.5})
        if len(blocks) > 4096:
            raise ValueError("too_many_blocks")
        end = match.end()
    if raw[end:].strip() or not blocks:
        raise ValueError("malformed_spotting")
    return blocks


def decode_image(payload):
    from PIL import Image, UnidentifiedImageError
    if not isinstance(payload, dict) or not isinstance(payload.get("image"), str) or not isinstance(payload.get("rightToLeft"), bool):
        raise ValueError("invalid_request")
    if len(payload["image"]) > ((MAX_IMAGE + 2) // 3) * 4:
        raise ValueError("image_too_large")
    try:
        encoded = base64.b64decode(payload["image"], validate=True)
    except (binascii.Error, ValueError):
        raise ValueError("invalid_image") from None
    if len(encoded) > MAX_IMAGE:
        raise ValueError("image_too_large")
    try:
        image = Image.open(io.BytesIO(encoded))
        if image.format != "PNG" or image.width * image.height > 40_000_000:
            raise ValueError("invalid_image_dimensions_or_format")
        image.load()
        return image.convert("RGB")
    except (UnidentifiedImageError, OSError, Image.DecompressionBombError):
        raise ValueError("invalid_image") from None


def prepare_spotting(image):
    from PIL import Image
    if image.height <= image.width * 2:
        return image, (0, 0, image.width, image.height)
    content = image.copy()
    # A 2:1 canvas fits the pixel budget at 896px, a processor resize step of 28px.
    content.thumbnail((896, 896), Image.Resampling.LANCZOS)
    canvas = Image.new("RGB", ((content.height + 1) // 2, content.height), "white")
    left = (canvas.width - content.width) // 2
    canvas.paste(content, (left, 0))
    return canvas, (left, 0, content.width, content.height)


def restore_boxes(blocks, original_size, content_rect):
    left, top, width, height = content_rect
    sx, sy = original_size[0] / width, original_size[1] / height
    for block in blocks:
        x, y, w, h = block["box"]
        x0, y0 = max(0, x - left), max(0, y - top)
        x1, y1 = min(width, x + w - left), min(height, y + h - top)
        if x1 <= x0 or y1 <= y0:
            raise ValueError("spotting_outside_image")
        block["box"] = [x0 * sx, y0 * sy, (x1 - x0) * sx, (y1 - y0) * sy]
        block["isVertical"] = block["box"][3] > block["box"][2] * 1.5
    return blocks


def prepare_spotting_retry(prepared, content_rect, native_minimum):
    from PIL import ImageOps
    if prepared.width * prepared.height >= native_minimum or max(prepared.size) > 896:
        return prepared, content_rect
    # Tight tiny crops can yield text without locations; give spotting background context.
    border = max(8, max(prepared.size) // 2)
    left, top, width, height = content_rect
    return ImageOps.expand(prepared, border=border, fill="white"), (left + border, top + border, width, height)


class Engine:
    def __init__(self, device):
        self.requested_device = device
        self.device = "unloaded"
        self.model = self.processor = None
        self.cold = True

    @property
    def max_pixels(self):
        # The Mac memory cap discards small page text; CUDA has a separately verified budget.
        return CUDA_MAX_PIXELS if self.device == "cuda" else MAX_PIXELS

    def health(self):
        return {"provider": "paddleocr-vl-1.6", "mode": "spotting", "modelRevision": REVISION, "device": self.device, "cold": self.cold, "maxPixels": self.max_pixels, "attention": ATTENTION, "inputTransform": TRANSFORM, "failureCaptureEnabled": failure_capture_enabled()}

    def warmup(self):
        from PIL import Image, ImageDraw, ImageFont
        image = Image.new("RGB", (640, 160), "white")
        ImageDraw.Draw(image).text((25, 45), "PaddleOCR test 123", font=ImageFont.load_default(size=44), fill="black")
        self.recognize(image, False)

    def load(self):
        import torch
        from transformers import AutoModelForImageTextToText, AutoProcessor
        self.device = self.requested_device
        if self.device == "auto":
            self.device = "cuda" if torch.cuda.is_available() else "mps" if torch.backends.mps.is_available() else "cpu"
        if self.device == "cuda" and not torch.cuda.is_available():
            raise RuntimeError("cuda_unavailable")
        if self.device == "mps" and not torch.backends.mps.is_available():
            raise RuntimeError("mps_unavailable")
        self.processor = AutoProcessor.from_pretrained(MODEL_ID, revision=REVISION, local_files_only=True)
        self.model = AutoModelForImageTextToText.from_pretrained(
            MODEL_ID, revision=REVISION, local_files_only=True,
            dtype=torch.float16 if self.device in ("mps", "cuda") else torch.float32,
            attn_implementation=ATTENTION,
        ).to(self.device).eval()

    def _generate(self, prepared, minimum, token_limit, deadline):
        import torch
        messages = [{"role": "user", "content": [{"type": "image", "image": prepared}, {"type": "text", "text": "Spotting:"}]}]
        inputs = self.processor.apply_chat_template(
            messages, add_generation_prompt=True, tokenize=True, return_dict=True, return_tensors="pt",
            images_kwargs={"size": {"shortest_edge": minimum, "longest_edge": self.max_pixels}},
        )
        processed_width = int(inputs["image_grid_thw"][0][-1]) * self.processor.image_processor.patch_size
        processed_height = int(inputs["image_grid_thw"][0][-2]) * self.processor.image_processor.patch_size
        if not (processed_width > 0 and processed_height > 0 and processed_width * processed_height <= self.max_pixels):
            LOGGER.warning("input_budget_exceeded processed=%sx%s cap=%s", processed_width, processed_height, self.max_pixels)
            raise ValueError("input_pixel_budget_exceeded")
        if token_limit <= 0 or time.monotonic() >= deadline:
            raise ValueError("generation_budget_exhausted")
        inputs = inputs.to(self.model.device)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise ValueError("generation_budget_exhausted")
        with torch.inference_mode():
            outputs = self.model.generate(**inputs, max_new_tokens=token_limit, max_time=remaining, do_sample=False, use_cache=True)
        tokens = outputs[0][inputs["input_ids"].shape[-1]:]
        eos = self.model.generation_config.eos_token_id
        eos_ids = [eos] if isinstance(eos, int) else eos or []
        complete = bool(len(tokens) and int(tokens[-1]) in eos_ids)
        raw = self.processor.decode(tokens[:-1] if complete else tokens, skip_special_tokens=False)
        return raw, complete, len(tokens), processed_width, processed_height

    def recognize(self, image, right_to_left):
        if self.model is None:
            self.load()
        width, height = image.size
        started = time.monotonic()
        deadline = started + 120
        remaining_tokens = 2048
        prepared, content_rect = prepare_spotting(image)
        native_minimum = self.processor.image_processor.min_pixels
        last_failure = None
        for attempt, minimum in enumerate((native_minimum, MIN_PIXELS, MIN_PIXELS), start=1):
            try:
                raw, complete, token_count, processed_width, processed_height = self._generate(
                    prepared, minimum, remaining_tokens, deadline)
            except ValueError as error:
                if last_failure is not None:
                    previous_raw, details = last_failure
                    capture_failure(image, previous_raw, {**details, "retryFailure": str(error)})
                raise
            remaining_tokens -= token_count
            try:
                blocks = parse_spotting(raw, prepared.width, prepared.height, complete)
                blocks = restore_boxes(blocks, (width, height), content_rect)
            except ValueError as error:
                LOGGER.warning("output_rejected reason=%s attempt=%s input=%sx%s canvas=%sx%s processed=%sx%s tokens=%s eos=%s seconds=%.3f",
                               error, attempt, width, height, prepared.width, prepared.height, processed_width, processed_height,
                               token_count, complete, time.monotonic() - started)
                details = {
                    "reason": str(error), "inputSize": [width, height], "canvasSize": list(prepared.size),
                    "processedSize": [processed_width, processed_height], "contentRect": list(content_rect),
                    "tokenCount": token_count, "complete": complete, "rightToLeft": right_to_left,
                    "attemptCount": attempt, "totalTokens": 2048 - remaining_tokens,
                    "maxPixels": self.max_pixels,
                    "device": self.device, "inferenceSeconds": time.monotonic() - started,
                }
                last_failure = (raw, details)
                if (complete and raw.strip()
                        and "<|" not in raw and str(error) == "malformed_spotting"
                        and remaining_tokens > 0 and time.monotonic() < deadline):
                    if attempt == 1 and native_minimum < MIN_PIXELS:
                        LOGGER.info("retry_text_only_output input=%sx%s min_pixels=%s", width, height, MIN_PIXELS)
                        continue
                    if attempt == 2:
                        padded, padded_rect = prepare_spotting_retry(prepared, content_rect, native_minimum)
                        if padded is not prepared:
                            prepared, content_rect = padded, padded_rect
                            LOGGER.info("retry_text_only_context input=%sx%s min_pixels=%s", width, height, MIN_PIXELS)
                            continue
                capture_failure(image, raw, details)
                raise
            self.cold = False
            return {"width": width, "height": height, "blocks": blocks, "metadata": {
                "modelRevision": REVISION, "device": self.device, "mode": "spotting",
                "dtype": "float16" if self.device in ("mps", "cuda") else "float32",
                "maxPixels": self.max_pixels, "attention": ATTENTION, "inputTransform": TRANSFORM,
                "processedSize": {"width": processed_width, "height": processed_height},
                "attemptCount": attempt, "inferenceSeconds": time.monotonic() - started,
            }, "rawText": raw}


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(15)

    def log_message(self, *_):
        pass

    def respond(self, status, payload):
        encoded = json.dumps(payload, ensure_ascii=False, allow_nan=False).encode("utf-8")
        if len(encoded) > MAX_OUTPUT:
            status, encoded = 502, b'{"error":"output_too_large"}'
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            pass
        self.close_connection = True

    def do_GET(self):
        if self.path == "/health":
            self.respond(200, self.server.engine.health())
        else:
            self.respond(404, {"error": "not_found"})

    def do_POST(self):
        if self.path != "/recognize":
            return self.respond(404, {"error": "not_found"})
        try:
            if self.headers.get("Origin") or self.headers.get("Transfer-Encoding"):
                raise ValueError("invalid_request")
            if self.headers.get_content_type() != "application/json":
                raise ValueError("invalid_content_type")
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_BODY:
                raise ValueError("invalid_request_size")
            body = self.rfile.read(length)
            if len(body) != length:
                raise ValueError("incomplete_request")
            payload = json.loads(body)
            image = decode_image(payload)
        except (ValueError, UnicodeError, TimeoutError):
            return self.respond(400, {"error": "invalid_request"})
        try:
            started = time.monotonic()
            result = self.server.engine.recognize(image, payload["rightToLeft"])
            LOGGER.info("recognize status=200 input=%sx%s blocks=%s seconds=%.3f", image.width, image.height,
                        len(result["blocks"]), time.monotonic() - started)
            self.respond(200, result)
        except ValueError:
            LOGGER.warning("recognize status=502 input=%sx%s seconds=%.3f", image.width, image.height, time.monotonic() - started)
            self.respond(502, {"error": "invalid_or_incomplete_model_output"})
        except Exception as error:
            LOGGER.error("recognize status=503 input=%sx%s exception=%s seconds=%.3f", image.width, image.height,
                         type(error).__name__, time.monotonic() - started)
            self.respond(503, {"error": "inference_unavailable"})


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=19086)
    parser.add_argument("--device", choices=["auto", "mps", "cuda", "cpu"], default="auto")
    args = parser.parse_args()
    os.environ.setdefault("HF_HOME", "/Volumes/code/.niratan-ocr/paddle-vl-1.6/hf")
    server = HTTPServer((args.host, args.port), Handler, bind_and_activate=False)
    try:
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
            server.allow_reuse_address = False
            server.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        server.server_bind()
        server.engine = Engine(args.device)
        print("Warming up PaddleOCR-VL-1.6...", flush=True)
        server.engine.warmup()
        server.server_activate()
        print(f"PaddleOCR-VL-1.6 listening on {args.host}:{args.port}", flush=True)
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
