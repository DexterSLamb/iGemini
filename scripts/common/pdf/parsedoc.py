#!/usr/bin/env python3
import sys, os, tempfile, subprocess, logging
from contextlib import ExitStack

# 静音 pdfminer/pdfplumber 对字体子集的 WARNING（如 chromium 生成的 PDF 的
# "Could not get FontBBox from font descriptor"）——纯噪声，不影响文字/表格提取。
logging.getLogger("pdfminer").setLevel(logging.ERROR)
logging.getLogger("pdfplumber").setLevel(logging.ERROR)

HERE = os.path.dirname(os.path.abspath(__file__))

def die(m): sys.stderr.write(m + "\n"); sys.exit(1)

def plain_paragraphs(page):
    if page.rotation or any(kind != "fill-text" for kind, *_ in page.get_bboxlog()):
        return False
    words = sorted(page.get_text("words"), key=lambda word: word[1])
    if not words:
        return False
    lines = []
    for word in words:
        left, top, right, bottom = word[:4]
        if not lines or top >= lines[-1][0]:
            lines.append((bottom, []))
        lines[-1][1].append((left, right, bottom - top, word[5:7]))
    wide_lines = 0
    for index, (_, line) in enumerate(lines):
        line.sort()
        if line[-1][1] - line[0][0] >= page.rect.width * 0.35:
            wide_lines += 1
        elif index not in (0, len(lines) - 1):
            return False
        for previous, current in zip(line, line[1:]):
            gap = current[0] - previous[1]
            if current[3] != previous[3] or gap > 0.6 * min(previous[2], current[2]):
                return False
    return wide_lines > 0


def same_region(first, second):
    left, top, right, bottom = first
    x0, y0, x1, y1 = second
    overlap = max(0, min(right, x1) - max(left, x0)) * max(0, min(bottom, y1) - max(top, y0))
    larger = max((right - left) * (bottom - top), (x1 - x0) * (y1 - y0))
    return larger > 0 and overlap >= 0.8 * larger


def page_tables(page, primary):
    found = []
    if primary is not None:
        try:
            source = primary.pages[page.number]
            try:
                for table in source.find_tables():
                    rows = table.extract()
                    if rows:
                        found.append((table.bbox, rows))
            finally:
                source.close()
        except Exception as error:
            sys.stderr.write(f"[parsedoc] pdfplumber page {page.number + 1}: {error}\n")
    try:
        for table in page.find_tables().tables:
            if not any(same_region(bounds, table.bbox) for bounds, _ in found):
                rows = table.extract()
                if rows:
                    found.append((table.bbox, rows))
    except Exception as error:
        sys.stderr.write(f"[parsedoc] find_tables page {page.number + 1}: {error}\n")
    return [rows for _, rows in sorted(found, key=lambda item: (item[0][1], item[0][0]))]


def extract_tables(doc, path):
    primary = None
    attempted = False
    with ExitStack() as stack:
        for index, page in enumerate(doc):
            try:
                if plain_paragraphs(page):
                    continue
            except RuntimeError as error:
                sys.stderr.write(f"[parsedoc] page geometry {index + 1}: {error}\n")
            if not attempted:
                attempted = True
                import onnxruntime
                onnxruntime.disable_telemetry_events()
                try:
                    import pdfplumber
                    primary = stack.enter_context(pdfplumber.open(path))
                except Exception as error:
                    sys.stderr.write(f"[parsedoc] pdfplumber: {error}\n")
            for rows in page_tables(page, primary):
                yield index, rows


def parse_pdf(path):
    import pymupdf
    with pymupdf.open(path) as doc:
        pages = [page.get_text().strip() for page in doc]
        if sum(map(len, pages)) >= 20:
            for number, text in enumerate(pages, 1):
                print("=== 第%d页 ===" % number)
                print(text)
            for number, (index, rows) in enumerate(extract_tables(doc, path), 1):
                print("\n=== 第%d页·表格%d ===" % (index + 1, number))
                for row in rows:
                    print(" | ".join("" if cell is None else str(cell).replace("\n", " ").strip() for cell in row))
            return
        sys.stderr.write("[parsedoc] PDF 无文字层，转图走 Qwen-VL OCR…\n")
        for number, page in enumerate(doc, 1):
            pix = page.get_pixmap(dpi=200)
            fd, tmp = tempfile.mkstemp(suffix=".png")
            os.close(fd)
            try:
                pix.save(tmp)
                result = subprocess.run([sys.executable, os.path.join(HERE, "describe-image.py"), tmp,
                    "逐字读出这一页所有文字，保留顺序与表格结构。"],
                    capture_output=True, text=True, timeout=150)
                print("=== 第%d页(OCR) ===" % number)
                print((result.stdout or result.stderr).strip())
            finally:
                os.remove(tmp)

def parse_docx(path):
    import docx
    d = docx.Document(path)
    for p in d.paragraphs:
        if p.text.strip(): print(p.text)
    for k, tb in enumerate(d.tables):
        print("\n=== 表格%d ===" % (k + 1))
        for row in tb.rows:
            print(" | ".join(c.text.strip() for c in row.cells))

def parse_xlsx(path):
    import openpyxl
    wb = openpyxl.load_workbook(path, data_only=True)
    for ws in wb.worksheets:
        print("=== 工作表:%s ===" % ws.title)
        for r in ws.iter_rows(values_only=True):
            print(" | ".join("" if v is None else str(v) for v in r))

def parse_via_pandoc(path):  # rtf/odt/doc：用 pandoc 转纯文本
    try:
        r = subprocess.run(["pandoc", path, "-t", "plain"], capture_output=True, text=True, timeout=120)
        if r.returncode == 0:
            sys.stdout.write(r.stdout)
        else:
            die("[parsedoc] pandoc 失败: " + (r.stderr or "")[:300])
    except FileNotFoundError:
        die("[parsedoc] 需要 pandoc 才能解析 ." + ext)

if __name__ == "__main__":
    if len(sys.argv) < 2 or not os.path.isfile(sys.argv[1]):
        die("用法: parsedoc <文件>")
    path = sys.argv[1]
    ext = path.rsplit(".", 1)[-1].lower() if "." in os.path.basename(path) else ""

    if ext == "pdf":
        parse_pdf(path)
    elif ext == "docx":
        parse_docx(path)
    elif ext == "doc" and sys.platform == "win32":
        die("[parsedoc] Windows 不支持旧版 .doc，请先转成 .docx")
    elif ext in ("rtf", "odt", "doc"):
        parse_via_pandoc(path)
    elif ext == "xlsx":
        parse_xlsx(path)
    elif ext in ("txt", "md", "csv", "tsv", "json", "log", "html", "xml", "yaml", "yml"):
        sys.stdout.write(open(path, encoding="utf-8", errors="replace").read())
    else:
        die("[parsedoc] 不支持: ." + ext)
