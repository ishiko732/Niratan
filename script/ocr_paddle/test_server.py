import base64
import io
import unittest
from server import parse_spotting, decode_image


def loc(values):
    return "".join(f"<|LOC_{v}|>" for v in values)


class SpottingTests(unittest.TestCase):
    def test_wrapped(self):
        raw = "<|TEXT_START|>こんにちは<|TEXT_END|><|LOC_BEGIN|>" + loc([100, 200, 300, 200, 300, 400, 100, 400]) + "<|LOC_END|>"
        self.assertEqual(parse_spotting(raw, 1000, 500)[0], {"box": [100.0, 100.0, 200.0, 100.0], "text": "こんにちは", "isVertical": False})

    def test_bare_and_vertical(self):
        raw = "日本語" + loc([100, 0, 200, 0, 200, 1000, 100, 1000])
        self.assertTrue(parse_spotting(raw, 100, 500)[0]["isVertical"])

    def test_empty(self):
        self.assertEqual(parse_spotting("", 100, 100), [])

    def test_rejects_malformed_and_truncated(self):
        for raw in ["unlocalized text", "a" + loc([1, 2]), "a" + loc([1001, 0, 2, 0, 2, 2, 0, 2]), "a" + loc([0] * 8), "a" + loc([0, 0, 2, 0, 2, 2, 0, 2]) + "leftover"]:
            with self.assertRaises(ValueError):
                parse_spotting(raw, 100, 100)
        with self.assertRaises(ValueError):
            parse_spotting("", 100, 100, complete=False)

    def test_png(self):
        from PIL import Image
        data = io.BytesIO()
        Image.new("RGB", (100, 50)).save(data, format="PNG")
        payload = {"image": base64.b64encode(data.getvalue()).decode(), "rightToLeft": True}
        self.assertEqual(decode_image(payload).size, (100, 50))
        for invalid in [{}, {**payload, "image": "!"}, {**payload, "rightToLeft": "true"}]:
            with self.assertRaises(ValueError):
                decode_image(invalid)

class HTTPTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        from http.server import HTTPServer
        from server import Handler
        import threading
        class FakeEngine:
            def health(self):
                return {"provider": "paddleocr-vl-1.6", "mode": "spotting", "modelRevision": "revision", "device": "test", "cold": False}
            def recognize(self, image, right_to_left):
                return {"width": image.width, "height": image.height, "blocks": [], "metadata": {"modelRevision": "revision", "device": "test", "mode": "spotting"}}
        cls.server = HTTPServer(("127.0.0.1", 0), Handler)
        cls.server.engine = FakeEngine()
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.url = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join()

    def request(self, path, payload=None, headers=None):
        import urllib.request
        import urllib.error
        headers = {"Content-Type": "application/json", **(headers or {})}
        request = urllib.request.Request(self.url + path, data=payload, headers=headers)
        try:
            response = urllib.request.urlopen(request, timeout=5)
        except urllib.error.HTTPError as error:
            response = error
        import json
        return response.status, json.loads(response.read())

    def test_health_and_not_found(self):
        self.assertEqual(self.request("/health")[1]["provider"], "paddleocr-vl-1.6")
        self.assertEqual(self.request("/missing")[0], 404)

    def test_origin_size_and_invalid_request(self):
        self.assertEqual(self.request("/recognize", b"{}", {"Origin": "https://example.com"})[0], 400)
        self.assertEqual(self.request("/recognize", b"{}", {"Content-Length": str(29 * 1024 * 1024)})[0], 400)
        self.assertEqual(self.request("/recognize", b"{}")[0], 400)
        self.assertEqual(self.request("/recognize", b"{")[0], 400)

    def test_normal_image(self):
        import json
        from PIL import Image
        buffer = io.BytesIO()
        Image.new("RGB", (50, 30)).save(buffer, format="PNG")
        status, result = self.request("/recognize", json.dumps({"image": base64.b64encode(buffer.getvalue()).decode(), "rightToLeft": True}).encode())
        self.assertEqual(status, 200)
        self.assertEqual((result["width"], result["height"]), (50, 30))

    def test_sanitized_engine_errors(self):
        import json
        from PIL import Image
        buffer = io.BytesIO()
        Image.new("RGB", (1, 1)).save(buffer, format="PNG")
        payload = json.dumps({"image": base64.b64encode(buffer.getvalue()).decode(), "rightToLeft": False}).encode()
        original = self.server.engine.recognize
        try:
            for error, expected in [(ValueError("private image text"), 502), (RuntimeError("private local path"), 503)]:
                def fail(*_, error=error):
                    raise error
                self.server.engine.recognize = fail
                status, result = self.request("/recognize", payload)
                self.assertEqual(status, expected)
                self.assertNotIn("private", str(result))
        finally:
            self.server.engine.recognize = original


if __name__ == "__main__":
    unittest.main()
