#!/usr/bin/env python3
import json
import re
import sys
from copy import deepcopy
from datetime import datetime
from pathlib import Path
from tempfile import NamedTemporaryFile
from urllib.parse import urlsplit
from zipfile import ZIP_DEFLATED, ZipFile
from zoneinfo import ZoneInfo

from lxml import etree as ET
from openpyxl import load_workbook
from PIL import Image

NS = {
    "w": "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
    "r": "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
    "wp": "http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing",
    "wp14": "http://schemas.microsoft.com/office/word/2010/wordprocessingDrawing",
    "a": "http://schemas.openxmlformats.org/drawingml/2006/main",
    "pic": "http://schemas.openxmlformats.org/drawingml/2006/picture",
}
REL = "http://schemas.openxmlformats.org/package/2006/relationships"
DOC = "word/document.xml"
RELS = "word/_rels/document.xml.rels"
FIELDS = {
    "platform": ("来源网站", "平台", "来源平台", "媒体平台", "媒体"),
    "author": ("原文作者", "作者", "发布者", "账号"),
    "title": ("标题/微博内容", "标题/内容", "标题", "文章标题", "微博内容", "内容标题"),
    "url": ("原文/评论链接", "链接", "原文链接", "文章链接", "网址", "URL"),
}
HYPERLINK = re.compile(r'^=HYPERLINK\(\s*"((?:""|[^"])*)"', re.IGNORECASE)


def tag(prefix, name):
    return f"{{{NS[prefix]}}}{name}"


def xml(node):
    return ET.tostring(node, encoding="UTF-8", xml_declaration=True, standalone=True)


def text(value):
    return "" if value is None else str(value).strip()


def load_rows(path):
    book = load_workbook(path)
    try:
        for sheet in book:
            for header in sheet.iter_rows(max_row=min(sheet.max_row, 30)):
                by_name = {text(c.value).casefold(): c.column for c in header if c.value is not None}
                columns = {
                    key: next((by_name[name.casefold()] for name in names if name.casefold() in by_name), None)
                    for key, names in FIELDS.items()
                }
                if not all(columns.values()):
                    continue
                records = []
                for row in sheet.iter_rows(min_row=header[0].row + 1):
                    values = {key: text(row[index - 1].value) for key, index in columns.items()}
                    link = row[columns["url"] - 1].hyperlink
                    formula = HYPERLINK.match(values["url"])
                    if link and link.target:
                        values["url"] = link.target.strip()
                    elif formula:
                        values["url"] = formula[1].replace('""', '"').strip()
                    if not any(values.values()):
                        continue
                    values["row"] = row[0].row
                    records.append(values)
                if records:
                    return records
    finally:
        book.close()
    raise ValueError("未找到含平台、作者、标题、链接的工作表，或表内没有数据。")


def texts(node):
    return node.findall(".//w:t", NS)


def put_text(node, value):
    node.text = value
    if value != value.strip():
        node.set("{http://www.w3.org/XML/1998/namespace}space", "preserve")


def safe_url(value):
    try:
        parsed = urlsplit(value)
        return parsed.scheme in ("http", "https") and bool(parsed.hostname) and not parsed.username and not parsed.password
    except ValueError:
        return False


def distill(path, output):
    with ZipFile(path) as source:
        root = ET.fromstring(source.read(DOC))
        body = root.find("w:body", NS)
        assert [len(texts(body[i])) for i in (1, 4, 5)] == [4, 5, 1]
        assert body[6].find(".//a:blip", NS) is not None
        for i in (1, 4, 5):
            for node in texts(body[i]):
                if node.text not in ("：", "，链接共计", "条"):
                    node.text = "样式占位"
        for node in list(body)[8:-1]:
            body.remove(node)
        rels = ET.fromstring(source.read(RELS))
        for node in list(rels):
            if node.get("TargetMode") == "External" or node.get("Type").endswith("/image"):
                rels.remove(node)
        # The starter is a layout resource. Keep the template's formatting parts and
        # omit the sample links, images and author metadata.
        package_rels = ET.fromstring(source.read("_rels/.rels"))
        for node in list(package_rels):
            if node.get("Target", "").startswith("docProps/"):
                package_rels.remove(node)
        types = ET.fromstring(source.read("[Content_Types].xml"))
        for node in list(types):
            if node.get("PartName", "").startswith("/docProps/"):
                types.remove(node)
        parts = {DOC: xml(root), RELS: xml(rels), "_rels/.rels": xml(package_rels),
                 "[Content_Types].xml": xml(types)}
        with ZipFile(output, "w", ZIP_DEFLATED) as dest:
            for name in source.namelist():
                if not name.startswith(("word/media/", "docProps/")):
                    dest.writestr(name, parts[name] if name in parts else source.read(name))


