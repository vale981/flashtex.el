#!/usr/bin/env python3
# Copyright (C) 2026 Valentin Boettcher
# SPDX-License-Identifier: GPL-3.0-or-later
"""Native page viewer for ``flashtex.el``.

Emacs writes frames to stdin, each a little-endian ``u32`` length, a kind
byte and a body, as on the engine host's socket.  Kind 0 is a JSON message
from Emacs; the others are the host's own STARTED, FONT, IMAGE, PAGE and
FORM frames (display-list-v3), which Emacs passes on as they arrive.  A page
the engine re-typesets is drawn from its display list at once; one the
display list cannot draw is drawn from the PDF of the compile.

The JSON messages:

- ``{"pdf": path, "pages": n, "page": i, "focus": r, "title": s}``: the
  PDF of a finished compile.  ``page``, ``focus`` and ``title`` are optional.
- ``{"page": i, "focus": r, "mark": r}``: turn to page ``i`` (0-based).

``focus`` is a rectangle ``[x0, y0, x1, y1]`` of the page (points from its
top-left corner) to scroll into view; ``mark`` one to also highlight.

With ``--render``, it opens no window and draws parts of pages for Emacs
instead (:class:`Renderer`).

The viewer writes ``{"page": i}`` to stdout when the user turns a page,
``{"click": [i, x, y]}`` when the user Ctrl+clicks a point of page ``i``, and
``{"shown": i, "ms": t}`` when it has drawn new content of page ``i`` in
view, ``t`` milliseconds of drawing.

Keys, colours and recolouring follow the user's ``zathurarc`` and the
viewer's own ``viewerrc`` (:func:`read_config`).
"""

import base64
import bisect
import fcntl
import json
import math
import os
import re
import shlex
import struct
import sys
import time
import traceback
from pathlib import Path

import gi

gi.require_version("Gdk", "4.0")
gi.require_version("Graphene", "1.0")
gi.require_version("Gtk", "4.0")
from gi.repository import Gdk, Gio, GLib, Graphene, Gtk  # noqa: E402

import pymupdf  # noqa: E402

# zathura's default normal-mode bindings, as far as a one-document preview
# has use for them.
DEFAULT_MAPS = {
    "j": "scroll down",
    "<Down>": "scroll down",
    "k": "scroll up",
    "<Up>": "scroll up",
    "h": "scroll left",
    "<Left>": "scroll left",
    "l": "scroll right",
    "<Right>": "scroll right",
    "<C-d>": "scroll half-down",
    "<C-u>": "scroll half-up",
    "<C-f>": "scroll full-down",
    "<C-b>": "scroll full-up",
    "<Space>": "scroll full-down",
    "<S-Space>": "scroll full-up",
    "<BackSpace>": "scroll full-up",
    "<PageDown>": "scroll full-down",
    "<PageUp>": "scroll full-up",
    "J": "navigate next",
    "K": "navigate previous",
    "gg": "goto top",
    "G": "goto bottom",
    "<Home>": "goto top",
    "<End>": "goto bottom",
    "+": "zoom in",
    "-": "zoom out",
    "a": "adjust_window best-fit",
    "s": "adjust_window width",
    "<C-r>": "recolor",
    "c": "crop",
    "/": "focus_inputbar /",
    "?": "focus_inputbar ?",
    "n": "search forward",
    "N": "search backward",
    "<Esc>": "abort",
    "q": "quit",
}

SPECIAL_KEYS = {
    "space": "Space",
    "backspace": "BackSpace",
    "return": "Return",
    "esc": "Esc",
    "escape": "Esc",
    "tab": "Tab",
    "up": "Up",
    "down": "Down",
    "left": "Left",
    "right": "Right",
    "pageup": "PageUp",
    "page_up": "PageUp",
    "pagedown": "PageDown",
    "page_down": "PageDown",
    "home": "Home",
    "end": "End",
}


def parse_key(spec):
    """Split a zathura key sequence such as ``gg`` or ``<C-n>`` into tokens."""
    tokens, i = [], 0
    while i < len(spec):
        end = spec.find(">", i + 2)
        if spec[i] == "<" and end != -1:
            body, mods = spec[i + 1 : end], ""
            while len(body) > 2 and body[1] == "-" and body[0] in "CAS":
                mods += body[:2]
                body = body[2:]
            if len(body) > 1:
                body = SPECIAL_KEYS.get(body.lower(), body)
            elif not mods:
                body = {" ": "Space"}.get(body, body)
            tokens.append(f"<{mods}{body}>" if mods or len(body) > 1 else body)
            i = end + 1
        else:
            tokens.append(spec[i])
            i += 1
    return tuple(tokens)


def event_key(keyval, state):
    """The token a key press stands for, in :func:`parse_key`'s notation."""
    char = chr(Gdk.keyval_to_unicode(keyval) or 0)
    name = Gdk.keyval_name(keyval) or ""
    mods = ""
    if state & Gdk.ModifierType.CONTROL_MASK:
        mods += "C-"
    if state & Gdk.ModifierType.ALT_MASK:
        mods += "A-"
    if char.isprintable() and char != " ":
        return f"<{mods}{char}>" if mods else char
    name = {"Page_Up": "PageUp", "Page_Down": "PageDown", "Escape": "Esc",
            "space": "Space"}.get(name, name)
    if state & Gdk.ModifierType.SHIFT_MASK:
        mods += "S-"
    return f"<{mods}{name}>"


def read_config():
    """The ``set`` options and key maps of the user's zathurarc, then of the
    viewer's own ``flashtex/viewerrc``, which takes precedence."""
    config = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
    options, maps = {}, {parse_key(k): v for k, v in DEFAULT_MAPS.items()}
    for path in (config / "zathura" / "zathurarc", config / "flashtex" / "viewerrc"):
        try:
            lines = path.read_text().splitlines()
        except OSError:
            continue
        for line in lines:
            try:
                words = shlex.split(line, comments=True)
            except ValueError:
                continue
            if words and words[0] in ("map", "unmap") and len(words) > 1 and words[1].startswith("["):
                if words[1] != "[normal]":
                    continue
                words.pop(1)
            if len(words) >= 3 and words[0] == "set":
                options[words[1]] = words[2]
            elif len(words) >= 3 and words[0] == "map":
                maps[parse_key(words[1])] = " ".join(words[2:])
            elif len(words) == 2 and words[0] == "unmap":
                maps.pop(parse_key(words[1]), None)
    return options, maps


def color(spec, fallback):
    rgba = Gdk.RGBA()
    return rgba if spec and rgba.parse(spec) else color(fallback, "black")


def highlight(spec, fallback, alpha):
    """A highlight colour: ``spec``'s, at opacity ``alpha`` unless it has its own."""
    rgba = color(spec, fallback)
    if rgba.alpha == 1:
        rgba.alpha = alpha
    return rgba


def rgb_int(rgba):
    return (round(rgba.red * 255) << 16) | (round(rgba.green * 255) << 8) | round(rgba.blue * 255)


SP_PER_BP = 65781.76

# Operand bytes of the display-list items of protocol 3.2 (None: variable).
ITEM_SIZES = (None, 14, 17, 4, 4, 8, 8, 0, 0, None, None, 4, 4, 1, 4)
# Textures kept for pages more than this far from the current page, out of
# view: a long document's would otherwise take gigabytes.
KEEP_TEXTURES = 8
GLYPH = struct.Struct("<HHii")
RULE = struct.Struct("<Biiii")
U32 = struct.Struct("<I")
TWO_U32 = struct.Struct("<II")
PAINT_OPS = {1: "f", 2: "f*", 4: "S", 5: "B", 6: "B*"}
FILL_OPS = ("", "g", "", "rg", "k")
STROKE_OPS = ("", "G", "", "RG", "K")
REGULAR_NAME = re.compile(rb"[^!-~]|[#%()<>\[\]{}/]")


PAGE_BOXES = {"media": "MediaBox", "crop": "CropBox", "bleed": "BleedBox",
              "trim": "TrimBox", "art": "ArtBox"}


def inherited_key(doc, xref, key):
    """The value of ``key`` in a page object, inherited from the page tree
    as PDF's inheritable attributes are; None if no ancestor has it."""
    for _ in range(64):
        kind, value = doc.xref_get_key(xref, key)
        if kind != "null":
            if kind == "xref":
                return doc.xref_object(int(value.split()[0]), compressed=True)
            return value
        kind, parent = doc.xref_get_key(xref, "Parent")
        if kind != "xref":
            return None
        xref = int(parent.split()[0])
    return None


