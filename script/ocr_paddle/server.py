"""Loopback-only PaddleOCR-VL 1.6 spotting, with original-pixel coordinates."""
import argparse
import base64
import binascii
import io
import json
import os
import re
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

MODEL_ID = "PaddlePaddle/PaddleOCR-VL-1.6"
REVISION = "c5630abae1d940eafe0697512a0325494b02ab42"
MAX_IMAGE = 20 * 1024 * 1024
MAX_BODY = 28 * 1024 * 1024
MAX_OUTPUT = 4 * 1024 * 1024
MAX_PIXELS = 640 * 640
ATTENTION = "sdpa"
TRANSFORM = "no-upscale-smart-resize-409600-v1"
LOC = r"<\|LOC_(\d+)\|>"
WRAPPED = re.compile(r"<\|TEXT_START\|>(.*?)<\|TEXT_END\|>\s*<\|LOC_BEGIN\|>((?:" + LOC + r"){8})<\|LOC_END\|>", re.S)
BARE = re.compile(r"([^<>]+?)((?:" + LOC + r"){8})", re.S)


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


class Engine:
    def __init__(self, device):
        self.requested_device = device
        self.device = "unloaded"
        self.model = self.processor = None
        self.cold = True

    def health(self):
        return {"provider": "paddleocr-vl-1.6", "mode": "spotting", "modelRevision": REVISION, "device": self.device, "cold": self.cold, "maxPixels": MAX_PIXELS, "attention": ATTENTION, "inputTransform": TRANSFORM}

    def load(self):
        import torch
        from transformers import AutoModelForImageTextToText, AutoProcessor
        self.device = self.requested_device
        if self.device == "auto":
            self.device = "mps" if torch.backends.mps.is_available() else "cpu"
        if self.device == "mps" and not torch.backends.mps.is_available():
            raise RuntimeError("mps_unavailable")
        self.processor = AutoProcessor.from_pretrained(MODEL_ID, revision=REVISION, local_files_only=True)
        self.model = AutoModelForImageTextToText.from_pretrained(
            MODEL_ID, revision=REVISION, local_files_only=True,
            dtype=torch.float16 if self.device == "mps" else torch.float32,
            attn_implementation=ATTENTION,
        ).to(self.device).eval()

    def recognize(self, image, right_to_left):
        import torch
        if self.model is None:
            self.load()
        width, height = image.size
        messages = [{"role": "user", "content": [{"type": "image", "image": image}, {"type": "text", "text": "Spotting:"}]}]
        inputs = self.processor.apply_chat_template(
            messages, add_generation_prompt=True, tokenize=True, return_dict=True, return_tensors="pt",
            images_kwargs={"size": {"shortest_edge": self.processor.image_processor.min_pixels, "longest_edge": MAX_PIXELS}},
        ).to(self.model.device)
        started = time.monotonic()
        with torch.inference_mode():
            outputs = self.model.generate(**inputs, max_new_tokens=2048, max_time=120, do_sample=False, use_cache=True)
        tokens = outputs[0][inputs["input_ids"].shape[-1]:]
        eos = self.model.generation_config.eos_token_id
        eos_ids = [eos] if isinstance(eos, int) else eos or []
        complete = bool(len(tokens) and int(tokens[-1]) in eos_ids)
        # Keep LOC special tokens; only strip the verified terminal EOS.
        raw = self.processor.decode(tokens[:-1] if complete else tokens, skip_special_tokens=False)
        blocks = parse_spotting(raw, width, height, complete)
        self.cold = False
        return {"width": width, "height": height, "blocks": blocks, "metadata": {"modelRevision": REVISION, "device": self.device, "mode": "spotting", "dtype": "float16" if self.device == "mps" else "float32", "maxPixels": MAX_PIXELS, "attention": ATTENTION, "inputTransform": TRANSFORM, "processedSize": {"width": int(inputs["image_grid_thw"][0][-1]) * self.processor.image_processor.patch_size, "height": int(inputs["image_grid_thw"][0][-2]) * self.processor.image_processor.patch_size}, "inferenceSeconds": time.monotonic() - started}, "rawText": raw}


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
            result = self.server.engine.recognize(image, payload["rightToLeft"])
            self.respond(200, result)
        except ValueError:
            self.respond(502, {"error": "invalid_or_incomplete_model_output"})
        except Exception:
            self.respond(503, {"error": "inference_unavailable"})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=19086)
    parser.add_argument("--device", choices=["auto", "mps", "cpu"], default="auto")
    args = parser.parse_args()
    os.environ.setdefault("HF_HOME", "/Volumes/code/.niratan-ocr/paddle-vl-1.6/hf")
    server = HTTPServer(("127.0.0.1", args.port), Handler)
    server.engine = Engine(args.device)
    print(f"PaddleOCR-VL-1.6 listening on 127.0.0.1:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
