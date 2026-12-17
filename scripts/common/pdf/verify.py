import argparse
import hashlib
import importlib.metadata
import io
import platform
from pathlib import Path

import onnxruntime
import pdfplumber
import pymupdf


MODEL_DIGEST = "62febe8afd834a6f09a6d54015aedf9040756d5fb02be66fa91b698d5d40c7e1"


def verify(intel_compat=False):
    onnxruntime.disable_telemetry_events()
    if intel_compat and (platform.system(), platform.machine()) != ("Darwin", "x86_64"):
        raise RuntimeError("Intel compatibility mode requires macOS x86_64")
    expected_ort = "1.23.2" if intel_compat else "1.32.0"
    if onnxruntime.__version__ != expected_ort:
        raise RuntimeError(f"Expected ONNX Runtime {expected_ort}, got {onnxruntime.__version__}")
    for package in ("pymupdf", "pymupdf-layout", "pymupdf4llm"):
        if importlib.metadata.version(package) != "2.2":
            raise RuntimeError(f"Expected {package} 2.2")
    if pymupdf.VersionBind != "2.2" or pdfplumber.__version__ != "0.11.11":
        raise RuntimeError("Unexpected PDF parser version")
    site = Path(pymupdf.__file__).resolve().parent.parent
    models = sorted(
        hashlib.sha256(model.read_bytes()).hexdigest()
        for package in ("pymupdf", "pymupdf4llm")
        for model in (site / package).rglob("*.onnx")
    )
    if len(models) != 17 or hashlib.sha256("".join(models).encode()).hexdigest() != MODEL_DIGEST:
        raise RuntimeError("PyMuPDF layout/OCR model set does not match 2.2")
    expected = [["Item", "Count", "USD"], ["Apple", "15", "200"], ["Orange", "25", "500"],
                ["Pear", "32", "410"], ["Grape", "14", "320"]]
    with pymupdf.open() as draft:
        page = draft.new_page(width=580, height=720)
        page.insert_text((38, 59), "Quarterly report, price and inventory in USD", fontsize=16)
        for row, cells in enumerate(expected):
            for column, value in enumerate(cells):
                page.insert_text((49 + 150 * column, 119 + row * 32), value, fontsize=12,
                                 fontname="hebo" if row == 0 else "helv")
        data = draft.tobytes()
    with pdfplumber.open(io.BytesIO(data)) as source:
        if "Quarterly report" not in source.pages[0].extract_text():
            raise RuntimeError("PDF text extraction failed")
    with pymupdf.open(stream=data, filetype="pdf") as document:
        page = document[0]
        tables = [table.extract() for table in page.find_tables().tables]
        if page.layout_information is None or expected not in tables:
            raise RuntimeError("Borderless table probe failed: full layout inference required")
    print(f"pdf-runtime-probe=ok PyMuPDF=2.2 ONNX={expected_ort} models={len(models)} arch={platform.machine()}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--intel-compat", action="store_true")
    verify(parser.parse_args().intel_compat)