def pdf_name(name):
    """``name`` as a PDF name object, escaping what a name cannot hold."""
    raw = REGULAR_NAME.sub(lambda m: b"#%02x" % m.group()[0], name.encode())
    return "/" + raw.decode("ascii")


def parse_stream(body):
    """The index, flags, box and sections of a PAGE or FORM body."""
    index, flags = TWO_U32.unpack_from(body, 0)
    box = struct.unpack_from("<4d", body, 56)
    sections, offset = {}, 124
    for _ in range(U32.unpack_from(body, 120)[0]):
        tag, length = TWO_U32.unpack_from(body, offset)
        sections[tag] = body[offset + 8 : offset + 8 + length]
        offset += 8 + length
    return index, flags, box, sections


def parse_paths(data):
    """The paths of a PATHS section as (paint, matrix, stroke, segments)."""
    paths, offset = [], 4
    for _ in range(U32.unpack_from(data, 0)[0] if data else 0):
        paint, matrix = struct.unpack_from("<BI", data, offset)
        offset += 5
        stroke = None
        if paint & 4:
            width, cap, join, miter, k = struct.unpack_from("<dBBdH", data, offset)
            offset += 20
            dash = struct.unpack_from(f"<{k}d", data, offset)
            offset += 8 * k
            phase = struct.unpack_from("<d", data, offset)[0]
            offset += 8
            stroke = (f"{width:.5f} w {cap} J {join} j {miter:.5f} M "
                      f"[{' '.join(f'{v:.5f}' for v in dash)}] {phase:.5f} d ")
        segments = []
        for _ in range(U32.unpack_from(data, offset)[0]):
            op = data[offset + 4]
            n = (2, 2, 6, 0)[op]
            segments.append((op, struct.unpack_from(f"<{n}d", data, offset + 5)))
            offset += 1 + 8 * n
        offset += 4
        paths.append((paint, matrix, stroke, segments))
    return paths


def path_ops(segments, m=None):
    """PDF path construction operators, the points mapped by ``m`` if given."""
    out = []
    for op, xy in segments:
        if m:
            xy = [v for i in range(0, len(xy), 2)
                  for v in (m[0] * xy[i] + m[2] * xy[i + 1] + m[4],
                            m[1] * xy[i] + m[3] * xy[i + 1] + m[5])]
        out.append(" ".join(f"{v:.5f}" for v in xy) + (" m", " l", " c", "h")[op])
    return " ".join(out)


def union(boxes):
    """The box around ``boxes`` (``[x0, y0, x1, y1]`` each), None if none."""
    boxes = [b for b in boxes if b]
    if not boxes:
        return None
    return (min(b[0] for b in boxes), min(b[1] for b in boxes),
            max(b[2] for b in boxes), max(b[3] for b in boxes))


def page_bounds(body, forms):
    """The ink of a PAGE body, in points from the page's top-left corner.

    ``all`` is the box of everything drawn.  What has a source (the engine
    gives none to what the output routine builds from marks, such as running
    heads) is split into ``rows``, the lines of text as ``[x0, y0, x1, y1,
    font size]`` by rounded baseline, and ``other``, the box of the rest.
    ``segments`` splits the lines where a gap separates their glyphs, such
    as a margin note from the line beside it, as ``(baseline, box)``.
    Glyph extents are estimated from the font size, which is close enough to
    crop margins.
    """
    _, _, box, sections = parse_stream(body)
    height = box[3] - box[1]
    items = sections.get(3, b"")
    data = sections.get(1)
    matrices = [(1.0, 0.0, 0.0, 1.0, 0.0, 0.0)] + ([
        struct.unpack_from("<6d", data, 4 + 48 * i)
        for i in range(U32.unpack_from(data, 0)[0])] if data else [])
    paths = None
    boxes, other, rows = [], [], {}  # rows: rounded baseline -> [box, size]
    lines = {}  # rounded baseline -> [[x0, y0, x1, y1, size], ...]

    def add(b, from_source):
        boxes.append(b)
        if from_source:
            other.append(b)

    def add_stream(points, m, from_source):
        # Stream space (bp, y up) mapped by ``m`` to the page.
        xs = [m[0] * x + m[2] * y + m[4] for x, y in points]
        ys = [height - (m[1] * x + m[3] * y + m[5]) for x, y in points]
        if xs:
            add((min(xs), min(ys), max(xs), max(ys)), from_source)

    span, size = 0, 10.0
    i, n = 0, len(items)
    while i < n:
        op = items[i]
        i += 1
        if op == 1:
            _, _, x, y = GLYPH.unpack_from(items, i)
            x, y = x / SP_PER_BP, y / SP_PER_BP
            x0, y0, x1, y1 = x - 0.05 * size, y - 0.8 * size, x + 0.7 * size, y + 0.25 * size
            row = rows.get(round(y) if span else None)
            if row is None:
                rows[round(y) if span else None] = [x0, y0, x1, y1, size]
            else:
                if x0 < row[0]:
                    row[0] = x0
                if y0 < row[1]:
                    row[1] = y0
                if x1 > row[2]:
                    row[2] = x1
                if y1 > row[3]:
                    row[3] = y1
                if size > row[4]:
                    row[4] = size
            if span:
                line = lines.setdefault(round(y), [])
                gap = 0.5 * size
                for seg in line:
                    if x0 <= seg[2] + gap and x1 >= seg[0] - gap:
                        seg[0], seg[1] = min(seg[0], x0), min(seg[1], y0)
                        seg[2], seg[3], seg[4] = max(seg[2], x1), max(seg[3], y1), max(seg[4], size)
                        break
                else:
                    line.append([x0, y0, x1, y1, size])
        elif op == 2:
            _, x, y, w, h = RULE.unpack_from(items, i)
            add((x / SP_PER_BP, y / SP_PER_BP, (x + w) / SP_PER_BP, (y + h) / SP_PER_BP), span != 0)
        elif op == 3:
            if paths is None:
                paths = parse_paths(sections.get(2))
            paint, matrix, _, segments = paths[U32.unpack_from(items, i)[0]]
            if paint & 7:
                points = [(xy[k], xy[k + 1]) for _, xy in segments for k in range(0, len(xy), 2)]
                add_stream(points, matrices[matrix], span != 0)
        elif op == 5:
            _, matrix = TWO_U32.unpack_from(items, i)
            add_stream([(0, 0), (1, 0), (0, 1), (1, 1)], matrices[matrix], span != 0)
        elif op == 6:
            fid, matrix = TWO_U32.unpack_from(items, i)
            if fid in forms:
                fx0, fy0, fx1, fy1 = parse_stream(forms[fid])[2]
                add_stream([(fx0, fy0), (fx1, fy0), (fx0, fy1), (fx1, fy1)], matrices[matrix],
                           span != 0)
        elif op == 11:
            m = matrices[U32.unpack_from(items, i)[0]]
            size = abs(m[3]) or abs(m[2]) or size
        elif op == 12:
            span = U32.unpack_from(items, i)[0]
        if op in (9, 10):
            i += 1 + 8 * items[i]
            continue
        step = ITEM_SIZES[op] if op < len(ITEM_SIZES) else None
        if step is None:
            break
        i += step
    unsourced = rows.pop(None, None)
    unsourced = unsourced and unsourced[:4]
    return {"all": union(boxes + [unsourced] + [r[:4] for r in rows.values()]),
            "other": union(other), "rows": sorted(rows.items()), "unsourced": unsourced,
            "segments": [(y, seg) for y, line in lines.items() for seg in line]}


def text_column(bounds):
    """The x range of the text column of ``bounds``' pages: the most common
    start of a line, and where most lines that start there end."""
    starts = {}
    for b in bounds:
        for _, seg in b["segments"]:
            if seg[2] - seg[0] > 10 * seg[4]:
                starts[round(seg[0])] = starts.get(round(seg[0]), 0) + 1
    if not starts:
        return None
    left = max(starts, key=starts.get)
    ends = sorted(seg[2] for b in bounds for _, seg in b["segments"]
                  if abs(seg[0] - left) <= 1 and seg[2] - seg[0] > 10 * seg[4])
    return left, ends[int(0.9 * (len(ends) - 1))]


