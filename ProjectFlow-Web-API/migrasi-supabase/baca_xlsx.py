"""Read a Google Sheets XLSX export locally, using only the Python standard library."""

import posixpath
import re
from datetime import datetime, timedelta
from decimal import Decimal, InvalidOperation, ROUND_HALF_UP
from xml.etree import ElementTree as ET
from zipfile import ZipFile


MAIN = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
REL = "{http://schemas.openxmlformats.org/officeDocument/2006/relationships}"
CELL_REF = re.compile(r"([A-Z]{1,3})([1-9][0-9]*)$")
FORMAT_LITERALS = re.compile(r'"[^"]*"|\\.|_.|\*.|\[[^]]*\]')
DATE_IDS = {14, 15, 16, 17, *range(27, 32), *range(34, 37), *range(50, 59)}
TIME_IDS = {18, 19, 20, 21, 32, 33, 45, 47}
DAY_MS = 86_400_000


def _rich_text(node):
    """Read ordinary and rich text runs, excluding phonetic annotations."""
    if node is None:
        return ""
    runs = []
    for child in node:
        if child.tag == MAIN + "t":
            runs.append(child.text or "")
        elif child.tag == MAIN + "r":
            runs.append(child.findtext(MAIN + "t", ""))
    return "".join(runs)


def _format_kind(number_id, custom):
    if number_id in DATE_IDS:
        return "date"
    if number_id in TIME_IDS:
        return "time"
    if number_id == 22:
        return "datetime"
    fmt = custom.get(number_id, "").split(";", 1)[0].lower()
    if number_id == 46 or re.search(r"\[(?:h+|m+|s+)\]", fmt):
        return "duration"
    fmt = FORMAT_LITERALS.sub("", fmt)
    has_time = bool(re.search(r"h|s|am/pm", fmt))
    has_date = bool(re.search(r"y|d", fmt)) or ("m" in fmt and not has_time)
    if has_time:
        return "datetime" if has_date else "time"
    if has_date:
        return "date"
    if re.fullmatch("00+", fmt):
        return fmt
    return ""


def _load_styles(book, path):
    if not path:
        return [""]
    with book.open(path) as stream:
        styles = ET.parse(stream).getroot()
    custom = {
        int(fmt.attrib["numFmtId"]): fmt.attrib["formatCode"]
        for fmt in styles.findall(MAIN + "numFmts/" + MAIN + "numFmt")
    }
    return [
        _format_kind(int(xf.get("numFmtId", "0")), custom)
        for xf in styles.findall(MAIN + "cellXfs/" + MAIN + "xf")
    ] or [""]


def _number(raw, kind, header, epoch1904):
    if header in ("startTime", "targetTime"):
        # ProjectFlow uses HH:mm even when Sheets exports an unformatted fraction.
        minutes = int((Decimal(raw) * 1440).to_integral_value(rounding=ROUND_HALF_UP)) % 1440
        return f"{minutes // 60:02}:{minutes % 60:02}"
    if not kind:
        return raw
    if kind.startswith("0"):
        return raw.zfill(len(kind)) if raw.isdigit() else raw
    millis = int((Decimal(raw) * DAY_MS).to_integral_value(rounding=ROUND_HALF_UP))
    if kind == "duration":
        # Unlike a time of day, a duration may exceed 24 hours.
        hours, remainder = divmod(abs(millis), 3_600_000)
        minutes, remainder = divmod(remainder, 60_000)
        seconds, ms = divmod(remainder, 1000)
        return f"{'-' if millis < 0 else ''}{hours:02}:{minutes:02}:{seconds:02}" + (f".{ms:03}" if ms else "")
    days, day_ms = divmod(millis, DAY_MS)
    time = (datetime.min + timedelta(milliseconds=day_ms)).time()
    precision = "milliseconds" if time.microsecond else "seconds"
    if kind == "time":
        return time.isoformat(timespec=precision)
    if epoch1904:
        base = datetime(1904, 1, 1)
    else:
        if days == 60:
            raise ValueError("tanggal Excel 29 Februari 1900 tidak valid")
        base = datetime(1899, 12, 31) if days < 60 else datetime(1899, 12, 30)
    date = base.date() + timedelta(days=days)
    if kind == "date" and not day_ms:
        return date.isoformat()
    return datetime.combine(date, time).isoformat(timespec=precision)


