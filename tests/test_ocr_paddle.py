"""PaddleOcrBackend without PaddleOCR: a fake module stands in for it, so no model is ever loaded here."""

import math
import sys
import unittest
from types import SimpleNamespace
from typing import Any
from unittest import mock

from engine import EngineConfig
from engine.ocr_paddle import PaddleOcrBackend, _estimate_skew_angle, _extract_tokens_and_polys


def _box(x1: float, y1: float, x2: float, y2: float, *, tilt: float = 0.0) -> list[list[float]]:
    """The four corners of a text box, turned by tilt degrees around the page origin."""
    c, s = math.cos(math.radians(tilt)), math.sin(math.radians(tilt))
    return [[x * c - y * s, x * s + y * c] for x, y in ((x1, y1), (x2, y1), (x2, y2), (x1, y2))]


def _result(*items: tuple[str, float, list[list[float]]]) -> dict[str, Any]:
    return {"rec_texts": [t for t, _, _ in items], "rec_scores": [s for _, s, _ in items], "rec_polys": [p for _, _, p in items]}


class _Reader:
    """Answers predict() with one prepared list of results per page."""

    def __init__(self, *pages: list[Any]) -> None:
        self.pages = list(pages)
        self.seen: list[Any] = []

    def predict(self, image: Any) -> list[Any]:
        self.seen.append(image)
        return self.pages[len(self.seen) - 1]


def _recognize(*pages: list[Any], config: EngineConfig | None = None) -> list[Any]:
    backend = PaddleOcrBackend(config)
    backend._ocr = _Reader(*pages)
    return backend.recognize_pages([f"page {i}" for i in range(len(pages))])  # type: ignore[misc]


class TestModelSettings(unittest.TestCase):
    def client_kwargs(self, config: EngineConfig | None = None) -> dict[str, Any]:
        paddle = mock.Mock()
        with mock.patch.dict(sys.modules, {"paddleocr": SimpleNamespace(PaddleOCR=paddle)}):
            backend = PaddleOcrBackend(config)
            paddle.assert_not_called()  # loading waits for the first page
            self.assertIs(backend._get_client(), backend._get_client())
        paddle.assert_called_once()  # and happens once
        return dict(paddle.call_args.kwargs)

    def test_the_korean_models_and_the_tuned_thresholds_are_asked_for(self) -> None:
        self.assertEqual(
            self.client_kwargs(),
            {
                "text_detection_model_name": "PP-OCRv5_mobile_det",
                "text_recognition_model_name": "korean_PP-OCRv5_mobile_rec",
                "use_doc_orientation_classify": False,
                "use_doc_unwarping": False,
                "use_textline_orientation": False,
                "return_word_box": False,
                "text_det_thresh": 0.25,
                "text_det_box_thresh": 0.45,
                "text_det_unclip_ratio": 1.6,
            },
        )

    def test_the_config_reaches_paddleocr(self) -> None:
        kwargs = self.client_kwargs(EngineConfig(use_doc_unwarping=True, text_det_thresh=0.3))
        self.assertEqual((kwargs["use_doc_unwarping"], kwargs["text_det_thresh"]), (True, 0.3))


class TestUnwarping(unittest.TestCase):
    def test_pages_are_flattened_by_one_model_that_reads_nothing(self) -> None:
        paddle = SimpleNamespace(PaddleOCR=mock.Mock(), DocPreprocessor=mock.Mock())
        paddle.DocPreprocessor.return_value.predict.side_effect = lambda page: [{"output_img": f"flat {page}"}]
        backend: Any = PaddleOcrBackend(EngineConfig(use_doc_orientation_classify=True))
        with mock.patch.dict(sys.modules, {"paddleocr": paddle}):
            self.assertEqual(backend.unwarp(["a", "b"]), ["flat a", "flat b"])
            self.assertEqual(backend.unwarp(["c"]), ["flat c"])
        paddle.DocPreprocessor.assert_called_once_with(use_doc_orientation_classify=True, use_doc_unwarping=True)
        paddle.PaddleOCR.assert_not_called()  # no second detector and recognizer