def body_box(bounds, padding=6.0):
    """The box around the text block of all pages: without page heads and
    feet, and without margin notes (text set entirely beside the text
    column, found for odd and even pages apart, as they can differ).

    A height is a head (foot) when, on most pages, the first (last) line of
    sourced text sits there, set apart from the next line by more than
    twice its font size.  Lines at that height are left out on every page:
    the text block never reaches into the head or foot.
    """
    def edge(first):
        counts = {}
        for b in bounds:
            rows = b["rows"]
            if len(rows) > 1:
                (y, row), (y2, _) = (rows[0], rows[1]) if first else (rows[-1], rows[-2])
                if abs(y2 - y) > 2 * row[4]:
                    counts[y] = counts.get(y, 0) + 1
        y = max(counts, key=counts.get, default=None)
        pages = sum(1 for b in bounds if b["rows"])
        return y if y is not None and counts[y] >= max(2, 0.6 * pages) else None

    cut = [y for y in (edge(True), edge(False)) if y is not None]
    columns = [text_column(bounds[parity::2]) for parity in (0, 1)]
    kept = []
    for k, b in enumerate(bounds):
        column = columns[k % 2]
        for y, seg in b["segments"]:
            if any(abs(y - c) <= 2 for c in cut):
                continue
            if column and (seg[0] > column[1] + 1 or seg[2] < column[0] - 1):
                continue
            kept.append((y, seg))
    text = union([b["other"] for b in bounds] + [seg[:4] for _, seg in kept])
    if not text:
        return None
    # The padding stops short of what was cut: heads and feet (clipped at
    # their cap height and baseline, as their estimated boxes can overlap the
    # nearest footnote's), and text without a source above or below the text.
    first = min((y for y, _ in kept), default=text[1])
    last = max((y for y, _ in kept), default=text[3])
    x0, y0, x1, y1 = pad(text, padding)
    for b in bounds:
        for y, row in b["rows"]:
            if any(abs(y - c) <= 2 for c in cut):
                if y > last:
                    y1 = min(y1, y - 0.72 * row[4])
                elif y < first:
                    y0 = max(y0, y + 0.25 * row[4])
        u = b["unsourced"]
        if u and u[3] <= text[1]:
            y0 = max(y0, u[3] + 0.5)
        elif u and u[1] >= text[3]:
            y1 = min(y1, u[1] - 0.5)
    return (x0, y0, x1, y1)


EMPTY_BOUNDS = {"all": None, "other": None, "rows": [], "unsourced": None, "segments": []}


def pad(box, padding):
    return box and (box[0] - padding, box[1] - padding, box[2] + padding, box[3] + padding)


