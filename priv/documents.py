"""Bounded text extraction and basic Office document creation. No macros or formulas run."""
import csv
import hashlib
import io
import json
import pathlib
import subprocess
import sys
import zipfile
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape

MAX_BYTES = 8 * 1024 * 1024
OFFICE = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
REL = "http://schemas.openxmlformats.org/package/2006/relationships"
WORD = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
SHEET = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"


def relationships(kind, path):
    return (f'<Relationships xmlns="{REL}">'
            f'<Relationship Id="rId1" Type="{OFFICE}/{kind}" Target="{path}"/>'
            '</Relationships>')


def create(ext, text):
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as out:
        extra = ""
        if ext == ".docx":
            main, kind = "word/document.xml", "wordprocessingml.document"
            paragraphs = "".join(
                f'<w:p><w:r><w:t xml:space="preserve">{escape(line)}</w:t></w:r></w:p>'
                for line in text.split("\n")
            )
            out.writestr(main, f'<w:document xmlns:w="{WORD}"><w:body>{paragraphs}<w:sectPr/></w:body></w:document>')
        elif ext == ".xlsx":
            main, kind = "xl/workbook.xml", "spreadsheetml.sheet"
            rows = []
            for cells in csv.reader(io.StringIO(text)):
                if len(cells) > 512 or len(rows) >= 10000:
                    raise ValueError()
                values = "".join(
                    f'<c t="inlineStr"><is><t xml:space="preserve">{escape(v)}</t></is></c>'
                    for v in cells
                )
                rows.append(f"<row>{values}</row>")
            out.writestr(main, f'<workbook xmlns="{SHEET}" xmlns:r="{OFFICE}"><sheets>'
                         '<sheet name="Data" sheetId="1" r:id="rId1"/></sheets></workbook>')
            out.writestr("xl/_rels/workbook.xml.rels", relationships("worksheet", "worksheets/sheet1.xml"))
            out.writestr("xl/worksheets/sheet1.xml", f'<worksheet xmlns="{SHEET}"><sheetData>'
                         + "".join(rows) + '</sheetData></worksheet>')
            extra = ('<Override PartName="/xl/worksheets/sheet1.xml" '
                     'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>')
        else:
            raise ValueError()
        out.writestr("_rels/.rels", relationships("officeDocument", main))
        out.writestr("[Content_Types].xml",
                     '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                     '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                     '<Default Extension="xml" ContentType="application/xml"/>'
                     f'<Override PartName="/{main}" ContentType="application/vnd.openxmlformats-officedocument.{kind}.main+xml"/>'
                     + extra + '</Types>')
    return buffer.getvalue()


def xml(archive, name):
    raw = archive.read(name)
    if b"<!DOCTYPE" in raw.upper() or b"<!ENTITY" in raw.upper():
        raise ValueError()
    return ET.fromstring(raw)


def read(ext, data):
    if ext == ".pdf":
        result = subprocess.run(["pdftotext", "-f", "1", "-l", "30", "-layout", "-", "-"],
                                input=data, capture_output=True, timeout=10, check=True)
        return result.stdout.decode()
    if ext in (".txt", ".md", ".csv"):
        return data.decode("utf-8-sig")
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        if sum(i.file_size for i in archive.infolist()) > 2 * MAX_BYTES:
            raise ValueError()
        if ext == ".docx":
            doc = xml(archive, "word/document.xml")
            return "\n".join("".join(t.text or "" for t in p.iter(f"{{{WORD}}}t"))
                             for p in doc.iter(f"{{{WORD}}}p"))
        if ext != ".xlsx":
            raise ValueError()
        strings = []
        if "xl/sharedStrings.xml" in archive.namelist():
            strings = ["".join(i.itertext()) for i in xml(archive, "xl/sharedStrings.xml")]
        lines = []
        for name in sorted(archive.namelist()):
            if not name.startswith("xl/worksheets/sheet") or not name.endswith(".xml"):
                continue
            lines.append(name)
            for row in xml(archive, name).iter(f"{{{SHEET}}}row"):
                cells = []
                for cell in row.findall(f"{{{SHEET}}}c"):
                    value = cell.findtext(f"{{{SHEET}}}v", "")
                    if cell.get("t") == "s":
                        value = strings[int(value)]
                    if cell.get("t") == "inlineStr":
                        value = "".join(cell.itertext())
                    cells.append(cell.get("r", "") + "=" + value)
                lines.append("\t".join(cells))
        if not lines:
            raise ValueError()
        return "\n".join(lines)


def main():
    request = json.loads(sys.stdin.readline())
    path = pathlib.Path(request["path"])
    op = request["op"]
    ext = path.suffix.lower()
    if op == "create_document":
        data = create(ext, request["content"])
        read(ext, data)
        with path.open("xb") as out:
            out.write(data)
    else:
        with path.open("rb") as stream:
            data = stream.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES:
            raise ValueError()
        text = read(ext, data)
        if op == "read_document":
            return text[:50000] + ("\n[truncated]" if len(text) > 50000 else "")
    return f"{path.name} parsed OK, {len(data)} bytes, SHA256 {hashlib.sha256(data).hexdigest()}"


try:
    print(json.dumps({"ok": main()}))
except FileExistsError:
    print(json.dumps({"error": "already_exists"}))
except FileNotFoundError:
    print(json.dumps({"error": "missing file or pdftotext"}))
except Exception:
    print(json.dumps({"error": "unsupported, oversized or invalid document"}))
