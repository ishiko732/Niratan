import base64
import io
import unittest
from server import parse_spotting, decode_image


class FailureCaptureTests(unittest.TestCase):
    def test_existing_capture_is_not_removed_on_name_collision(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch, Mock
        from PIL import Image
        from server import capture_failure
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "config.json").write_text('{"captureFailures":true}')
            case = root / "case-existing"
            case.mkdir()
            (case / "keep.txt").write_text("keep")
            with patch("server.CAPTURE_ROOT", root), patch("server.CONFIG_PATH", root / "config.json"), patch("server.uuid.uuid4", return_value=Mock(hex="existing")), self.assertLogs("paddle_ocr"):
                capture_failure(Image.new("RGB", (1, 1)), "text", {})
            self.assertEqual((case / "keep.txt").read_text(), "keep")

    def test_disabled_by_default(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch
        from PIL import Image
        from server import capture_failure
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "captures"
            with patch("server.CAPTURE_ROOT", root), patch("server.CONFIG_PATH", Path(directory) / "config.json"):
                capture_failure(Image.new("RGB", (2, 3)), "private output", {})
            self.assertFalse(root.exists())

    def test_capture_is_complete_bounded_and_not_in_logs(self):
        import json
        import tempfile
        from pathlib import Path
        from unittest.mock import patch
        from PIL import Image
        from server import capture_failure, failure_capture_enabled, MAX_FAILURE_CAPTURES
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "captures"
            config = Path(directory) / "config.json"
            config.write_text('{"captureFailures": true}')
            with patch("server.CAPTURE_ROOT", root), patch("server.CONFIG_PATH", config), self.assertLogs("paddle_ocr", level="WARNING") as logs:
                self.assertEqual(MAX_FAILURE_CAPTURES, 50)
                (root / "archive" / "case-old").mkdir(parents=True)
                for _ in range(MAX_FAILURE_CAPTURES):
                    self.assertTrue(failure_capture_enabled())
                    capture_failure(Image.new("RGB", (2, 3), "red"), "private output", {"complete": True})
                self.assertFalse(failure_capture_enabled())
                capture_failure(Image.new("RGB", (2, 3), "red"), "private output", {})
            cases = list(root.glob("case-*"))
            self.assertEqual(len(cases), MAX_FAILURE_CAPTURES)
            self.assertTrue((root / "archive" / "case-old").is_dir())
            self.assertNotIn("private output", str(logs.output))
            for case in cases:
                self.assertEqual((case / "raw.txt").read_text(), "private output")
                self.assertTrue(json.loads((case / "metadata.json").read_text())["complete"])
                with Image.open(case / "input.png") as image:
                    self.assertEqual(image.size, (2, 3))
                    self.assertEqual(image.getpixel((0, 0)), (255, 0, 0))

    def test_config_is_reloaded_and_requires_a_boolean(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch
        from server import failure_capture_enabled
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            config = root / "config.json"
            with patch("server.CAPTURE_ROOT", root), patch("server.CONFIG_PATH", config):
                for content, expected in [('{"captureFailures":true}', True), ('{"captureFailures":false}', False),
                                          ('{"captureFailures":"true"}', False), ('{"captureFailures":1}', False),
                                          ('[]', False), ('broken', False), (' ' * 8193, False)]:
                    config.write_text(content, encoding="utf-8-sig")
                    self.assertEqual(failure_capture_enabled(), expected)

    def test_capture_io_failure_does_not_replace_ocr_error(self):
        import tempfile
        from pathlib import Path
        from unittest.mock import patch
        from PIL import Image
        from server import capture_failure
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "config.json").write_text('{"captureFailures": true}')
            with patch("server.CAPTURE_ROOT", root), patch("server.CONFIG_PATH", root / "config.json"), patch.object(Path, "write_bytes", side_effect=OSError("private path")), self.assertLogs("paddle_ocr") as logs:
                capture_failure(Image.new("RGB", (2, 3)), "private output", {})
            self.assertEqual(list(root.glob("case-*")), [])
            self.assertNotIn("private", str(logs.output))


class PreprocessingTests(unittest.TestCase):
    def test_retry_context_preserves_content_and_maps_coordinates(self):
        from PIL import Image
        from server import prepare_spotting, prepare_spotting_retry, restore_boxes
        original = Image.new("RGB", (27, 94), "black")
        prepared, rect = prepare_spotting(original)
        padded, rect = prepare_spotting_retry(prepared, rect, 112896)
        self.assertEqual(padded.size, (141, 188))
        self.assertEqual(rect, (57, 47, 27, 94))
        self.assertEqual(padded.getpixel((57, 47)), (0, 0, 0))
        self.assertEqual(padded.getpixel((0, 0)), (255, 255, 255))
        result = restore_boxes([{"box": [59, 50, 20, 80]}], original.size, rect)
        self.assertEqual(result[0]["box"], [2, 3, 20, 80])
        with self.assertRaisesRegex(ValueError, "spotting_outside_image"):
            restore_boxes([{"box": [0, 0, 10, 10]}], original.size, rect)

    def test_retry_context_does_not_expand_large_inputs(self):
        from PIL import Image
        from server import prepare_spotting_retry
        for size in [(640, 900), (2000, 2), (336, 336)]:
            image = Image.new("RGB", size)
            rect = (0, 0, *size)
            prepared, actual = prepare_spotting_retry(image, rect, 112896)
            self.assertIs(prepared, image)
            self.assertEqual(actual, rect)

    def test_device_pixel_budget_is_used_before_gpu_transfer(self):
        import sys
        from unittest.mock import MagicMock, patch
        from PIL import Image
        from server import Engine, MAX_PIXELS, CUDA_MAX_PIXELS
        for device, grid, accepted in [("cuda", [1, 78, 102], True), ("cuda", [1, 100, 100], False),
                                       ("mps", [1, 78, 102], False), ("cpu", [1, 78, 102], False)]:
            with self.subTest(device=device, grid=grid):
                engine = Engine(device)
                engine.device = device
                engine.model, engine.processor = MagicMock(), MagicMock()
                engine.model.generation_config.eos_token_id = 1
                engine.model.generate.return_value = [[99, 1]]
                engine.processor.image_processor.patch_size = 14
                inputs = MagicMock()
                inputs.to.return_value = inputs
                ids = MagicMock(); ids.shape = (1, 0)
                inputs.__getitem__.side_effect = {"input_ids": ids, "image_grid_thw": [grid]}.__getitem__
                engine.processor.apply_chat_template.return_value = inputs
                cap = CUDA_MAX_PIXELS if device == "cuda" else MAX_PIXELS
                self.assertEqual(engine.health()["maxPixels"], cap)
                with patch.dict(sys.modules, torch=MagicMock()), patch("server.time.monotonic", return_value=200):
                    if accepted:
                        engine._generate(Image.new("RGB", (1810, 1385)), 112896, 2048, 320)
                    else:
                        with self.assertRaisesRegex(ValueError, "input_pixel_budget_exceeded"), self.assertLogs("paddle_ocr"):
                            engine._generate(Image.new("RGB", (1810, 1385)), 112896, 2048, 320)
                size = engine.processor.apply_chat_template.call_args.kwargs["images_kwargs"]["size"]
                self.assertEqual(size, {"shortest_edge": 112896, "longest_edge": cap})
                self.assertEqual(inputs.to.call_count, int(accepted))
                self.assertEqual(engine.model.generate.call_count, int(accepted))

    def test_generation_budgets_are_checked_before_gpu_and_generate(self):
        import sys
        from unittest.mock import MagicMock, patch
        from PIL import Image
        from server import Engine
        for grid, limit, deadline, succeeds in [([1, 40, 20], 123, 220, True), ([1, 100, 100], 123, 220, False),
                                                ([1, 40, 20], 0, 220, False), ([1, 40, 20], 123, 200, False)]:
            engine = Engine("cuda")
            engine.model, engine.processor = MagicMock(), MagicMock()
            engine.model.generation_config.eos_token_id = 1
            engine.model.generate.return_value = [[99, 1]]
            engine.processor.image_processor.patch_size = 14
            engine.processor.decode.return_value = "text"
            inputs = MagicMock()
            inputs.to.return_value = inputs
            ids = MagicMock(); ids.shape = (1, 0)
            inputs.__getitem__.side_effect = {"input_ids": ids, "image_grid_thw": [grid]}.__getitem__
            engine.processor.apply_chat_template.return_value = inputs
            with patch.dict(sys.modules, torch=MagicMock()), patch("server.time.monotonic", return_value=200):
                if succeeds:
                    result = engine._generate(Image.new("RGB", (100, 100)), 112896, limit, deadline)
                    self.assertEqual(result, ("text", True, 2, 280, 560))
                    kwargs = engine.model.generate.call_args.kwargs
                    self.assertEqual(kwargs["max_time"], 20)
                    self.assertEqual(kwargs["max_new_tokens"], 123)
                else:
                    with self.assertRaises(ValueError):
                        engine._generate(Image.new("RGB", (100, 100)), 112896, limit, deadline)
            self.assertEqual(inputs.to.call_count, int(succeeds))
            self.assertEqual(engine.model.generate.call_count, int(succeeds))

    def test_rejected_output_logs_diagnostics_without_text(self):
        import sys
        from unittest.mock import MagicMock, patch
        from PIL import Image
        from server import Engine
        engine = Engine("cuda")
        engine.model, engine.processor = MagicMock(), MagicMock()
        engine.model.generation_config.eos_token_id = 1
        engine.model.generate.return_value = [[99, 1]]
        inputs = MagicMock()
        inputs.to.return_value = inputs
        ids = MagicMock()
        ids.shape = (1, 0)
        inputs.__getitem__.side_effect = {"input_ids": ids, "image_grid_thw": [[1, 40, 20]]}.__getitem__
        engine.processor.apply_chat_template.return_value = inputs
        engine.processor.image_processor.patch_size = 14
        engine.processor.image_processor.min_pixels = 112896
        engine.processor.decode.return_value = "PRIVATE_TEXT" + loc([68, 993, 932, 993, 932, 993, 68, 993])
        with patch.dict(sys.modules, torch=MagicMock()), patch("server.capture_failure"), self.assertLogs("paddle_ocr", level="WARNING") as logs:
            with self.assertRaisesRegex(ValueError, "invalid_spotting_box"):
                engine.recognize(Image.new("RGB", (66, 553)), True)
        message = " ".join(logs.output)
        for field in ["reason=invalid_spotting_box", "input=66x553", "canvas=277x553", "processed=280x560", "tokens=2", "eos=True"]:
            self.assertIn(field, message)
        self.assertNotIn("PRIVATE_TEXT", message)

    def test_ordinary_image_is_unchanged(self):
        from PIL import Image
        from server import prepare_spotting
        image = Image.new("RGB", (640, 900))
        prepared, rect = prepare_spotting(image)
        self.assertIs(prepared, image)
        self.assertEqual(rect, (0, 0, 640, 900))

    def test_narrow_vertical_crop_gets_white_context(self):
        from PIL import Image
        from server import prepare_spotting
        prepared, rect = prepare_spotting(Image.new("RGB", (66, 553), "black"))
        self.assertEqual(prepared.size, (277, 553))
        self.assertEqual(rect, (105, 0, 66, 553))
        self.assertEqual(prepared.getpixel((0, 0)), (255, 255, 255))
        self.assertEqual(prepared.getpixel((105, 0)), (0, 0, 0))

    def test_tall_input_padding_stays_within_pixel_budget(self):
        from PIL import Image
        from server import prepare_spotting, MAX_PIXELS
        prepared, rect = prepare_spotting(Image.new("RGB", (20, 40000)))
        self.assertLessEqual(prepared.width * prepared.height, MAX_PIXELS)
        self.assertGreater(rect[2], 0)

    def test_boxes_map_back_and_clip_to_original_crop(self):
        from server import restore_boxes
        blocks = [{"box": [95, 5, 85, 200], "text": "test", "isVertical": False}]
        result = restore_boxes(blocks, (132, 1106), (105, 0, 66, 553))
        self.assertEqual(result[0]["box"], [0, 10, 132, 400])
        self.assertTrue(result[0]["isVertical"])

    def test_padding_only_box_is_not_fabricated(self):
        from server import restore_boxes
        with self.assertRaisesRegex(ValueError, "spotting_outside_image"):
            restore_boxes([{"box": [0, 0, 10, 10]}], (66, 553), (105, 0, 66, 553))


class AdaptiveInferenceTests(unittest.TestCase):
    def test_cuda_result_and_failure_report_actual_budget(self):
        from PIL import Image
        from unittest.mock import patch
        from server import CUDA_MAX_PIXELS
        engine = self.engine()
        engine.device = "cuda"
        with patch.object(engine, "_generate", return_value=(self.valid(), True, 30, 1428, 1092)):
            result = engine.recognize(Image.new("RGB", (1810, 1385)), True)
        self.assertEqual(result["metadata"]["maxPixels"], CUDA_MAX_PIXELS)
        with patch.object(engine, "_generate", return_value=(self.valid(), False, 2048, 1428, 1092)), patch("server.capture_failure") as capture, self.assertLogs("paddle_ocr"):
            with self.assertRaisesRegex(ValueError, "generation_incomplete"):
                engine.recognize(Image.new("RGB", (1810, 1385)), True)
        self.assertEqual(capture.call_args.args[2]["maxPixels"], CUDA_MAX_PIXELS)

    def test_retry_budget_failure_keeps_original_failed_output(self):
        from PIL import Image
        from unittest.mock import patch
        engine = self.engine()
        with patch.object(engine, "_generate", side_effect=[("plain text", True, 5, 336, 364), ValueError("input_pixel_budget_exceeded")]) as generate, patch("server.capture_failure") as capture, self.assertLogs("paddle_ocr"):
            with self.assertRaisesRegex(ValueError, "input_pixel_budget_exceeded"):
                engine.recognize(Image.new("RGB", (100, 100)), True)
        self.assertEqual(generate.call_count, 2)
        capture.assert_called_once()
        self.assertEqual(capture.call_args.args[1], "plain text")
        self.assertEqual(capture.call_args.args[2]["retryFailure"], "input_pixel_budget_exceeded")

    def engine(self):
        from types import SimpleNamespace
        from server import Engine
        engine = Engine("cpu")
        engine.model = object()
        engine.processor = SimpleNamespace(image_processor=SimpleNamespace(min_pixels=112896))
        return engine

    def valid(self, text="text"):
        return text + loc([100, 100, 900, 100, 900, 900, 100, 900])

    def test_native_success_preserves_repeated_text_without_retry(self):
        from PIL import Image
        from unittest.mock import patch
        engine = self.engine()
        raw = self.valid("は" * 20)
        with patch.object(engine, "_generate", return_value=(raw, True, 30, 336, 364)) as generate, patch("server.capture_failure") as capture:
            result = engine.recognize(Image.new("RGB", (100, 100)), True)
        self.assertEqual(generate.call_count, 1)
        self.assertEqual(generate.call_args.args[1], 112896)
        self.assertEqual(result["blocks"][0]["text"], "は" * 20)
        capture.assert_not_called()

    def test_plain_text_retries_once_with_shared_budget_and_final_metadata(self):
        from PIL import Image
        from unittest.mock import patch
        from server import MIN_PIXELS
        engine = self.engine()
        clock = [100.0]
        raw = self.valid()
        calls = []
        def generate(image, minimum, limit, deadline):
            calls.append((minimum, limit, deadline))
            self.assertEqual(image.size, (123, 138))
            clock[0] += 3
            return ("plain text", True, 4, 336, 364) if len(calls) == 1 else (raw, True, 12, 588, 644)
        with patch.object(engine, "_generate", side_effect=generate), patch("server.time.monotonic", side_effect=lambda: clock[0]), patch("server.capture_failure") as capture, self.assertLogs("paddle_ocr"):
            result = engine.recognize(Image.new("RGB", (123, 138)), True)
        self.assertEqual(calls, [(112896, 2048, 220), (MIN_PIXELS, 2044, 220)])
        self.assertEqual(result["rawText"], raw)
        self.assertEqual(result["metadata"]["processedSize"], {"width": 588, "height": 644})
        self.assertEqual(result["metadata"]["attemptCount"], 2)
        self.assertEqual(result["metadata"]["inferenceSeconds"], 6)
        capture.assert_not_called()

    def test_retry_empty_eos_is_empty_but_empty_truncation_still_fails(self):
        from PIL import Image
        from unittest.mock import patch
        for complete in (True, False):
            engine = self.engine()
            with patch.object(engine, "_generate", side_effect=[("word", True, 2, 280, 420), ("", complete, 1, 560, 672)]) as generate, patch("server.capture_failure") as capture, self.assertLogs("paddle_ocr"):
                if complete:
                    result = engine.recognize(Image.new("RGB", (24, 36)), True)
                    self.assertEqual(result["blocks"], [])
                    self.assertEqual(result["metadata"]["attemptCount"], 2)
                    capture.assert_not_called()
                else:
                    with self.assertRaisesRegex(ValueError, "generation_incomplete"):
                        engine.recognize(Image.new("RGB", (24, 36)), True)
                    capture.assert_called_once()
            self.assertEqual(generate.call_count, 2)

    def test_third_failure_is_final_and_captured_once(self):
        from PIL import Image
        from unittest.mock import patch
        engine = self.engine()
        with patch.object(engine, "_generate", return_value=("plain text", True, 5, 336, 364)) as generate, patch("server.capture_failure") as capture, self.assertLogs("paddle_ocr"):
            with self.assertRaisesRegex(ValueError, "malformed_spotting"):
                engine.recognize(Image.new("RGB", (100, 100)), True)
        self.assertEqual(generate.call_count, 3)
        capture.assert_called_once()
        self.assertEqual(capture.call_args.args[2]["attemptCount"], 3)
        self.assertEqual(capture.call_args.args[2]["totalTokens"], 15)

    def test_context_is_only_third_attempt_and_shares_budget(self):
        from PIL import Image
        from unittest.mock import patch
        from server import MIN_PIXELS
        engine = self.engine()
        calls = []
        def generate(image, minimum, limit, deadline):
            calls.append((image.size, minimum, limit, deadline))
            return ("word", True, 3, 280, 448) if len(calls) < 3 else (self.valid(), True, 12, 532, 700)
        with patch.object(engine, "_generate", side_effect=generate), patch("server.time.monotonic", return_value=100), patch("server.capture_failure") as capture, self.assertLogs("paddle_ocr"):
            result = engine.recognize(Image.new("RGB", (27, 94)), True)
        self.assertEqual(calls, [((47, 94), 112896, 2048, 220), ((47, 94), MIN_PIXELS, 2045, 220), ((141, 188), MIN_PIXELS, 2042, 220)])
        self.assertEqual(result["metadata"]["attemptCount"], 3)
        capture.assert_not_called()

    def test_second_failure_does_not_retry_without_budget_or_new_canvas(self):
        from PIL import Image
        from unittest.mock import patch
        for size, count, complete, raw, end_time in [((640, 900), 4, True, "word", 100),
                ((24, 36), 2045, True, "word", 100), ((24, 36), 4, False, "word", 100),
                ((24, 36), 4, True, "text<|LOC_1|>", 100), ((24, 36), 4, True, "word", 220)]:
            engine = self.engine()
            clock = [100]
            calls = []
            def generate(*args):
                calls.append(args)
                if len(calls) == 1:
                    return "word", True, 3, 280, 448
                clock[0] = end_time
                return raw, complete, count, 532, 700
            with patch.object(engine, "_generate", side_effect=generate), patch("server.time.monotonic", side_effect=lambda: clock[0]), patch("server.capture_failure") as capture, self.assertLogs("paddle_ocr"):
                with self.assertRaises(ValueError):
                    engine.recognize(Image.new("RGB", size), True)
            self.assertEqual(len(calls), 2)
            capture.assert_called_once()

    def test_invalid_structure_truncation_and_exhausted_tokens_do_not_retry(self):
        from PIL import Image
        from unittest.mock import patch
        for raw, complete, count in [(self.valid(), False, 10), ("text" + loc([0] * 8), True, 10),
                                     ("text" + loc([1, 2]), True, 10), ("<|TEXT_START|>text", True, 10),
                                     ("plain text", True, 2048)]:
            engine = self.engine()
            with patch.object(engine, "_generate", return_value=(raw, complete, count, 336, 364)) as generate, patch("server.capture_failure"), self.assertLogs("paddle_ocr"):
                with self.assertRaises(ValueError):
                    engine.recognize(Image.new("RGB", (100, 100)), True)
            self.assertEqual(generate.call_count, 1)

    def test_exhausted_time_does_not_retry(self):
        from PIL import Image
        from unittest.mock import patch
        engine = self.engine()
        clock = [100.0]
        def generate(*_):
            clock[0] = 220
            return "plain text", True, 5, 336, 364
        with patch.object(engine, "_generate", side_effect=generate) as mock, patch("server.time.monotonic", side_effect=lambda: clock[0]), patch("server.capture_failure"), self.assertLogs("paddle_ocr"):
            with self.assertRaises(ValueError):
                engine.recognize(Image.new("RGB", (100, 100)), True)
        self.assertEqual(mock.call_count, 1)

    def test_empty_success_does_not_retry(self):
        from PIL import Image
        from unittest.mock import patch
        engine = self.engine()
        with patch.object(engine, "_generate", return_value=("", True, 1, 336, 364)) as generate:
            result = engine.recognize(Image.new("RGB", (100, 100)), True)
        self.assertEqual(result["blocks"], [])
        self.assertEqual(generate.call_count, 1)


class DeviceTests(unittest.TestCase):
    def test_listener_cannot_be_shared(self):
        from http.server import HTTPServer
        from unittest.mock import patch
        from server import Handler, main
        def check_listener(listener):
            with self.assertRaises(OSError):
                with HTTPServer(listener.server_address, Handler):
                    pass
        with patch("sys.argv", ["server.py", "--port", "0"]), patch("server.Engine"), patch("builtins.print"), patch.object(HTTPServer, "serve_forever", check_listener):
            main()

    def test_listen_address_is_explicit(self):
        from unittest.mock import patch
        from server import main
        for args, host in [([], "127.0.0.1"), (["--host", "100.77.59.20", "--device", "cuda"], "100.77.59.20")]:
            with patch("sys.argv", ["server.py", *args]), patch("server.HTTPServer") as server, patch("server.Engine") as engine, patch("builtins.print"):
                engine.return_value.warmup.side_effect = lambda: self.assertFalse(server.return_value.server_activate.called)
                main()
                engine.return_value.warmup.assert_called_once_with()
                self.assertEqual(server.call_args.args[0], (host, 19086))

    def test_warmup_failure_does_not_listen(self):
        from unittest.mock import patch
        from server import main
        with patch("sys.argv", ["server.py"]), patch("server.Engine") as engine, patch("server.HTTPServer") as server, patch("builtins.print"):
            engine.return_value.warmup.side_effect = RuntimeError("warmup failed")
            with self.assertRaisesRegex(RuntimeError, "warmup failed"):
                main()
            server.return_value.server_activate.assert_not_called()
            server.return_value.server_close.assert_called_once()

    def test_busy_port_does_not_load_model(self):
        from unittest.mock import patch
        from server import main
        with patch("sys.argv", ["server.py"]), patch("server.Engine") as engine, patch("server.HTTPServer") as server:
            server.return_value.server_bind.side_effect = OSError("address in use")
            with self.assertRaises(OSError):
                main()
            engine.assert_not_called()
            server.return_value.server_close.assert_called_once()

    def test_warmup_uses_real_inference_path(self):
        from unittest.mock import patch
        from server import Engine
        engine = Engine("cuda")
        with patch.object(engine, "recognize") as recognize:
            engine.warmup()
            image, rtl = recognize.call_args.args
            self.assertEqual(image.size, (640, 160))
            self.assertEqual(image.mode, "RGB")
            self.assertFalse(rtl)
            self.assertLess(image.getextrema()[0][0], 255)

    def test_device_selection_and_dtype(self):
        import sys
        from unittest.mock import MagicMock, patch
        from server import Engine
        for requested, cuda, mps, expected in [
            ("auto", True, False, "cuda"), ("auto", False, True, "mps"),
            ("auto", False, False, "cpu"), ("cpu", True, False, "cpu"),
            ("cuda", True, False, "cuda"),
        ]:
            with self.subTest(requested=requested, expected=expected):
                torch, transformers = MagicMock(), MagicMock()
                torch.cuda.is_available.return_value = cuda
                torch.backends.mps.is_available.return_value = mps
                with patch.dict(sys.modules, torch=torch, transformers=transformers):
                    engine = Engine(requested)
                    engine.load()
                    self.assertEqual(engine.device, expected)
                    kwargs = transformers.AutoModelForImageTextToText.from_pretrained.call_args.kwargs
                    self.assertEqual(kwargs["dtype"], torch.float32 if expected == "cpu" else torch.float16)
                    self.assertTrue(kwargs["local_files_only"])

    def test_explicit_cuda_never_falls_back(self):
        import sys
        from unittest.mock import MagicMock, patch
        from server import Engine
        torch = MagicMock()
        torch.cuda.is_available.return_value = False
        with patch.dict(sys.modules, torch=torch, transformers=MagicMock()):
            with self.assertRaisesRegex(RuntimeError, "cuda_unavailable"):
                Engine("cuda").load()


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

    def test_vertical_fixture_zero_height_remains_invalid(self):
        raw = "る" + loc([68, 993, 932, 993, 932, 993, 68, 993])
        with self.assertRaisesRegex(ValueError, "invalid_spotting_box"):
            parse_spotting(raw, 66, 553)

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
            response = urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5)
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
                with self.assertLogs("paddle_ocr", level="WARNING") as logs:
                    status, result = self.request("/recognize", payload)
                self.assertEqual(status, expected)
                self.assertNotIn("private", str(result))
                self.assertNotIn("private", str(logs.output))
                self.assertIn(f"status={expected}", str(logs.output))
                self.assertIn("input=1x1", str(logs.output))
        finally:
            self.server.engine.recognize = original


if __name__ == "__main__":
    unittest.main()