class DisplayList:
    """A PDF that MuPDF renders, built from the engine's display lists.

    Each document page the engine sends becomes a page of an in-memory PDF
    whose content stream draws the page's items.  Fonts, images and forms
    become shared objects, so MuPDF loads each of them once.
    """

    def __init__(self):
        self.reset()

    def reset(self):
        self.doc = pymupdf.open()
        self.scratch = self.doc.new_page()  # Holds inserted images.
        self.fonts = {}  # id -> (xref, glyph space matrix) or None
        self.images = {}  # id -> IMAGE JSON, or xref once embedded
        self.forms = {}  # id -> FORM body
        self.form_xrefs = {}  # (id, body) -> xref
        self.pages = {}  # index -> [hash, body, seq, page number or None]
        self.page_numbers = {}  # index -> (page number, contents xref)
        self.excerpt_page = None  # (page number, contents xref)

    def new_object(self, text, stream=None):
        xref = self.doc.get_new_xref()
        self.doc.update_object(xref, text)
        if stream is not None:
            self.doc.update_stream(xref, stream)
        return xref

    def font(self, body):
        """Embed the font of a FONT frame, when the display list can draw it."""
        fid = U32.unpack_from(body, 0)[0]
        jl = U32.unpack_from(body, 36)[0]
        info = json.loads(bytes(body[40 : 40 + jl]))
        pl = U32.unpack_from(body, 40 + jl)[0]
        program = bytes(body[44 + jl : 44 + jl + pl])
        fmt = info.get("format")
        if info.get("problem") or fmt not in ("type1", "none") or (fmt == "type1" and not program):
            self.fonts[fid] = None
            return
        name = pdf_name(info.get("ps_name") or f"F{fid}")
        encoding = ""
        if info.get("encoding"):
            names = " ".join(pdf_name(n) for n in info["encoding"])
            encoding = f"/Encoding << /Type /Encoding /Differences [0 {names}] >>"
        descriptor = ""
        if fmt == "type1":
            program_xref = self.new_object("<< >>", program)
            descriptor_xref = self.new_object(
                f"<< /Type /FontDescriptor /FontName {name} /Flags 4 "
                "/FontBBox [-1000 -1000 2000 2000] /ItalicAngle 0 /Ascent 1000 "
                f"/Descent -250 /CapHeight 700 /StemV 80 /FontFile {program_xref} 0 R >>")
            descriptor = f"/FontDescriptor {descriptor_xref} 0 R"
        xref = self.new_object(
            f"<< /Type /Font /Subtype /Type1 /BaseFont {name} {encoding} {descriptor} >>")
        matrix = None
        if info.get("font_matrix"):
            a, b, c, d = (float(v) / 0.001 for v in info["font_matrix"].split()[:4])
            matrix = (a, b, c, d)
        self.fonts[fid] = (xref, matrix)

    def image(self, body):
        info = json.loads(bytes(body))
        self.images[info["id"]] = info

    def image_xref(self, iid):
        """The XObject of image ``iid``, or None when it is not drawable."""
        info = self.images.get(iid)
        if isinstance(info, int) or info is None:
            return info
        xref = None
        try:
            if info.get("type") == "pdf":
                xref = self.pdf_form(info)
            elif info.get("type") in ("png", "jpeg", "jbig2") and not info.get("rotate"):
                xref = self.scratch.insert_image(self.scratch.rect, filename=info["file"])
        except Exception as err:  # A file that went away or MuPDF cannot read.
            print(f"flashtex-viewer: image {info.get('file')}: {err}", file=sys.stderr)
            xref = None
        self.images[iid] = xref
        return xref

    def pdf_form(self, info):
        """A Form XObject drawing the page of a PDF image, as pdfTeX writes it.

        Its space is the included page's own (the IMAGE item's matrix maps it
        to the page); its box is the selected page box, and a page with a
        /Rotate gets pdfTeX's /Matrix: the page turned clockwise about its
        box, the turned box keeping its lower-left corner.
        """
        pno = info.get("page", 1) - 1
        with pymupdf.open(info["file"]) as src:
            xref = src[pno].xref
            # The other boxes default to the crop box, and that to the media box.
            crop = inherited_key(src, xref, "CropBox") or inherited_key(src, xref, "MediaBox")
            box = inherited_key(src, xref, PAGE_BOXES.get(info.get("page_box"), "CropBox")) or crop
            rotate = int(float(inherited_key(src, xref, "Rotate") or 0)) % 360
            # Copy the page in, with its resources, and wrap its content.
            self.doc.insert_pdf(src, from_page=pno, to_page=pno)
        x0, y0, x1, y1 = (float(v) for v in box.strip("[]").split())
        matrix = {0: (1, 0, 0, 1, 0, 0),
                  90: (0, -1, 1, 0, x0 - y0, y0 + x1),
                  180: (-1, 0, 0, -1, x0 + x1, y0 + y1),
                  270: (0, 1, -1, 0, x0 + y1, y0 - x0)}[rotate]
        copy = self.doc[-1]
        content = copy.read_contents()
        kind, resources = self.doc.xref_get_key(copy.xref, "Resources")
        if kind == "null":
            resources = "<< >>"
        self.doc.delete_page(-1)
        group = " /Group << /S /Transparency /K false /I false >>" if info.get("group") else ""
        return self.new_object(
            f"<< /Type /XObject /Subtype /Form /BBox [{x0} {y0} {x1} {y1}] "
            f"/Matrix [{' '.join(map(str, matrix))}] /Resources {resources}{group} >>", content)

    def form(self, body):
        self.forms[U32.unpack_from(body, 0)[0]] = bytes(body)

    def form_xref(self, fid):
        """The Form XObject of form ``fid``, or None when it is not drawable."""
        body = self.forms.get(fid)
        if body is None:
            return None
        key = (fid, body)
        if key not in self.form_xrefs:
            _, _, box, _ = parse_stream(body)
            built = self.content(body)
            self.form_xrefs[key] = built and self.new_object(
                f"<< /Type /XObject /Subtype /Form /BBox [{' '.join(map(str, box))}] "
                f"/Resources {built[1]} >>", built[0])
        return self.form_xrefs[key]

    def page(self, body, seq):
        """Record a PAGE frame; return its index and content hash."""
        index = U32.unpack_from(body, 0)[0]
        digest = bytes(body[88:120])
        old = self.pages.get(index)
        # Spans are not drawn: a page with the same hash keeps its content.
        same = old and old[0] == digest
        self.pages[index] = [digest, bytes(body), seq, old[3] if same else None,
                             old[4] if same else None]
        return index, digest

    def bounds(self, index):
        """:func:`page_bounds` of page ``index``, computed once."""
        record = self.pages.get(index)
        if record is None:
            return None
        if record[4] is None:
            record[4] = page_bounds(record[1], self.forms)
        return record[4]

    def build(self, index):
        """The page number in ``self.doc`` drawing page ``index``, or None."""
        record = self.pages.get(index)
        if not record:
            return None
        if record[3] is None:
            built = self.content(record[1])
            if not built:
                return None
            if index not in self.page_numbers:
                self.page_numbers[index] = self.new_page()
            self.fill(self.page_numbers[index], record[1], built)
            record[3] = self.page_numbers[index][0]
        return record[3]

    def excerpt(self, index, keep):
        """A page of ``self.doc`` drawing only the items of page ``index``
        whose places in its item list are in ``keep``, or None."""
        record = self.pages.get(index)
        built = record and self.content(record[1], keep)
        if not built:
            return None
        if self.excerpt_page is None:
            self.excerpt_page = self.new_page()
        self.fill(self.excerpt_page, record[1], built)
        return self.doc[self.excerpt_page[0]]

    def new_page(self):
        """A new page of ``self.doc`` and its contents stream, to fill."""
        self.doc.new_page()
        return self.doc.page_count - 1, self.new_object("<< >>", b"")

    def fill(self, page, body, built):
        """Give ``page`` the box of the PAGE ``body`` and the stream and
        resources ``built``."""
        pno, contents = page
        stream, resources = built
        box = struct.unpack_from("<4d", body, 56)
        self.doc.update_stream(contents, stream)
        xref = self.doc.page_xref(pno)
        self.doc.xref_set_key(xref, "MediaBox", f"[{' '.join(map(str, box))}]")
        self.doc.xref_set_key(xref, "Contents", f"{contents} 0 R")
        self.doc.xref_set_key(xref, "Resources", resources)

    def content(self, body, keep=None):
        """The content stream and resources drawing a PAGE or FORM body.

        With ``keep``, only the glyphs, rules, paths, images and forms whose
        places in the item list (counted from 0) it holds are drawn, and of
        the glyphs only those of fonts it can draw.  None when the stream
        uses something the translation does not draw (the engine's
        INCOMPLETE flag, a font without a drawable program, an included PDF)
        or a form that has not arrived yet.
        """
        _, flags, box, sections = parse_stream(body)
        if flags & 1:
            return None
        items = sections.get(3, b"")
        data = sections.get(1)
        matrices = [(1.0, 0.0, 0.0, 1.0, 0.0, 0.0)] + [
            struct.unpack_from("<6d", data, 4 + 48 * i)
            for i in range(U32.unpack_from(data, 0)[0])] if data else [(1.0, 0.0, 0.0, 1.0, 0.0, 0.0)]
        paths = parse_paths(sections.get(2))
        data = sections.get(7)
        origins = struct.unpack_from(f"<{2 * U32.unpack_from(data, 0)[0]}d", data, 4) if data else None
        data = sections.get(9)
        rules = struct.unpack_from(f"<{7 * U32.unpack_from(data, 0)[0]}d", data, 4) if data else None
        height = box[3]

        out, fonts, xobjects = [], {}, {}
        in_text, font, glyph_matrix, combined = False, None, (1.0, 0.0, 0.0, 1.0), None
        n_glyph = n_rule = 0
        i, n, place = 0, len(items), -1
        while i < n:
            op = items[i]
            i += 1
            place += 1
            drop = keep is not None and place not in keep
            if op == 1:
                fid, code, x, y = GLYPH.unpack_from(items, i)
                i += 14
                if origins:
                    gx, gy = origins[2 * n_glyph], origins[2 * n_glyph + 1]
                else:
                    gx, gy = x / SP_PER_BP, height - y / SP_PER_BP
                n_glyph += 1
                if drop:
                    continue
                if fid != font or combined is None:
                    entry = self.fonts.get(fid)
                    if entry is None and keep is not None:
                        continue
                    if entry is None:
                        return None
                    fonts[fid] = entry[0]
                    if not in_text:
                        out.append("BT")
                        in_text = True
                    out.append(f"/F{fid} 1 Tf")
                    font = fid
                    a, b, c, d = glyph_matrix
                    if entry[1]:
                        p, q, r, s = entry[1]
                        a, b, c, d = p * a + q * c, p * b + q * d, r * a + s * c, r * b + s * d
                    combined = f"{a:.6f} {b:.6f} {c:.6f} {d:.6f}"
                if not in_text:
                    out.append("BT")
                    in_text = True
                out.append(f"{combined} {gx:.5f} {gy:.5f} Tm <{code:02x}> Tj")
                continue
            if op in (9, 10):
                k = items[i]
                values = struct.unpack_from(f"<{k}d", items, i + 1)
                i += 1 + 8 * k
                out.append(" ".join(f"{v:.5f}" for v in values) + " "
                           + (FILL_OPS if op == 9 else STROKE_OPS)[k])
                continue
            size = ITEM_SIZES[op] if op < len(ITEM_SIZES) else None
            if size is None:
                return None
            if op == 11:
                glyph_matrix = matrices[U32.unpack_from(items, i)[0]][:4]
                combined = None
            elif op == 12:
                pass
            elif op == 13:
                out.append(f"{items[i]} Tr")
            elif op == 14:
                return None
            elif drop and op in (2, 3, 5, 6):
                n_rule += op == 2
            else:
                if in_text:
                    out.append("ET")
                    in_text = False
                if op == 2:
                    kind, x, y, w, h = RULE.unpack_from(items, i)
                    if rules:
                        e, f, x0, y0, x1, y1, lw = rules[7 * n_rule : 7 * n_rule + 7]
                    else:
                        e = f = 0.0
                        x0, y0 = x / SP_PER_BP, height - (y + h) / SP_PER_BP
                        x1, y1, lw = w / SP_PER_BP, h / SP_PER_BP, 0.0
                    n_rule += 1
                    if kind == 0:
                        out.append(f"q 1 0 0 1 {e:.5f} {f:.5f} cm {x0:.5f} {y0:.5f} {x1:.5f} {y1:.5f} re f Q")
                    else:
                        out.append(f"q {lw:.5f} w 0 J 1 0 0 1 {e:.5f} {f:.5f} cm "
                                   f"{x0:.5f} {y0:.5f} m {x1:.5f} {y1:.5f} l S Q")
                elif op == 3:
                    paint, matrix, stroke, segments = paths[U32.unpack_from(items, i)[0]]
                    m = matrices[matrix]
                    cm = "" if matrix == 0 else " ".join(f"{v:.6f}" for v in m) + " cm "
                    out.append(f"q {cm}{stroke or ''}{path_ops(segments)} "
                               f"{PAINT_OPS.get(paint & 7, 'n')} Q")
                elif op == 4:
                    paint, matrix, _, segments = paths[U32.unpack_from(items, i)[0]]
                    # The clip outlives this item, so map the points instead
                    # of changing the CTM.
                    out.append(f"{path_ops(segments, matrices[matrix])} "
                               f"{'W*' if paint & 16 else 'W'} n")
                elif op in (5, 6):
                    oid, matrix = TWO_U32.unpack_from(items, i)
                    xref = self.image_xref(oid) if op == 5 else self.form_xref(oid)
                    if xref is None:
                        return None
                    name = f"{'Im' if op == 5 else 'Fm'}{oid}"
                    xobjects[name] = xref
                    cm = " ".join(f"{v:.6f}" for v in matrices[matrix])
                    out.append(f"q {cm} cm /{name} Do Q")
                elif op == 7:
                    out.append("q")
                elif op == 8:
                    out.append("Q")
                    font, combined = None, None
            i += size
        if in_text:
            out.append("ET")
        resources = "<< /Font << " + " ".join(f"/F{k} {v} 0 R" for k, v in fonts.items())
        resources += " >> /XObject << " + " ".join(f"/{k} {v} 0 R" for k, v in xobjects.items())
        resources += " >> >>"
        return "\n".join(out).encode("latin-1"), resources