class TestReadingResults(unittest.TestCase):
    def test_tokens_carry_text_score_box_and_page(self) -> None:
        first = [_result((" 합계 ", 0.9, _box(10, 100, 90, 120)), ("  ", 0.9, _box(0, 0, 5, 5)), ("5,000", 0.8, _box(200, 101, 260, 121)))]
        lines = _recognize(first, [_result(("승인번호", 0.7, _box(10, 10, 90, 30)))])
        self.assertEqual([(line.text, line.page) for line in lines], [("합계 5,000", 1), ("승인번호", 2)])  # the blank is dropped
        token = lines[0].tokens[1]
        self.assertEqual((token.confidence, token.bbox.x1, token.bbox.y2, token.page), (0.8, 200.0, 121.0, 1))

    def test_a_page_may_come_back_in_several_results_or_none(self) -> None:
        parts = [_result(("가", 0.9, _box(10, 10, 30, 30))), _result(("나", 0.9, _box(10, 60, 30, 80)))]
        self.assertEqual([line.text for line in _recognize(parts)], ["가", "나"])
        self.assertEqual(_recognize([]), [])
        self.assertEqual(_recognize([_result()]), [])

    def test_missing_scores_and_boxes_do_not_lose_the_text(self) -> None:
        tokens, polys = _extract_tokens_and_polys({"rec_texts": ["가", "나"], "rec_scores": [0.9], "rec_polys": [], "dt_polys": [_box(1, 2, 3, 4)]}, page=3)
        self.assertEqual([(t.text, t.confidence, t.bbox.x1, t.page) for t in tokens], [("가", 0.9, 1.0, 3), ("나", 0.0, 0.0, 3)])
        self.assertEqual(len(polys), 2)

    def test_the_older_list_form_is_still_read(self) -> None:
        old = [[_box(10, 10, 90, 30), ("상호", 0.95)], [_box(10, 50, 90, 70), (" ", 0.9)], "noise", [_box(0, 0, 1, 1)], [_box(0, 0, 1, 1), "x"]]
        self.assertEqual([(line.text, line.avg_confidence) for line in _recognize([old])], [("상호", 0.95)])
        self.assertEqual(_extract_tokens_and_polys(None, page=1), ([], []))


class TestTiltedPages(unittest.TestCase):
    ROWS = [("상품명", "금액"), ("생수", "1,000"), ("김밥", "3,600"), ("합계", "4,600")]

    def page(self, tilt: float) -> list[Any]:
        items = []
        for i, (left, right) in enumerate(self.ROWS):
            items += [(left, 0.9, _box(20, 40 + 40 * i, 120, 60 + 40 * i, tilt=tilt)), (right, 0.9, _box(500, 40 + 40 * i, 600, 60 + 40 * i, tilt=tilt))]
        return [_result(*items)]

    def test_the_two_ends_of_a_tilted_row_stay_on_one_line(self) -> None:
        # at 5 degrees the right column sits 42 px lower than the left one: a whole row
        for tilt in (0.0, 5.0, -5.0):
            with self.subTest(tilt=tilt):
                lines = _recognize(self.page(tilt))
                self.assertEqual([line.text for line in lines], [f"{a} {b}" for a, b in self.ROWS])

    def test_tokens_keep_the_box_they_have_on_the_page(self) -> None:
        amount = _recognize(self.page(5.0))[0].tokens[1]
        corners = _box(500, 40, 600, 60, tilt=5.0)
        self.assertEqual((amount.bbox.x1, amount.bbox.y1), (min(x for x, _ in corners), min(y for _, y in corners)))

    def test_only_wide_boxes_with_a_plausible_angle_vote(self) -> None:
        wide, narrow, steep = _box(0, 0, 200, 20, tilt=4), _box(0, 0, 20, 20, tilt=20), _box(0, 0, 200, 20, tilt=45)
        self.assertAlmostEqual(math.degrees(_estimate_skew_angle([wide, wide, narrow, steep, [[0, 0]]])), 4.0, places=6)
        self.assertEqual(_estimate_skew_angle([wide]), 0.0)  # one box is no majority


if __name__ == "__main__":
    unittest.main()