def add_rel(rels, identifier, kind, target, external=False):
    node = ET.SubElement(rels, f"{{{REL}}}Relationship", Id=identifier,
                         Type=f'{NS["r"]}/{kind}', Target=target)
    if external:
        node.set("TargetMode", "External")


def export(template, records, output):
    output = Path(output)
    with ZipFile(template) as source:
        root = ET.fromstring(source.read(DOC))
        rels = ET.fromstring(source.read(RELS))
        body = root.find("w:body", NS)
        header = texts(body[1])
        put_text(header[0], datetime.now(ZoneInfo("Asia/Shanghai")).strftime("%Y%m%d"))
        put_text(header[2], str(len(records)))
        sample = list(body)[3:8]
        section = body[-1]
        for node in list(body)[3:]:
            body.remove(node)
        with NamedTemporaryFile(dir=output.parent, delete=False) as scratch:
            temporary = Path(scratch.name)
        try:
            with ZipFile(temporary, "w", ZIP_DEFLATED) as dest:
                for number, record in enumerate(records, 1):
                    numbering, title, url, figure, gap = map(deepcopy, sample)
                    title_text = texts(title)
                    for index, key in ((0, "platform"), (2, "author"), (4, "title")):
                        put_text(title_text[index], record[key])
                    put_text(texts(url)[0], record["url"])
                    link = url.find("w:hyperlink", NS)
                    if safe_url(record["url"]):
                        ref = f"rIdLink{number}"
                        link.set(tag("r", "id"), ref)
                        add_rel(rels, ref, "hyperlink", record["url"], external=True)
                    else:
                        url.remove(link)
                        url.extend(link)
                    if record.get("image"):
                        # Keep the entry's original visual styling while avoiding an orphaned
                        # heading and link when a full-viewport screenshot wraps to a new page.
                        for paragraph in (numbering, title, url):
                            properties = paragraph.find("w:pPr", NS)
                            properties.insert(0, ET.Element(tag("w", "keepNext")))
                        path = Path(record["image"])
                        with Image.open(path) as im:
                            width, height = im.size
                        filename = f"capture-{number}.png"
                        ref = f"rIdCapture{number}"
                        dest.write(path, f"word/media/{filename}")
                        add_rel(rels, ref, "image", "media/" + filename)
                        figure.find(".//a:blip", NS).set(tag("r", "embed"), ref)
                        drawing = figure.find(".//wp:inline", NS)
                        for name in ("anchorId", "editId"):
                            drawing.set(tag("wp14", name), f"{number:08X}")
                        drawing.find("wp:docPr", NS).set("id", str(number))
                        drawing.find("wp:docPr", NS).set("name", f"图片 {number}")
                        extent = drawing.find("wp:extent", NS)
                        cx = int(extent.get("cx"))
                        cy = round(cx * height / width)
                        if cy > 7_200_000:
                            cy = 7_200_000
                            cx = round(cy * width / height)
                        transform = drawing.find(".//a:xfrm/a:ext", NS)
                        for size in (extent, transform):
                            size.set("cx", str(cx))
                            size.set("cy", str(cy))
                    else:
                        figure.remove(figure.find("w:r", NS))
                    body.extend((numbering, title, url, figure, gap))
                body.append(section)
                for name in source.namelist():
                    value = xml(root) if name == DOC else xml(rels) if name == RELS else source.read(name)
                    dest.writestr(name, value)
            temporary.replace(output)
        finally:
            temporary.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        action, *args = sys.argv[1:]
        if action == "read":
            print(json.dumps(load_rows(args[0]), ensure_ascii=False))
        elif action == "export":
            export(args[0], json.loads(Path(args[1]).read_text()), args[2])
        elif action == "distill":
            distill(*args)
    except Exception as error:
        sys.exit(str(error))