class PageView(Gtk.Widget):
    """The document's pages one below the other, in a zathura-like view."""

    def __init__(self, window):
        super().__init__(focusable=True, hexpand=True, vexpand=True)
        self.window = window
        self.doc = None
        self.pages = 0
        self.page = 0
        self.title = "FlashTeX"
        self.textures = {}
        self.dl = DisplayList()
        self.seq = 0  # Frames received.
        self.pdf_seq = -1  # Frames received before the current PDF.
        self.rendered = {}  # page -> hash of the content its texture shows
        self.render_pending = False
        self.waiting = set()  # pages whose content is drawable only from a newer PDF
        self.sizes = {}  # page -> (width, height) in points
        self.geometry_version = 0
        self.cached_geometry = None
        self.crop_mode = "off"  # "off", "margins" or "body"
        self.cached_crop = None  # (mode, box)
        self.crop_timer = 0
        self.pending_keys = ()
        # The view's top edge: a page and points below that page's top (of
        # the whole page, not its crop), so that zoom, resizing, cropping and
        # re-typeset pages keep the view in place.
        self.anchor = (0, 0.0)
        self.scroll_x = 0.0
        self.mark = None
        self.mark_timer = 0
        self.query = ""
        self.search_forward = True
        self.search_origin = 0
        self.hits = {}  # page -> ((query, content), rectangles)
        self.active = None  # (page, index) of the hit `n` and `N` go on from
        self.notice = ""

        options, self.maps = read_config()
        self.background = color(options.get("default-bg"), "#303030")
        self.light = color(options.get("recolor-lightcolor"), "#ffffff")
        self.dark = color(options.get("recolor-darkcolor"), "#000000")
        self.recolor = options.get("recolor") == "true"
        self.mode = "width" if options.get("adjust-open") == "width" else "best-fit"
        self.zoom = 1.0
        self.scroll_step = float(options.get("scroll-step", 40))
        self.zoom_step = 1 + float(options.get("zoom-step", 10)) / 100
        alpha = float(options.get("highlight-transparency", 0.5))
        self.highlight = highlight(options.get("highlight-color"), "rgba(255, 255, 0, 0.35)", alpha)
        self.highlight_active = highlight(options.get("highlight-active-color"), "#00bc00", alpha)
        self.padding = float(options.get("page-padding", 1))

        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self.on_key)
        self.add_controller(keys)
        wheel = Gtk.EventControllerScroll(flags=Gtk.EventControllerScrollFlags.BOTH_AXES)
        wheel.connect("scroll", self.on_scroll)
        self.add_controller(wheel)
        click = Gtk.GestureClick()
        click.connect("pressed", self.on_click)
        self.add_controller(click)

        # zathura's input bar, for searches only.
        self.incremental = options.get("incremental-search", "true") == "true"
        self.prompt = Gtk.Label()
        self.entry = Gtk.Entry(hexpand=True, has_frame=False)
        self.entry.connect("changed", self.on_search_changed)
        self.entry.connect("activate", self.on_search_activate)
        keys = Gtk.EventControllerKey(propagation_phase=Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self.on_search_key)
        self.entry.add_controller(keys)
        self.bar = Gtk.Box(visible=False, valign=Gtk.Align.END, css_classes=["inputbar"])
        self.bar.append(self.prompt)
        self.bar.append(self.entry)
        css = Gtk.CssProvider()
        css.load_from_string(
            ".inputbar { background: %s; color: %s; padding: 2px 6px; }"
            ".inputbar entry { background: none; color: inherit; min-height: 0; }"
            % (color(options.get("inputbar-bg"), "#131313").to_string(),
               color(options.get("inputbar-fg"), "#9fbc00").to_string()))
        Gtk.StyleContext.add_provider_for_display(self.get_display(), css,
                                                  Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    def load(self, msg):
        """Show the PDF that ``msg`` names.

        Textures of changed pages stay on screen until their replacement is
        rendered, so a reload never shows a blank page.
        """
        try:
            doc = pymupdf.open(msg["pdf"])
        except Exception as err:  # A PDF replaced while it was read.
            print(f"flashtex-viewer: {err}", file=sys.stderr)
            return
        self.doc = doc
        self.pdf_seq = self.seq
        self.pages = msg.get("pages", doc.page_count)
        self.waiting.clear()
        if self.pages != len(self.dl.pages):
            self.crop_changed()
        for i in [i for i in self.sizes if i not in self.dl.pages]:
            del self.sizes[i]
        for i in [i for i in self.textures if i >= self.pages]:
            del self.textures[i]
        self.geometry_version += 1
        self.title = msg.get("title", self.title)
        self.go(msg)
        self.schedule_render()

    def frame(self, kind, body):
        """Take a display-list frame of the engine host."""
        self.seq += 1
        if kind == 0x42:
            if not json.loads(bytes(body)).get("keep"):
                self.dl.reset()
        elif kind == 0x43:
            self.dl.font(body)
        elif kind == 0x44:
            self.dl.image(body)
        elif kind == 0x45:
            old = self.dl.pages.get(U32.unpack_from(body, 0)[0])
            index, digest = self.dl.page(body, self.seq)
            self.waiting.discard(index)
            if not old or old[0] != digest:
                self.crop_changed()
            x0, y0, x1, y1 = struct.unpack_from("<4d", body, 56)
            if self.sizes.get(index) != (x1 - x0, y1 - y0) or index >= self.pages:
                self.sizes[index] = (x1 - x0, y1 - y0)
                self.pages = max(self.pages, index + 1)
                self.geometry_version += 1
                self.queue_draw()
            if index in self.near():
                self.schedule_render()
        elif kind == 0x46:
            self.dl.form(body)
            if any(self.outdated(i) for i in self.near()):
                self.schedule_render()

    def outdated(self, page):
        """Whether the engine sent content of ``page`` that is not shown yet."""
        record = self.dl.pages.get(page)
        return record is not None and self.rendered.get(page) != record[0]

    def has_page(self, page):
        return 0 <= page < self.pages

    def crop_box(self):
        """The box all pages are cut to, in points, or None for whole pages.

        Worked out again only once pages stop changing (``crop_changed``):
        it takes all pages, and an edit hardly ever moves it.
        """
        if not self.cached_crop or self.cached_crop[0] != self.crop_mode:
            self.cached_crop = (self.crop_mode, self.compute_crop())
        return self.cached_crop[1]

    def crop_changed(self):
        """Note that a page changed: the crop is worked out again after a pause."""
        if self.crop_mode == "off":
            return
        if self.crop_timer:
            GLib.source_remove(self.crop_timer)
        self.crop_timer = GLib.timeout_add(300, self.refresh_crop)

    def refresh_crop(self):
        self.crop_timer = 0
        box = self.compute_crop()
        if box != self.crop_box():
            self.cached_crop = (self.crop_mode, box)
            self.update()
        return False

    def compute_crop(self):
        box = None
        if self.crop_mode != "off":
            # (pages without ink keep their place, which keeps odd and even
            # pages apart for the text column)
            bounds = [self.dl.bounds(i) or EMPTY_BOUNDS for i in range(self.pages)]
            bounds = [b if b["all"] else EMPTY_BOUNDS for b in bounds]
            if any(b["all"] for b in bounds):
                box = (pad(union([b["all"] for b in bounds]), 6.0) if self.crop_mode == "margins"
                       else body_box(bounds))
        # Whole points: a slightly different box would render every page again.
        return box and (math.floor(box[0]), math.floor(box[1]), math.ceil(box[2]), math.ceil(box[3]))

    def crop(self, page):
        """The part of ``page`` shown, ``(x0, y0, x1, y1)`` in points."""
        w, h = self.full_size(page)
        box = self.crop_box()
        if box:
            x0, y0, x1, y1 = max(box[0], 0), max(box[1], 0), min(box[2], w), min(box[3], h)
            if x1 > x0 and y1 > y0:
                return (x0, y0, x1, y1)
        return (0.0, 0.0, w, h)

    def page_size(self, page):
        """The size of the part of ``page`` shown, in points."""
        x0, y0, x1, y1 = self.crop(page)
        return (x1 - x0, y1 - y0)

    def full_size(self, page):
        """The page's box, in points (the first page's until it is known)."""
        size = self.sizes.get(page)
        if size is None:
            if self.doc is not None and page < self.doc.page_count:
                rect = self.doc[page].rect
                size = self.sizes[page] = (rect.width, rect.height)
            else:
                return self.sizes.get(0, (595.0, 842.0))
        return size

    def geometry(self):
        """The scale (logical pixels per point), each page's top, and the
        height and width of all pages laid out, in logical pixels."""
        w, h = self.get_width(), self.get_height()
        key = (self.geometry_version, self.pages, w, h, self.mode, self.zoom, self.crop_box())
        if self.cached_geometry and self.cached_geometry[0] == key:
            return self.cached_geometry[1]
        sizes = [self.page_size(i) for i in range(self.pages)] or [(595.0, 842.0)]
        widest = max(pw for pw, _ in sizes)
        tallest = max(ph for _, ph in sizes)
        if self.mode == "width":
            scale = w / widest
        elif self.mode == "best-fit":
            scale = min(w / widest, h / tallest)
        else:
            scale = self.zoom
        tops, y = [], 0.0
        for _, ph in sizes:
            tops.append(y)
            y += ph * scale + self.padding
        result = (scale, tops, y - self.padding, widest * scale)
        self.cached_geometry = (key, result)
        return result

    def top(self):
        """The view's top edge, in logical pixels from the first page's top."""
        scale, tops, _, _ = self.geometry()
        page, points = self.anchor
        page = min(page, len(tops) - 1)
        return tops[page] + (points - self.crop(page)[1]) * scale

    def set_top(self, y, report=False):
        """Scroll the view's top edge to ``y``; the current page is the one in
        the middle of the view, told to Emacs when ``report``."""
        scale, tops, total, _ = self.geometry()
        h = self.get_height()
        y = max(0.0, min(y, total - h)) if total > h else (total - h) / 2
        page = max(0, bisect.bisect_right(tops, y) - 1)
        self.anchor = (page, (y - tops[page]) / scale + self.crop(page)[1])
        current = max(0, min(bisect.bisect_right(tops, y + h / 2) - 1, self.pages - 1))
        if current != self.page:
            self.page = current
            if report:
                print(json.dumps({"page": current}), flush=True)
        self.update()

    def visible(self):
        """The pages in the view, first to last."""
        _, tops, _, _ = self.geometry()
        y = self.top()
        first = max(0, bisect.bisect_right(tops, y) - 1)
        last = max(first, bisect.bisect_left(tops, y + self.get_height()) - 1)
        return range(first, min(last, self.pages - 1) + 1)

    def near(self):
        """The pages in the view and one on each side."""
        v = self.visible()
        return range(max(0, v.start - 1), min(self.pages, v.stop + 1))

    def go(self, msg):
        """Bring the page of ``msg`` into view, with its focus or mark."""
        page = msg.get("page")
        rect = msg.get("mark") or msg.get("focus")
        if page is not None and self.has_page(page):
            if rect:
                self.reveal(page, rect)
            elif page not in self.visible():
                self.turn(page, report=False)
        if msg.get("mark"):
            self.mark = (page, rect)
            if self.mark_timer:
                GLib.source_remove(self.mark_timer)
            self.mark_timer = GLib.timeout_add(1500, self.unmark)
        self.update()

    def reveal(self, page, rect, report=False):
        """Scroll so that ``rect`` of ``page`` is in view, if it is not; a
        page turn is told to Emacs when ``report``."""
        scale, tops, _, width = self.geometry()
        w, h = self.get_width(), self.get_height()
        cx, cy = self.crop(page)[:2]
        y, top = self.top(), tops[page] + (rect[1] - cy) * scale
        bottom = tops[page] + (rect[3] - cy) * scale
        if top < y or bottom > y + h:
            self.set_top((top + bottom - h) / 2, report)
        left = (width - self.page_size(page)[0] * scale) / 2 + (rect[0] - cx) * scale
        right = left + (rect[2] - rect[0]) * scale
        if width > w and (left < self.scroll_x or right > self.scroll_x + w):
            self.scroll_x = left - w / 10

    def unmark(self):
        self.mark = None
        self.mark_timer = 0
        self.queue_draw()
        return False

    def turn(self, page, report=True, bottom=False):
        """Show ``page`` from its top (or ``bottom``), telling Emacs when ``report``."""
        page = max(0, min(page, self.pages - 1))
        old = self.page
        scale, tops, _, _ = self.geometry()
        y = tops[page]
        if bottom:
            y += self.page_size(page)[1] * scale - self.get_height()
        self.set_top(y)
        self.page = page
        if report and page != old:
            print(json.dumps({"page": page}), flush=True)
        self.update()

    def update(self):
        crop = "" if self.crop_mode == "off" else f" · crop {self.crop_mode}"
        notice = self.notice and f" · {self.notice}"
        self.window.set_title(f"{self.title} — {self.page + 1}/{self.pages}{crop}{notice}")
        self.queue_draw()

    def scale(self):
        surface = self.get_native() and self.get_native().get_surface()
        if surface and hasattr(surface, "get_scale"):
            return surface.get_scale()
        return self.get_scale_factor()

    def page_origin(self, page):
        """The top-left corner of ``page`` in the widget, logical pixels."""
        scale, tops, _, width = self.geometry()
        w = self.get_width()
        self.scroll_x = max(0.0, min(self.scroll_x, width - w))
        x0 = (w - width) / 2 if width <= w else -self.scroll_x
        return x0 + (width - self.page_size(page)[0] * scale) / 2, tops[page] - self.top()

    def texture_width(self, page):
        """The width in device pixels the texture of ``page`` should have."""
        return round(self.page_size(page)[0] * self.geometry()[0] * self.scale())

    def needs_render(self, page):
        texture = self.textures.get(page)
        return page not in self.waiting and (
            not texture or texture[0] != self.texture_width(page)
            or texture[1] != self.recolor or texture[3] != self.crop(page) or self.outdated(page))

    def do_snapshot(self, snapshot):
        w, h = self.get_width(), self.get_height()
        snapshot.append_color(self.background, Graphene.Rect().init(0, 0, w, h))
        if not self.pages:
            return
        scale, device = self.geometry()[0], self.scale()
        for page in self.visible():
            x, y = self.page_origin(page)
            pw, ph = self.page_size(page)
            texture = self.textures.get(page)
            if texture and texture[0] == self.texture_width(page) and texture[3] == self.crop(page):
                # One texel per device pixel: any other placement resamples
                # the page and blurs its text.
                tex = texture[2]
                bounds = Graphene.Rect().init(round(x * device) / device, round(y * device) / device,
                                              tex.get_width() / device, tex.get_height() / device)
            else:
                bounds = Graphene.Rect().init(x, y, pw * scale, ph * scale)
            if texture:
                snapshot.append_texture(texture[2], bounds)
            else:
                snapshot.append_color(self.light if self.recolor else color("white", ""), bounds)
            cx, cy = self.crop(page)[:2]

            def box(rect):
                x0, y0, x1, y1 = rect
                return Graphene.Rect().init(x + (x0 - cx) * scale, y + (y0 - cy) * scale,
                                            (x1 - x0) * scale, (y1 - y0) * scale)
            for i, rect in enumerate(self.matches(page)):
                snapshot.append_color(
                    self.highlight_active if self.active == (page, i) else self.highlight, box(rect))
            if self.mark and self.mark[0] == page:
                snapshot.append_color(self.highlight, box(self.mark[1]))
        if any(self.needs_render(i) for i in self.near()):
            self.schedule_render()

    def schedule_render(self):
        if not self.render_pending:
            self.render_pending = True
            # Before the frame clock's redraw, so a reload paints once.
            GLib.idle_add(self.render, priority=GLib.PRIORITY_HIGH_IDLE)

    def source(self, index):
        """The MuPDF page to draw page ``index`` from and its content hash.

        The display list's page when it can draw it, else the PDF's once the
        PDF is as new as the page's display list; None until then.
        """
        record = self.dl.pages.get(index)
        if record:
            pno = self.dl.build(index)
            if pno is not None:
                return self.dl.doc[pno], record[0]
            if record[2] > self.pdf_seq:
                return None
        if self.doc is not None and index < self.doc.page_count:
            return self.doc[index], record and record[0]
        return None

    def render(self):
        """Rasterize one page that needs it, the current page and the pages
        in view first; runs again until the pages near the view are done."""
        visible = self.visible()
        order = sorted(visible, key=lambda i: abs(i - self.page)) + [
            i for i in (visible.start - 1, visible.stop) if self.has_page(i)]
        page = next((i for i in order if self.needs_render(i)), None)
        # Before the first size allocation, the next snapshot renders.
        if page is None or self.get_width() <= 0:
            self.render_pending = False
            return False
        found = self.source(page)
        if not found:
            self.waiting.add(page)
            return True
        mupdf_page, digest = found
        # New content of a page already shown: Emacs measures the time to it.
        fresh = page in self.rendered and self.outdated(page)
        started = time.perf_counter()
        width = self.texture_width(page)
        crop = self.crop(page)
        zoom = width / (crop[2] - crop[0])
        pix = mupdf_page.get_pixmap(matrix=pymupdf.Matrix(zoom, zoom), alpha=False,
                                    clip=pymupdf.Rect(crop))
        if self.recolor:
            pix.tint_with(rgb_int(self.dark), rgb_int(self.light))
        texture = Gdk.MemoryTexture.new(
            pix.width, pix.height, Gdk.MemoryFormat.R8G8B8,
            GLib.Bytes.new(pix.samples), pix.stride,
        )
        self.textures[page] = (width, self.recolor, texture, crop)
        self.rendered[page] = digest
        if fresh and page in visible:
            print(json.dumps({"shown": page, "ms": round((time.perf_counter() - started) * 1000, 1)}),
                  flush=True)
        # Keep the memory a long document's textures take bounded.
        for i in [i for i in self.textures if abs(i - self.page) > KEEP_TEXTURES and i not in visible]:
            del self.textures[i]
            self.rendered.pop(i, None)
        if page in visible:
            self.queue_draw()
        return True

    def on_key(self, _ctrl, keyval, _code, state):
        if Gdk.keyval_name(keyval) in ("Shift_L", "Shift_R", "Control_L", "Control_R",
                                       "Alt_L", "Alt_R", "Super_L", "Super_R"):
            return False
        keys = self.pending_keys + (event_key(keyval, state),)
        if keys not in self.maps and self.pending_keys:
            keys = keys[-1:]
        if keys in self.maps:
            self.pending_keys = ()
            self.run(self.maps[keys])
            return True
        if any(seq[: len(keys)] == keys for seq in self.maps):
            self.pending_keys = keys
            return True
        self.pending_keys = ()
        return False

    def on_click(self, gesture, _n, wx, wy):
        """Report a Ctrl+click as a point of the page under it, in points."""
        if not (self.pages and gesture.get_current_event_state() & Gdk.ModifierType.CONTROL_MASK):
            return
        scale, tops, _, _ = self.geometry()
        page = max(0, min(bisect.bisect_right(tops, self.top() + wy) - 1, self.pages - 1))
        x, y = self.page_origin(page)
        cx, cy = self.crop(page)[:2]
        print(json.dumps({"click": [page, (wx - x) / scale + cx, (wy - y) / scale + cy]}), flush=True)

    def on_scroll(self, ctrl, dx, dy):
        if ctrl.get_current_event_state() & Gdk.ModifierType.CONTROL_MASK:
            self.run("zoom in" if dy < 0 else "zoom out")
        else:
            self.scroll_by(dx * self.scroll_step, dy * self.scroll_step)
        return True

    def run(self, command):
        """Run the zathura shortcut function ``command``."""
        name, _, arg = command.partition(" ")
        h = self.get_height()
        if not self.pages:
            return
        if name == "navigate":
            self.turn(self.page + (1 if arg == "next" else -1))
        elif name == "goto":
            self.turn(0 if arg == "top" else self.pages - 1)
        elif name == "scroll":
            steps = {"down": (0, self.scroll_step), "up": (0, -self.scroll_step),
                     "left": (-self.scroll_step, 0), "right": (self.scroll_step, 0),
                     "full-down": (0, h), "full-up": (0, -h),
                     "half-down": (0, h / 2), "half-up": (0, -h / 2)}
            self.scroll_by(*steps.get(arg, (0, 0)))
        elif name == "zoom" and arg in ("in", "out"):
            self.zoom = self.geometry()[0] * (self.zoom_step if arg == "in" else 1 / self.zoom_step)
            self.mode = "zoom"
            self.queue_draw()
        elif name == "adjust_window" and arg in ("width", "best-fit"):
            self.mode = arg
            self.queue_draw()
        elif name == "recolor":
            self.recolor = not self.recolor
            self.queue_draw()
        elif name == "crop":
            modes = ("off", "margins", "body")
            self.set_crop(arg if arg in modes else modes[(modes.index(self.crop_mode) + 1) % 3])
        elif name == "focus_inputbar" and arg[:1] in ("/", "?"):
            self.open_search(arg)
        elif name == "search" and self.query:
            self.next_hit((arg != "backward") == self.search_forward)
        elif name == "abort":
            self.clear_search()
        elif name == "quit":
            self.window.close()

    def open_search(self, prompt):
        """Open the input bar for a search, forward for a ``prompt`` that
        starts with ``/``, backward for ``?``; the rest is the initial text."""
        self.search_forward = prompt[0] == "/"
        self.search_origin = self.page
        self.prompt.set_text(prompt[0])
        self.bar.set_visible(True)
        self.entry.set_text(prompt[1:])
        self.entry.grab_focus()
        self.entry.set_position(-1)

    def close_search(self):
        self.bar.set_visible(False)
        self.grab_focus()

    def on_search_changed(self, entry):
        if self.incremental and self.bar.get_visible():
            self.search(entry.get_text())

    def on_search_activate(self, entry):
        self.close_search()
        if not self.incremental:
            self.search(entry.get_text())

    def on_search_key(self, _ctrl, keyval, _code, _state):
        if keyval != Gdk.KEY_Escape:
            return False
        self.close_search()
        self.clear_search()
        return True

    def search(self, query):
        """Highlight the hits of ``query`` and make the first one from the
        page the search started on active."""
        self.query, self.active, self.notice = query, None, ""
        self.hits.clear()
        if query and self.pages:
            self.next_hit(self.search_forward, self.search_origin)
        self.update()

    def clear_search(self):
        self.query, self.active, self.notice = "", None, ""
        self.hits.clear()
        self.update()

    def matches(self, page):
        """The rectangles of the search's hits on ``page``, in points."""
        found = self.source(page) if self.query else None
        if not found:
            return []
        mupdf_page, digest = found
        key = (self.query, digest or self.pdf_seq)
        if self.hits.get(page, (None,))[0] != key:
            self.hits[page] = (key, [tuple(r) for r in mupdf_page.search_for(self.query)])
        return self.hits[page][1]

    def next_hit(self, forward, start=None):
        """Make the hit after the active one active (before it unless
        ``forward``), or without one the first from page ``start`` (the
        current page) on; the search wraps around the document."""
        step = 1 if forward else -1
        if self.active:
            page, i = self.active
            if 0 <= i + step < len(self.matches(page)):
                return self.show_hit(page, i + step)
            first = page + step
        else:
            first = self.page if start is None else start
        for k in range(self.pages):
            page = (first + step * k) % self.pages
            hits = self.matches(page)
            if hits:
                return self.show_hit(page, 0 if forward else len(hits) - 1)
        self.active = None
        self.notice = f"pattern not found: {self.query}"
        self.update()

    def show_hit(self, page, i):
        self.active = (page, i)
        self.notice = ""
        self.reveal(page, self.matches(page)[i], report=True)
        self.update()

    def set_crop(self, mode):
        """Cut pages to ``mode``: "off", "margins" (the ink of all pages) or
        "body" (also without page heads and feet), keeping the view in place."""
        page, points = self.anchor
        self.crop_mode = mode
        self.anchor = (page, max(points, self.crop(page)[1]))
        self.update()

    def scroll_by(self, dx, dy):
        """Scroll by ``dx``, ``dy`` logical pixels."""
        if not self.pages:
            return
        self.scroll_x += dx
        self.set_top(self.top() + dy, report=True)


class Viewer(Gtk.Application):
    def __init__(self):
        super().__init__(application_id="space.protagon.FlashTeXViewer",
                         flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.view = None

    def do_activate(self):
        window = Gtk.ApplicationWindow(application=self, default_width=700, default_height=950)
        self.view = PageView(window)
        overlay = Gtk.Overlay(child=self.view)
        overlay.add_overlay(self.view.bar)
        window.set_child(overlay)
        window.present()
        self.view.grab_focus()
        self.input = bytearray()
        # Emacs pauses 20 ms whenever the pipe is full; make room for a
        # page's frame.
        try:
            fcntl.fcntl(0, fcntl.F_SETPIPE_SZ, 1 << 20)
        except OSError:
            pass
        GLib.unix_fd_add_full(GLib.PRIORITY_DEFAULT, 0,
                              GLib.IOCondition.IN | GLib.IOCondition.HUP, self.on_input)

    def on_input(self, fd, _condition):
        data = os.read(fd, 1 << 20)
        if not data:
            self.quit()
            return False
        self.input += data
        offset, buf = 0, self.input
        while len(buf) - offset >= 5:
            length = U32.unpack_from(buf, offset)[0]
            if len(buf) - offset < 4 + length:
                break
            kind, body = buf[offset + 4], bytes(buf[offset + 5 : offset + 4 + length])
            offset += 4 + length
            # A frame this viewer fails on is skipped: if the input stopped
            # being read, Emacs would block writing to it.
            try:
                if kind == 0:
                    self.message(json.loads(body))
                else:
                    self.view.frame(kind, body)
            except Exception:
                traceback.print_exc()
        del self.input[:offset]
        return True

    def message(self, msg):
        if "crop" in msg:
            self.view.set_crop(msg["crop"])
        if "pdf" in msg:
            self.view.load(msg)
        elif "page" in msg:
            self.view.go(msg)


def blank(width, height):
    """A white RGB pixmap of ``width`` by ``height`` pixels."""
    pix = pymupdf.Pixmap(pymupdf.csRGB, pymupdf.IRect(0, 0, width, height), False)
    pix.clear_with(255)
    return pix


class Renderer:
    """``--render``: parts of pages as images, for the previews in Emacs's
    buffers, without a window.

    It reads the viewer's input, and answers ``{"render": id, "parts":
    [{"page": i, "items": [k, ...], "baseline": y}, ...], "layout": l,
    "scale": s, "fg": c, "bg": c}`` with a line ``{"rendered": id, "png":
    data, "ascent": a}``: the ink of the items at places ``k`` of the item
    list of page ``i``, ``s`` pixels per point, in colour ``c`` on ``c``, as
    base64 PNG data.  In the layout ``"row"`` the parts are set side by
    side, their baselines ``y`` (points below the page's top) on one line,
    as a formula that TeX broke across lines reads in one line; ``a`` is the
    percentage of the image above that line.  A single part may have no
    baseline, and the image then no ascent.  In the layout ``"column"``
    each part is cut into bands where its ink leaves a gap or goes back up,
    as at a column break, and the bands are stacked, each where it stands
    in its column.  ``{"rendered": id, "error": text}`` when the display
    list cannot draw them.
    """

    def __init__(self):
        self.dl = DisplayList()
        self.seq = 0

    def frame(self, kind, body):
        self.seq += 1
        if kind == 0x42:
            if not json.loads(bytes(body)).get("keep"):
                self.dl.reset()
        elif kind == 0x43:
            self.dl.font(body)
        elif kind == 0x44:
            self.dl.image(body)
        elif kind == 0x45:
            self.dl.page(body, self.seq)
        elif kind == 0x46:
            self.dl.form(body)

    def ink(self, part):
        """The page drawing only the items of ``part``, and the boxes of its
        ink in the order they are drawn, or ``None``."""
        page = self.dl.excerpt(part["page"], set(part["items"]))
        boxes = page and [pymupdf.Rect(r) for kind, r in page.get_bboxlog()
                          if kind != "ignore-text"]
        return (page, boxes) if boxes else None

    @staticmethod
    def glyph_boxes(page):
        """The boxes of what ``page`` draws, in the order it draws them, a
        box for each glyph: those of the bbox log cover a text object
        whole, across columns too."""
        chars = {}
        for span in page.get_texttrace():
            chars.setdefault(span["seqno"], []).extend(
                pymupdf.Rect(c[3]) for c in span["chars"])
        boxes = []
        for seqno, (kind, r) in enumerate(page.get_bboxlog()):
            if kind in ("fill-text", "stroke-text"):
                boxes.extend(b for b in chars.get(seqno, ()) if not b.is_empty)
            elif kind != "ignore-text":
                boxes.append(pymupdf.Rect(r))
        return boxes

    def row(self, parts, scale):
        gap = 3.0
        pieces = []  # (pixmap, points above the baseline)
        for part in parts:
            if not (drawn := self.ink(part)):
                return None, None
            page, boxes = drawn
            ink = boxes[0]
            for box in boxes[1:]:
                ink |= box
            ink = pymupdf.Rect(ink.x0 - 1, ink.y0 - 1, ink.x1 + 1, ink.y1 + 1)
            pix = page.get_pixmap(matrix=pymupdf.Matrix(scale, scale), clip=ink, alpha=False)
            baseline = part.get("baseline")
            pieces.append((pix, None if baseline is None else baseline - ink.y0))
        if len(pieces) == 1:
            return pieces[0]
        # Pixel rows above and below the common baseline.
        above = max(round(a * scale) for _, a in pieces)
        below = max(p.height - round(a * scale) for p, a in pieces)
        pix = blank(sum(p.width for p, _ in pieces) + round(gap * scale) * (len(pieces) - 1),
                    above + below)
        x = 0
        for part, a in pieces:
            part.set_origin(x, above - round(a * scale))
            pix.copy(part, part.irect)
            x += part.width + round(gap * scale)
        return pix, above / scale

    def column(self, parts, scale):
        gap, split = 4.0, 20.0
        bands = []  # (pixels from the left, pixmap)
        for part in parts:
            if not (drawn := self.ink(part)):
                return None
            page, _ = drawn
            rects = []
            for box in self.glyph_boxes(page):
                if rects and rects[-1].y0 - split < box.y1 and box.y0 < rects[-1].y1 + split:
                    rects[-1] |= box
                else:
                    rects.append(box)
            for r in rects:
                left = min(o.x0 for o in rects if o.x0 < r.x1 and r.x0 < o.x1)
                clip = pymupdf.Rect(r.x0 - 2, r.y0 - 3, r.x1 + 2, r.y1 + 3)
                bands.append((round((r.x0 - left) * scale),
                              page.get_pixmap(matrix=pymupdf.Matrix(scale, scale), clip=clip,
                                              alpha=False)))
        step = round(gap * scale)
        pix = blank(max(x + p.width for x, p in bands),
                    sum(p.height for _, p in bands) + step * (len(bands) - 1))
        y = 0
        for x, band in bands:
            band.set_origin(x, y)
            pix.copy(band, band.irect)
            y += band.height + step
        return pix

    def render(self, msg):
        reply = {"rendered": msg["render"]}
        scale, above = msg["scale"], None
        if msg.get("layout") == "column":
            pix = self.column(msg["parts"], scale)
        else:
            pix, above = self.row(msg["parts"], scale)
        if pix is None:
            reply["error"] = "the display list cannot draw this"
            return reply
        pix.tint_with(rgb_int(color(msg.get("fg"), "black")), rgb_int(color(msg.get("bg"), "white")))
        reply["png"] = base64.b64encode(pix.tobytes("png")).decode("ascii")
        if above is not None:
            reply["ascent"] = max(0, min(100, round(100 * above * scale / pix.height)))
        return reply

    def run(self):
        try:
            fcntl.fcntl(0, fcntl.F_SETPIPE_SZ, 1 << 20)
        except OSError:
            pass
        stdin = sys.stdin.buffer
        while len(head := stdin.read(5)) == 5:
            body = stdin.read(U32.unpack_from(head)[0] - 1)
            try:
                if head[4] == 0:
                    msg = json.loads(body)
                    if "render" in msg:
                        print(json.dumps(self.render(msg)), flush=True)
                else:
                    self.frame(head[4], body)
            except Exception:
                traceback.print_exc()


if __name__ == "__main__":
    if sys.argv[1:] == ["--render"]:
        sys.exit(Renderer().run())
    sys.exit(Viewer().run([sys.argv[0]]))