def _cell_value(cell, strings, styles, header, epoch1904):
    kind = cell.get("t", "n")
    value_node = cell.find(MAIN + "v")
    raw = cell.findtext(MAIN + "v", "")
    if cell.find(MAIN + "f") is not None and (
        value_node is None or (not raw and kind != "str")
    ):
        raise ValueError("formula belum memiliki hasil tersimpan; ekspor ulang dari Google Sheets")
    if kind == "e":
        raise ValueError("sel berisi galat spreadsheet; periksa rumus sebelum ekspor ulang")
    if kind == "inlineStr":
        return _rich_text(cell.find(MAIN + "is"))
    if kind == "s":
        index = int(raw)
        if not 0 <= index < len(strings):
            raise ValueError("indeks shared string tidak valid")
        return strings[index]
    if kind == "b":
        if raw not in ("0", "1"):
            raise ValueError("nilai boolean tidak valid")
        return "true" if raw == "1" else "false"
    if kind == "n" and raw:
        style = int(cell.get("s", "0"))
        if not 0 <= style < len(styles):
            raise ValueError("indeks format angka tidak valid")
        return _number(raw, styles[style], header, epoch1904)
    return raw


def _read_rows(book, path, sheet_name, strings, styles, epoch1904):
    rows = []
    with book.open(path) as stream:
        for _, node in ET.iterparse(stream, events=("end",)):
            if node.tag != MAIN + "row":
                continue
            row_num = int(node.get("r", len(rows) + 1))
            if not len(rows) < row_num <= 1_048_576:
                raise ValueError(f"{sheet_name}: nomor baris tidak valid")
            row = []
            for cell in node.findall(MAIN + "c"):
                ref = cell.get("r")
                col = len(row)
                if ref:
                    match = CELL_REF.fullmatch(ref)
                    if match is None or int(match[2]) != row_num:
                        raise ValueError(f"{sheet_name}: alamat sel tidak valid")
                    col = 0
                    for char in match[1]:
                        col = col * 26 + ord(char) - ord("A") + 1
                    col -= 1
                    if not len(row) <= col < 16384:
                        raise ValueError(f"{sheet_name}!{ref}: urutan kolom tidak valid")
                header = rows[0][col] if rows and col < len(rows[0]) else ""
                try:
                    value = _cell_value(cell, strings, styles, header, epoch1904)
                except (ValueError, OverflowError, InvalidOperation) as error:
                    raise ValueError(f"{sheet_name}!{ref or row_num}: {error}") from error
                row.extend([""] * (col - len(row)))
                row.append(value)
            while row and row[-1] == "":
                row.pop()
            rows.extend([] for _ in range(row_num - len(rows) - 1))
            rows.append(row)
            node.clear()
    return rows


def baca_buku(path, nama_sheet=None):
    """Return {sheet_name: rows}; first row is the header. Optional sheet selection."""
    selected = set(nama_sheet) if nama_sheet is not None else None
    with ZipFile(path) as book:
        workbook = ET.fromstring(book.read("xl/workbook.xml"))
        rels = ET.fromstring(book.read("xl/_rels/workbook.xml.rels"))
        parts = {}
        paths = {}
        for rel in rels:
            if rel.get("TargetMode") == "External":
                continue
            target = rel.attrib["Target"]
            part_path = posixpath.normpath(posixpath.join("xl", target)).lstrip("/")
            paths[rel.attrib["Id"]] = part_path
            parts[rel.attrib["Type"].rsplit("/", 1)[-1]] = part_path
        props = workbook.find(MAIN + "workbookPr")
        epoch1904 = props is not None and props.get("date1904") in ("1", "true")
        styles = _load_styles(book, parts.get("styles"))
        strings = []
        if "sharedStrings" in parts:
            with book.open(parts["sharedStrings"]) as stream:
                for _, node in ET.iterparse(stream, events=("end",)):
                    if node.tag == MAIN + "si":
                        strings.append(_rich_text(node))
                        node.clear()
        sheets = {}
        for sheet in workbook.findall(MAIN + "sheets/" + MAIN + "sheet"):
            name = sheet.attrib["name"]
            if selected is None or name in selected:
                sheets[name] = _read_rows(book, paths[sheet.attrib[REL + "id"]], name, strings, styles, epoch1904)
        return sheets
