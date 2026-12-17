import contextlib
import io
import runpy
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import pymupdf


PARSER = runpy.run_path(str(Path(__file__).with_name("parsedoc.py")))
EXPECTED = [["Item", "Count", "USD"], ["Apple", "15", "200"], ["Orange", "25", "500"],
            ["Pear", "32", "410"], ["Grape", "14", "320"]]


def draw_table(page, kind, top):
    if kind in ("grid", "horizontal"):
        for index in range(6):
            height = top + 32 * index
            page.draw_line((40, height), (490, height), width=0.65)
    if kind == "grid":
        for left in (40, 190, 340, 490):
            page.draw_line((left, top), (left, top + 160), width=0.65)
    if kind == "shaded":
        for index in (0, 2, 4):
            height = top + 32 * index
            page.draw_rect((40, height, 490, height + 32), color=None, fill=(0.9, 0.9, 0.9))
    for row, cells in enumerate(EXPECTED):
        for column, cell in enumerate(cells):
            page.insert_text((49 + 150 * column, top + 19 + 32 * row), cell, fontsize=12,
                             fontname="hebo" if row == 0 else "helv")


class DocumentTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "含 空格.pdf"

    def parse(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output), patch("subprocess.run") as remote:
            PARSER["parse_pdf"](str(self.path))
            remote.assert_not_called()
        return output.getvalue()

    def test_mixed_document(self):
        with pymupdf.open() as document:
            for kind in ("grid", "shaded", "horizontal", "borderless"):
                page = document.new_page(width=580, height=720)
                page.insert_text((38, 59), "Quarterly report, price and inventory in USD", fontsize=16)
                draw_table(page, kind, 100)
            document.new_page()
            document.save(self.path)
        output = self.parse()
        self.assertEqual(output.count("·表格"), 4)
        for number in range(1, 5):
            self.assertIn(f"第{number}页·表格{number}", output)
        for row in EXPECTED:
            self.assertEqual(output.count(" | ".join(row)), 4)

    def test_two_regions_on_one_page(self):
        with pymupdf.open() as document:
            page = document.new_page(width=580, height=720)
            page.insert_text((38, 59), "Quarterly report, price and inventory in USD", fontsize=16)
            draw_table(page, "grid", 100)
            page.insert_text((38, 364), "Next quarter, price and inventory in USD", fontsize=16)
            draw_table(page, "borderless", 410)
            document.save(self.path)
        output = self.parse()
        self.assertEqual(output.count("·表格"), 2)
        self.assertEqual(output.count("Apple | 15 | 200"), 2)

    def test_prose_skips_inference(self):
        with pymupdf.open() as document:
            page = document.new_page()
            page.insert_text((46, 40), "Test report / section 1", fontsize=15)
            for index in range(6):
                page.insert_text((36, 60 + index * 26), "这是用来比较版面解析延迟的普通段落，内容只存在内存中。",
                                 fontname="china-s", fontsize=12)
            document.save(self.path)
        with patch.object(pymupdf.Page, "find_tables") as infer:
            output = self.parse()
            infer.assert_not_called()
        self.assertEqual(output.count("普通段落"), 6)
        self.assertNotIn("·表格", output)

    def test_scan_still_calls_existing_ocr(self):
        with pymupdf.open() as document:
            document.new_page()
            document.save(self.path)
        with contextlib.redirect_stdout(io.StringIO()) as output, patch("subprocess.run") as remote:
            remote.return_value.stdout = "ocr-result"
            PARSER["parse_pdf"](str(self.path))
            remote.assert_called_once()
            command = remote.call_args.args[0]
            self.assertEqual(command[0], sys.executable)
            self.assertEqual(Path(command[1]).name, "describe-image.py")
            self.assertFalse(Path(command[2]).exists())
        self.assertIn("ocr-result", output.getvalue())


if __name__ == "__main__":
    unittest.main()
