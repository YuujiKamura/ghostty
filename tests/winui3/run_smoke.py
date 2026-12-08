"""WinUI3 smoke suite without PowerShell.

Python port of the core of run-all-tests.ps1 (lifecycle, IME overlay, drag
bar, window ops, CP roundtrip, CP input, input tab routing) plus a generated
matrix for the tab-slot control-plane commands (SET_TAB_IMAGE / SET_TAB_SLOT /
SET_TAB_LABEL / SET_TAB_ACCENT / SET_TAB_WEB).

Why it exists: run-all-tests.ps1 needs pwsh, and pwsh cannot start while the
AMSI provider (Defender) is wedged. This runner uses only the Python standard
library (ctypes) so the same checks still run in that state.

Usage: python tests/winui3/run_smoke.py [--exe PATH] [--deckpilot PATH] [--only NAME,NAME]
                                        [--keep-open] [--foreground]

By default everything runs in the background: the Ghostty window is shown
without activation beyond the right edge of the virtual screen, at the bottom
of the z-order (UI Automation needs a shown window), so the person using the
PC never sees it. Tests that must put the window on screen (window move/minimize,
touch-injected splitter drags and close taps) only run with --foreground and
are reported as SKIP otherwise.
Exit code = number of failed tests.
"""

from __future__ import annotations

import argparse
import base64
import http.server
import ctypes
import ctypes.wintypes as wt
import itertools
import json
import os
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
user32 = ctypes.WinDLL("user32", use_last_error=True)
# Per-monitor-v2 DPI awareness: without it Windows virtualizes window rects
# for this process and every geometry check is off by the display scale.
user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))

WS_CHILD = 0x40000000
WS_VISIBLE = 0x10000000
WS_EX_TRANSPARENT = 0x00000020
GWL_STYLE = -16
GWL_EXSTYLE = -20
SW_MINIMIZE = 6
SW_RESTORE = 9
WM_CLOSE = 0x0010

user32.GetWindowLongW.restype = ctypes.c_long
user32.GetWindowLongW.argtypes = [wt.HWND, ctypes.c_int]
user32.GetDpiForWindow.restype = wt.UINT
user32.GetDpiForWindow.argtypes = [wt.HWND]
user32.AdjustWindowRectExForDpi.argtypes = [ctypes.POINTER(wt.RECT), wt.DWORD, wt.BOOL, wt.DWORD, wt.UINT]
user32.PostMessageW.argtypes = [wt.HWND, wt.UINT, wt.WPARAM, wt.LPARAM]
user32.MoveWindow.argtypes = [wt.HWND, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, wt.BOOL]
user32.ShowWindow.argtypes = [wt.HWND, ctypes.c_int]
user32.IsIconic.argtypes = [wt.HWND]
user32.IsWindowVisible.argtypes = [wt.HWND]
user32.GetWindowRect.argtypes = [wt.HWND, ctypes.POINTER(wt.RECT)]
user32.GetClientRect.argtypes = [wt.HWND, ctypes.POINTER(wt.RECT)]
user32.GetClassNameW.argtypes = [wt.HWND, wt.LPWSTR, ctypes.c_int]
user32.GetWindowThreadProcessId.argtypes = [wt.HWND, ctypes.POINTER(wt.DWORD)]
EnumProc = ctypes.WINFUNCTYPE(wt.BOOL, wt.HWND, wt.LPARAM)


class TestFailure(Exception):
    pass


def check(cond: bool, msg: str) -> None:
    if not cond:
        raise TestFailure(msg)
    print(f"  PASS: {msg}", flush=True)


def check_range(value: float, lo: float, hi: float, msg: str) -> None:
    check(lo <= value <= hi, f"{msg} (value={value}, range=[{lo}, {hi}])")


def wait_for(pred, timeout_s: float, desc: str, interval: float = 0.25):
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        v = pred()
        if v:
            return v
        time.sleep(interval)
    raise TestFailure(f"timed out after {timeout_s}s waiting for {desc}")


# ------------------------------------------------------------------ win32

def class_name(hwnd) -> str:
    buf = ctypes.create_unicode_buffer(256)
    user32.GetClassNameW(hwnd, buf, 256)
    return buf.value


def window_pid(hwnd) -> int:
    pid = wt.DWORD()
    user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
    return pid.value


def top_windows_of(pid: int) -> list:
    out = []

    def cb(h, _):
        if window_pid(h) == pid:
            out.append(h)
        return True

    user32.EnumWindows(EnumProc(cb), 0)
    return out


def child_windows(hwnd) -> list:
    out = []

    def cb(h, _):
        out.append((h, class_name(h)))
        return True

    user32.EnumChildWindows(hwnd, EnumProc(cb), 0)
    return out


def child_by_class(hwnd, cls: str):
    for h, c in child_windows(hwnd):
        if c == cls:
            return h
    return None


def window_rect(hwnd) -> wt.RECT:
    r = wt.RECT()
    if not user32.GetWindowRect(hwnd, ctypes.byref(r)):
        raise TestFailure(f"GetWindowRect failed for {hwnd}")
    return r


def client_rect(hwnd) -> wt.RECT:
    r = wt.RECT()
    if not user32.GetClientRect(hwnd, ctypes.byref(r)):
        raise TestFailure(f"GetClientRect failed for {hwnd}")
    return r


def wh(r: wt.RECT) -> tuple[int, int]:
    return r.right - r.left, r.bottom - r.top


# ------------------------------------------------------------------ control plane

def cp_request(pipe: str, req: str, timeout_s: float = 3.0) -> str:
    deadline = time.monotonic() + timeout_s
    last = None
    while time.monotonic() < deadline:
        try:
            with open(pipe, "r+b", buffering=0) as f:
                f.write((req + "\n").encode("utf-8"))
                chunks = []
                while True:
                    b = f.read(65536)
                    if not b:
                        break
                    chunks.append(b)
                reply = b"".join(chunks).decode("utf-8", "replace")
            if reply.startswith("BUSY"):  # server asks the client to retry
                time.sleep(0.2)
                continue
            return reply
        except OSError as e:  # pipe busy / not yet listening
            last = e
            time.sleep(0.1)
    raise TestFailure(f"CP request {req[:40]!r} failed: {last}")


def b64(s: str) -> str:
    return base64.b64encode(s.encode("utf-8")).decode("ascii")


def list_tabs(pipe: str) -> tuple[int, int]:
    head = cp_request(pipe, "LIST_TABS").splitlines()[0].strip().split("|")
    return int(head[1]), int(head[2])


def tail(pipe: str, tab: int) -> str:
    return cp_request(pipe, f"TAIL|200|{tab}")



# ------------------------------------------------------------------ pixels / touch / UIA
# Used to exercise the preview splitter and close button without touching the
# user's mouse: positions come from a PrintWindow capture and UI Automation,
# input is injected as touch (InjectTouchInput), which leaves the cursor alone.

gdi32 = ctypes.WinDLL("gdi32", use_last_error=True)
user32.PrintWindow.argtypes = [wt.HWND, wt.HDC, wt.UINT]
user32.GetDC.argtypes = [wt.HWND]
user32.GetDC.restype = wt.HDC
user32.ReleaseDC.argtypes = [wt.HWND, wt.HDC]
gdi32.CreateCompatibleDC.argtypes = [wt.HDC]
gdi32.CreateCompatibleDC.restype = wt.HDC
gdi32.CreateDIBSection.argtypes = [wt.HDC, ctypes.c_void_p, wt.UINT, ctypes.POINTER(ctypes.c_void_p), wt.HANDLE, wt.DWORD]
gdi32.CreateDIBSection.restype = wt.HBITMAP
gdi32.SelectObject.argtypes = [wt.HDC, wt.HGDIOBJ]
gdi32.SelectObject.restype = wt.HGDIOBJ
gdi32.DeleteObject.argtypes = [wt.HGDIOBJ]
gdi32.DeleteDC.argtypes = [wt.HDC]
user32.SetWindowPos.argtypes = [wt.HWND, wt.HWND, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, wt.UINT]

GRIP_RGB = (0x3A, 0x43, 0x56)  # tab_slot.zig splitterXaml grip line


class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [("biSize", wt.DWORD), ("biWidth", wt.LONG), ("biHeight", wt.LONG), ("biPlanes", wt.WORD),
                ("biBitCount", wt.WORD), ("biCompression", wt.DWORD), ("biSizeImage", wt.DWORD),
                ("biXPelsPerMeter", wt.LONG), ("biYPelsPerMeter", wt.LONG), ("biClrUsed", wt.DWORD),
                ("biClrImportant", wt.DWORD)]


def capture_window(hwnd) -> tuple[int, int, bytes]:
    """BGRA pixels of the whole window via PrintWindow(PW_RENDERFULLCONTENT)."""
    w, h = wh(window_rect(hwnd))
    hdc = user32.GetDC(hwnd)
    mem = gdi32.CreateCompatibleDC(hdc)
    bmi = BITMAPINFOHEADER(ctypes.sizeof(BITMAPINFOHEADER), w, -h, 1, 32, 0, 0, 0, 0, 0, 0)
    bits = ctypes.c_void_p()
    bmp = gdi32.CreateDIBSection(mem, ctypes.byref(bmi), 0, ctypes.byref(bits), None, 0)
    old = gdi32.SelectObject(mem, bmp)
    try:
        if not user32.PrintWindow(hwnd, mem, 2):
            raise TestFailure("PrintWindow failed")
        data = ctypes.string_at(bits, w * h * 4)
    finally:
        gdi32.SelectObject(mem, old)
        gdi32.DeleteObject(bmp)
        gdi32.DeleteDC(mem)
        user32.ReleaseDC(hwnd, hdc)
    return w, h, data


def _is_grip(data: bytes, w: int, x: int, y: int, tol: int = 10) -> bool:
    i = (y * w + x) * 4
    b, g, r = data[i], data[i + 1], data[i + 2]
    return abs(r - GRIP_RGB[0]) <= tol and abs(g - GRIP_RGB[1]) <= tol and abs(b - GRIP_RGB[2]) <= tol


def find_grip(hwnd, edge: str):
    """Window-relative pixel coordinate (x or y) of the splitter grip line, or None.
    Requires a long run of grip-coloured pixels so a stray pixel cannot match."""
    w, h, data = capture_window(hwnd)
    if edge == "right":
        hits = [x for x in range(2, w - 2) if all(_is_grip(data, w, x, y) for y in (int(h * 0.45), int(h * 0.6), int(h * 0.75)))]
    else:
        hits = [y for y in range(2, h - 2) if all(_is_grip(data, w, x, y) for x in (int(w * 0.2), int(w * 0.4), int(w * 0.6)))]
    if not hits:
        return None
    return sum(hits) / len(hits)


class POINTER_INFO(ctypes.Structure):
    _fields_ = [("pointerType", wt.DWORD), ("pointerId", wt.UINT), ("frameId", wt.UINT), ("pointerFlags", wt.DWORD),
                ("sourceDevice", wt.HANDLE), ("hwndTarget", wt.HWND), ("ptPixelLocation", wt.POINT),
                ("ptHimetricLocation", wt.POINT), ("ptPixelLocationRaw", wt.POINT), ("ptHimetricLocationRaw", wt.POINT),
                ("dwTime", wt.DWORD), ("historyCount", wt.UINT), ("InputData", ctypes.c_int32), ("dwKeyStates", wt.DWORD),
                ("PerformanceCount", ctypes.c_uint64), ("ButtonChangeType", ctypes.c_int)]


class POINTER_TOUCH_INFO(ctypes.Structure):
    _fields_ = [("pointerInfo", POINTER_INFO), ("touchFlags", wt.DWORD), ("touchMask", wt.DWORD),
                ("rcContact", wt.RECT), ("rcContactRaw", wt.RECT), ("orientation", wt.UINT), ("pressure", wt.UINT)]


PT_TOUCH = 2
PF_DOWN, PF_UPDATE, PF_UP = 0x00010000, 0x00020000, 0x00040000
PF_INRANGE, PF_INCONTACT = 0x00000002, 0x00000004
_touch_ready = False


def _touch(x: int, y: int, flags: int) -> None:
    global _touch_ready
    if not _touch_ready:
        if not user32.InitializeTouchInjection(1, 3):  # TOUCH_FEEDBACK_NONE
            raise TestFailure(f"InitializeTouchInjection failed ({ctypes.get_last_error()})")
        _touch_ready = True
    t = POINTER_TOUCH_INFO()
    t.pointerInfo.pointerType = PT_TOUCH
    t.pointerInfo.pointerId = 0
    t.pointerInfo.pointerFlags = flags
    t.pointerInfo.ptPixelLocation = wt.POINT(x, y)
    t.touchMask = 0x7  # contact area | orientation | pressure
    t.rcContact = wt.RECT(x - 2, y - 2, x + 2, y + 2)
    t.orientation = 90
    t.pressure = 32000
    if not user32.InjectTouchInput(1, ctypes.byref(t)):
        raise TestFailure(f"InjectTouchInput failed ({ctypes.get_last_error()}) at {x},{y}")


def touch_tap(x: int, y: int) -> None:
    _touch(x, y, PF_DOWN | PF_INRANGE | PF_INCONTACT)
    time.sleep(0.05)
    _touch(x, y, PF_UP)


def touch_drag(x0: int, y0: int, x1: int, y1: int, steps: int = 12) -> None:
    _touch(x0, y0, PF_DOWN | PF_INRANGE | PF_INCONTACT)
    time.sleep(0.05)
    for i in range(1, steps + 1):
        x = round(x0 + (x1 - x0) * i / steps)
        y = round(y0 + (y1 - y0) * i / steps)
        _touch(x, y, PF_UPDATE | PF_INRANGE | PF_INCONTACT)
        time.sleep(0.02)
    time.sleep(0.05)
    _touch(x1, y1, PF_UP)


def uia_find_by_name(hwnd, name: str):
    """Screen RECT of the first visible UIA element under hwnd whose Name is `name`, or None."""
    try:
        import comtypes.client as cc
        cc.GetModule("UIAutomationCore.dll")
        from comtypes.gen.UIAutomationClient import CUIAutomation, IUIAutomation
    except ImportError as e:  # pragma: no cover - environment
        raise TestFailure(f"comtypes is required for UIA lookups: {e}")
    uia = cc.CreateObject(CUIAutomation, interface=IUIAutomation)
    root = uia.ElementFromHandle(hwnd)
    found = root.FindAll(4, uia.CreatePropertyCondition(30005, name))  # TreeScope_Descendants, UIA_NamePropertyId
    for i in range(found.Length):
        r = found.GetElement(i).CurrentBoundingRectangle
        if r.right > r.left and r.bottom > r.top:
            return r
    return None

def _uia():
    try:
        import comtypes.client as cc
        cc.GetModule("UIAutomationCore.dll")
        from comtypes.gen import UIAutomationClient as UIA
    except ImportError as e:  # pragma: no cover - environment
        raise TestFailure(f"comtypes is required for UIA lookups: {e}")
    return cc.CreateObject(UIA.CUIAutomation, interface=UIA.IUIAutomation), UIA


def uia_root(hwnd):
    uia, _ = _uia()
    return uia, uia.ElementFromHandle(hwnd)


def uia_find(uia, root, name: str):
    """First descendant whose UIA Name is `name` (works on a hidden window)."""
    el = root.FindFirst(4, uia.CreatePropertyCondition(30005, name))  # TreeScope_Descendants, UIA_NamePropertyId
    return el if el else None


def uia_invoke(el) -> None:
    _, UIA = _uia()
    pat = el.GetCurrentPattern(10000)  # UIA_InvokePatternId
    if not pat:
        raise TestFailure("element has no Invoke pattern")
    pat.QueryInterface(UIA.IUIAutomationInvokePattern).Invoke()


def uia_top(el) -> int:
    return int(el.CurrentBoundingRectangle.top)


def uia_scroll_into_view(el) -> None:
    _, UIA = _uia()
    pat = el.GetCurrentPattern(10017)  # UIA_ScrollItemPatternId
    if not pat:
        raise TestFailure("element has no ScrollItem pattern")
    pat.QueryInterface(UIA.IUIAutomationScrollItemPattern).ScrollIntoView()

# ------------------------------------------------------------------ fixtures

# Web preview fixture: a "slide" area that goes to the next slide on every tap
# (page turning, like a published Google Slides deck), followed by tall solid
# colour bands so a scroll changes the pixel under a fixed point. Colours stay
# clear of the splitter grip colour.
# Keyboard fixture: a focused textarea (exposed to UIA as "keys box").
WEB_KEYS_HTML = """<!doctype html><html><head><meta charset="utf-8"><title>keys</title></head>
<body style="margin:0;background:#202830"><textarea id="ta" aria-label="keys box" autofocus
style="display:block;width:95%;height:200px;font:20px monospace"></textarea></body></html>"""

WEB_CDP_HTML = """<!doctype html><meta charset="utf-8"><title>drag fixture</title>
<style>
body { margin: 0; background: #202830 }
#shape { position: absolute; left: 24px; top: 24px; width: 40px; height: 40px;
         background: #ff00bb; touch-action: none }
</style>
<div id="shape"></div>
<script>
const shape = document.getElementById("shape");
let offset;
shape.onpointerdown = e => {
    offset = [e.offsetX, e.offsetY];
};
document.onpointermove = e => {
    if (!offset || !(e.buttons & 1)) return;
    shape.style.left = (e.clientX - offset[0]) + "px";
    shape.style.top = (e.clientY - offset[1]) + "px";
};
document.onpointerup = document.onpointercancel = () => { offset = null; };
</script>
"""

WEB_SLIDE_RGBS = [(0x20, 0x50, 0xC0), (0x20, 0xC0, 0x50), (0xC0, 0x50, 0x20)]
WEB_FIXTURE_HTML = """<!doctype html><html><head><meta charset="utf-8"><style>
html,body{margin:0;padding:0}
.b{height:420px}
#btn{display:block;width:100%;height:300px;border:0;background:#2050C0}
</style></head><body>
<button id="btn" aria-label="slide 1" onclick="var c=['#2050C0','#20C050','#C05020'];var n=((+this.dataset.n||0)+1)%3;this.dataset.n=n;this.style.background=c[n];this.setAttribute('aria-label','slide '+(n+1))"></button>
<div class="b" style="background:#C03020"></div><div class="b" style="background:#E0C020"></div>
<div class="b" style="background:#8020C0"></div><div class="b" style="background:#20B0B0"></div>
<div class="b" style="background:#F08080"></div><div class="b" style="background:#606000"></div>
<div class="b" style="background:#C03020"></div><div class="b" style="background:#E0C020"></div>
<button aria-label="page end" style="display:block;width:100%;height:40px;border:0;background:#303030"></button>
</body></html>
"""


class _QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):  # keep the suite output readable
        pass


def write_png(path: Path, w: int, h: int, rgb: tuple[int, int, int]) -> None:
    row = b"\x00" + bytes(rgb) * w
    raw = row * h

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    path.write_bytes(png)


def png_samples(path: Path, css_width: float, coordinates: list[tuple[int, int]]) -> list[tuple[int, ...]]:
    """Read RGB samples from Chromium's 8-bit RGB/RGBA screenshot PNG."""
    png = path.read_bytes()
    check(png.startswith(b"\x89PNG\r\n\x1a\n"), "screenshot is PNG")
    width, height, depth, color, _, _, interlace = struct.unpack_from(">IIBBBBB", png, 16)
    check(depth == 8 and color in (2, 6) and interlace == 0, "supported screenshot PNG format")
    channels = 3 if color == 2 else 4
    scale = width / css_width
    pixels = [(int(x * scale), int(y * scale)) for x, y in coordinates]
    check(all(0 <= x < width and 0 <= y < height for x, y in pixels), "samples within screenshot")
    data = bytearray()
    offset = 8
    while offset + 12 <= len(png):
        size, tag = struct.unpack_from(">I4s", png, offset)
        if tag == b"IDAT":
            data.extend(png[offset + 8:offset + 8 + size])
        offset += size + 12
    raw = zlib.decompress(data)
    stride = width * channels
    previous = bytearray(stride)
    wanted_rows = {y for _, y in pixels}
    rows = {}
    for y in range(max(p[1] for p in pixels) + 1):
        offset = y * (stride + 1)
        mode = raw[offset]
        row = bytearray(raw[offset + 1:offset + 1 + stride])
        if mode > 4:
            raise TestFailure(f"unsupported PNG row filter {mode}")
        if mode:
            for i in range(stride):
                a = row[i - channels] if i >= channels else 0
                b = previous[i]
                c = previous[i - channels] if i >= channels else 0
                if mode == 1:
                    predictor = a
                elif mode == 2:
                    predictor = b
                elif mode == 3:
                    predictor = (a + b) // 2
                else:
                    pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                    predictor = a if pa <= pb and pa <= pc else b if pb <= pc else c
                row[i] = (row[i] + predictor) & 255
        if y in wanted_rows:
            rows[y] = row
        previous = row
    return [tuple(rows[y][x * channels:x * channels + 3]) for x, y in pixels]


# ------------------------------------------------------------------ suite

class Suite:
    def __init__(self, args):
        self.args = args
        self.only = set(args.only.split(",")) if args.only else None
        self.results: list[dict] = []
        self.proc = None
        self.hwnd = None
        self.session = None
        self.pipe = None
        self.deckpilot = args.deckpilot or shutil.which("deckpilot")
        self.fixtures = Path(tempfile.mkdtemp(prefix="ghostty-smoke-"))
        self.web = None  # local http server for SET_TAB_WEB pages (started on demand)

    # -- harness
    def run(self, name: str, fn, attempts: int = 2, foreground: bool = False) -> None:
        if self.only and name not in self.only and not any(name.startswith(o) for o in self.only):
            print(f"  SKIP: {name}")
            return
        if foreground and not self.args.foreground:
            # Needs the window on screen (touch input / window moves): never
            # done silently, so it is counted as SKIP, not PASS.
            print(f"\n--- {name} ---\n  SKIP: {name} (needs --foreground: puts the window on screen)", flush=True)
            self.results.append({"Name": name, "Status": "SKIP", "Time": 0, "Error": "needs --foreground"})
            return
        print(f"\n--- {name} ---", flush=True)
        t0 = time.monotonic()
        err = None
        for attempt in range(1, attempts + 1):
            try:
                fn()
                self.results.append({"Name": name, "Status": "PASS", "Time": int((time.monotonic() - t0) * 1000), "Error": None})
                if attempt > 1:
                    print(f"  RECOVERED: {name} on attempt {attempt}")
                return
            except Exception as e:  # noqa: BLE001 - every failure is a test failure
                err = e
                if attempt < attempts:
                    print(f"  RETRY: {name} attempt {attempt} failed ({e})")
                    time.sleep(1.5)
        self.results.append({"Name": name, "Status": "FAIL", "Time": int((time.monotonic() - t0) * 1000), "Error": str(err)})
        print(f"  FAIL: {name}: {err}", flush=True)

    def alive(self) -> bool:
        return self.proc is not None and self.proc.poll() is None

    def log_text(self) -> str:
        p = Path(os.environ.get("TEMP", tempfile.gettempdir())) / f"ghostty_debug_{self.proc.pid}.log"
        try:
            return p.read_text("utf-8", "replace")
        except OSError:
            return ""

    def ensure_session(self) -> str:
        if self.session:
            return self.session
        if not self.deckpilot:
            raise TestFailure("deckpilot not on PATH")

        def probe():
            try:
                out = subprocess.run([self.deckpilot, "list", "--json"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=10).stdout
                for s in json.loads(out or "[]"):
                    if s.get("pid") == self.proc.pid and s.get("name"):
                        return s["name"]
            except (subprocess.SubprocessError, json.JSONDecodeError):
                return None
            return None

        self.session = wait_for(probe, 20, f"deckpilot to list PID {self.proc.pid}", 0.5)
        self.pipe = rf"\\.\pipe\ghostty-winui3-{self.session}-{self.proc.pid}"
        print(f"  CP session: {self.session}")
        return self.session

    def deck(self, *a: str) -> str:
        return subprocess.run([self.deckpilot, *a], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=30).stdout

    # -- launch / stop
    def launch(self) -> None:
        exe = Path(self.args.exe or REPO / "zig-out-winui3" / "bin" / "ghostty.exe").resolve()
        if not exe.is_file():
            raise SystemExit(f"ghostty.exe not found at {exe}; build first with ./build-winui3.sh")
        env = dict(os.environ, GHOSTTY_CONTROL_PLANE="1", KS_NO_ACTIVATE="1")
        # Keep the test's WebView2 profile out of the user's signed-in one
        # (%LOCALAPPDATA%\ghostty-win\webview2); Ghostty leaves a preset value alone.
        self.webview_profile = Path(tempfile.mkdtemp(prefix="ghostty-smoke-webview2-"))
        env["WEBVIEW2_USER_DATA_FOLDER"] = str(self.webview_profile)
        print(f"=== Launching {exe} ===", flush=True)
        self.exe = exe
        self.proc = subprocess.Popen([str(exe)], env=env)

        def find():
            # KS_NO_ACTIVATE=1 makes ghostty ShowWindow(HIDE), so the window is
            # matched by class, not visibility (same as the ps1 PID strategy).
            for h in top_windows_of(self.proc.pid):
                if class_name(h) == "GhosttyWindow":
                    return h
            return None

        self.hwnd = wait_for(find, 15, "Ghostty top-level window")
        print(f"  Window ready: HWND=0x{int(self.hwnd):X} class={class_name(self.hwnd)}")
        if not self.args.foreground:
            self._park_offscreen()
        time.sleep(0.5)

    def _park_offscreen(self) -> None:
        """Show the window without activating it, beyond the right edge of the
        virtual screen and at the bottom of the z-order. A hidden window exposes
        no XAML/WebView2 content to UI Automation, an off-screen visible one
        does, and the person using the PC never sees it."""
        vx, vy = user32.GetSystemMetrics(76), user32.GetSystemMetrics(77)  # SM_XVIRTUALSCREEN / SM_YVIRTUALSCREEN
        vw = user32.GetSystemMetrics(78)  # SM_CXVIRTUALSCREEN
        HWND_BOTTOM = wt.HWND(1)
        user32.SetWindowPos(self.hwnd, HWND_BOTTOM, vx + vw + 200, vy, 1600, 1000, 0x0010 | 0x0040)  # NOACTIVATE|SHOWWINDOW
        print(f"  Parked off-screen at x={vx + vw + 200} (background mode)")

    def stop(self) -> None:
        if not self.alive():
            return
        if self.hwnd:
            user32.PostMessageW(self.hwnd, WM_CLOSE, 0, 0)
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        print("  Ghostty process stopped.")

    # -- phase 1
    def t_lifecycle(self):
        check(self.alive(), "process alive")
        log = wait_for(lambda: (t := self.log_text()) and "Present OK" in t and t, 15, "first Present OK in log")
        check("App.init: EXIT OK" in log, "App.init completed")
        check("initXaml step 8" in log, "initXaml step 8 reached")
        check("Present OK" in log, "D3D11 rendering active")
        check("control plane DLL started" in log or "control plane started" in log, "control plane loaded")

    def t_ime_overlay(self):
        ov = wait_for(lambda: child_by_class(self.hwnd, "GhosttyInputOverlay"), 5, "GhosttyInputOverlay child")
        w, h = wh(window_rect(ov))
        check_range(w, 1, 8, "input overlay width in fallback range")
        check_range(h, 1, 8, "input overlay height in fallback range")
        style = user32.GetWindowLongW(ov, GWL_STYLE)
        ex = user32.GetWindowLongW(ov, GWL_EXSTYLE)
        check(style & WS_CHILD != 0, "input overlay has WS_CHILD")
        check(style & WS_VISIBLE != 0, "input overlay has WS_VISIBLE")
        check(ex & WS_EX_TRANSPARENT != 0, "input overlay has WS_EX_TRANSPARENT")

    def t_drag_bar(self):
        dpi = user32.GetDpiForWindow(self.hwnd)
        check_range(dpi, 96, 768, "GetDpiForWindow sane")
        style = user32.GetWindowLongW(self.hwnd, GWL_STYLE)
        frame = wt.RECT()
        user32.AdjustWindowRectExForDpi(ctypes.byref(frame), style & 0xFFFFFFFF, False, 0, dpi)
        exp_h = -frame.top
        bar = child_by_class(self.hwnd, "GhosttyDragBar")
        check(bar is not None, "GhosttyDragBar child exists")
        dr, wr = window_rect(bar), window_rect(self.hwnd)
        cw, _ = wh(client_rect(self.hwnd))
        dw, dh = wh(dr)
        scale = dpi / 96.0
        cap_w = int(138 * scale)
        border_w = int(round(8 * scale))
        tab_right = dr.left - wr.left
        exp_w = max(0, cw - tab_right - cap_w - border_w)
        print(f"  DPI={dpi} expH={exp_h} expW={exp_w} bar={dw}x{dh} client_w={cw}")
        htol = int(max(6, exp_h * 0.10))
        check_range(dh, max(24, exp_h - htol), exp_h + htol + 2, "drag bar height matches frame top")
        check(dw > 0, "drag bar width > 0")
        check(dw >= int(400 * scale * 0.5), "drag bar usable width")
        check(dw <= cw + 8, "drag bar not wider than client")
        tol = int(max(16, exp_w * 0.05))
        check_range(dw, max(64, exp_w - tol), exp_w + tol, "drag bar width matches geometry")
        rtol = int(max(16, (cap_w + border_w) * 0.10))
        check_range(dr.right, wr.right - cap_w - border_w - rtol, wr.right + rtol, "drag bar right edge near caption buttons")
        check(dr.left > wr.left, "drag bar leaves tab area uncovered")

    def t_window_ops(self):
        user32.ShowWindow(self.hwnd, SW_RESTORE)
        time.sleep(0.3)
        # Start from a known size: a window already at the OS max-track size
        # (ghostty can open wider than the monitor) cannot grow, which would
        # fail the resize check for reasons unrelated to ghostty.
        user32.MoveWindow(self.hwnd, 100, 100, 1200, 800, True)
        time.sleep(0.5)
        tol = 30
        r = window_rect(self.hwnd)
        w, h = wh(r)
        user32.MoveWindow(self.hwnd, r.left + 200, r.top, w, h, True)
        time.sleep(0.3)
        check_range(window_rect(self.hwnd).left - r.left, 200 - tol, 200 + tol, "window moved ~200px")
        r = window_rect(self.hwnd)
        w, h = wh(r)
        check(bool(user32.MoveWindow(self.hwnd, r.left, r.top, w + 100, h + 80, True)), "MoveWindow resize ok")
        time.sleep(0.5)
        w2, h2 = wh(window_rect(self.hwnd))
        check_range(w2 - w, 100 - tol, 100 + tol, "width delta ~100")
        check_range(h2 - h, 80 - tol, 80 + tol, "height delta ~80")
        user32.ShowWindow(self.hwnd, SW_MINIMIZE)
        wait_for(lambda: user32.IsIconic(self.hwnd), 3, "minimized")
        check(bool(user32.IsIconic(self.hwnd)), "window minimized")
        user32.ShowWindow(self.hwnd, SW_RESTORE)
        wait_for(lambda: not user32.IsIconic(self.hwnd) and user32.IsWindowVisible(self.hwnd), 3, "restored")
        check(self.alive(), "window restored and process alive")

    # -- phase 2 / 3
    def t_session_detect(self):
        check(bool(self.ensure_session()), f"deckpilot lists PID {self.proc.pid}")

    def _echo_roundtrip(self, label: str):
        s = self.ensure_session()
        marker = f"{label}_marker_{random.randint(0, 10**9)}"
        self.deck("send", s, f"echo {marker}")
        wait_for(lambda: marker in self.deck("show", s, "--history"), 8, f"{marker} in history")
        check(True, f"{label}: marker found in buffer")

    def t_send_show(self):
        self._echo_roundtrip("roundtrip")

    def t_ascii(self):
        self._echo_roundtrip("keyboard_test")

    def t_tab_routing(self):
        self.ensure_session()
        caps = cp_request(self.pipe, "CAPABILITIES")
        check("input_tab_routing" in caps, "CAPABILITIES advertises input_tab_routing")
        count, active = list_tabs(self.pipe)
        if count < 2:
            cp_request(self.pipe, "NEW_TAB")
            wait_for(lambda: list_tabs(self.pipe)[0] >= 2, 10, "second tab")
            time.sleep(2)
            count, active = list_tabs(self.pipe)
        bg = 1 if active == 0 else 0
        marker = f"tab_route_marker_{random.randint(0, 10**9)}"
        resp = cp_request(self.pipe, f"INPUT|uia|{b64(f'echo {marker}' + chr(13))}|{bg}")
        check(resp.startswith("QUEUED|"), f"INPUT to tab {bg} queued ({resp.strip()})")
        wait_for(lambda: marker in tail(self.pipe, bg), 8, f"marker in background tab {bg}")
        check(marker not in tail(self.pipe, active), "marker absent from active tab")
        check(list_tabs(self.pipe)[1] == active, "active tab unchanged")
        lost = f"tab_route_lost_{random.randint(0, 10**9)}"
        cp_request(self.pipe, f"INPUT|uia|{b64(f'echo {lost}' + chr(13))}|{count + 5}")
        time.sleep(2)
        for i in range(count):
            check(lost not in tail(self.pipe, i), f"input for missing tab not typed into tab {i}")

    # -- tab slots (new feature matrix)
    def _pages(self, n: int) -> list[str]:
        out = []
        for i in range(n):
            p = self.fixtures / f"page_{n}_{i}.png"
            if not p.exists():
                write_png(p, 120, 160, ((40 + 9 * i) % 256, 90, (200 - 7 * i) % 256))
            out.append(str(p))
        return out

    def _applied_count(self) -> int:
        return self.log_text().count("drainTabSlots: applied")

    def t_tab_image_matrix(self):
        self.ensure_session()
        count, active = list_tabs(self.pipe)
        tabs = {"active": str(active), "by_id": None}
        ids = [ln for ln in cp_request(self.pipe, "LIST_TABS").splitlines()[1:] if "t_" in ln]
        tid = next((tok.split("=")[-1] for ln in ids for tok in ln.split("|") if "t_" in tok), None)
        if tid:
            tabs["by_id"] = f"id={tid if tid.startswith('t_') else 't_' + tid}"
        if not tabs["by_id"]:
            del tabs["by_id"]
        edges = ["right", "bottom"]
        sizes = ["560", "auto"]
        pages = [1, 2, 20]
        captions = [None, "preview caption"]
        n = 0
        for (tab_kind, tab_sel), edge, size, npages, cap in itertools.product(tabs.items(), edges, sizes, pages, captions):
            before = self._applied_count()
            req = f"SET_TAB_IMAGE|{tab_sel}|{edge}|{size}|{b64(chr(10).join(self._pages(npages)))}"
            if cap is not None:
                req += f"|{b64(cap)}"
            resp = cp_request(self.pipe, req).strip()
            label = f"image tab={tab_kind} edge={edge} size={size} pages={npages} caption={cap is not None}"
            check(resp.startswith("OK|") and f"edge={edge}" in resp and "kind=image" in resp, f"{label}: {resp}")
            if npages > 1:
                check(f"pages={npages}" in resp, f"{label}: reply carries pages={npages}")
            wait_for(lambda: self._applied_count() > before, 5, f"{label} applied on UI thread")
            clr = cp_request(self.pipe, f"SET_TAB_IMAGE|{tab_sel}|{edge}|0|clear").strip()
            check(clr.startswith("OK|") and "kind=clear" in clr, f"{label}: clear -> {clr}")
            check(self.alive(), f"{label}: process alive")
            n += 1
        print(f"  image matrix: {n} combinations")

    def t_tab_image_errors(self):
        self.ensure_session()
        good = self._pages(1)[0]
        bad_ext = self.fixtures / "not_image.txt"
        bad_ext.write_text("x")
        cases = [
            ("missing file", b64(str(self.fixtures / "nope.png")), "ERR|image_not_found"),
            ("unsupported ext", b64(str(bad_ext)), "ERR|unsupported_image_ext"),
            ("relative path", b64("page.png"), "ERR|image_path_not_local"),
            ("unc path", b64(r"\\server\share\a.png"), "ERR|image_path_not_local"),
            ("traversal", b64(str(self.fixtures / ".." / "x" / ".." / "a.png")), "ERR|image_traversal_forbidden"),
            ("21 pages", b64("\n".join(self._pages(20) + [good])), "ERR|too_many_image_pages"),
            ("one missing among pages", b64("\n".join([good, str(self.fixtures / "nope2.png")])), "ERR|image_not_found"),
            ("bad base64", "!!!", "ERR|invalid_base64"),
            ("directory", b64(str(self.fixtures)), "ERR|"),
        ]
        for edge, (name, payload, want) in itertools.product(["right", "bottom"], cases):
            resp = cp_request(self.pipe, f"SET_TAB_IMAGE|0|{edge}|560|{payload}").strip()
            check(resp.startswith(want), f"error {name} edge={edge}: {resp}")
        for name, req, want in [
            ("bad edge", f"SET_TAB_IMAGE|0|left|560|{b64(good)}", "ERR|invalid_edge"),
            ("bad size", f"SET_TAB_IMAGE|0|right|abc|{b64(good)}", "ERR|invalid_size"),
            ("missing tab", f"SET_TAB_IMAGE|99|right|560|{b64(good)}", "ERR|"),
            ("short usage", "SET_TAB_IMAGE|0|right", "ERR|"),
        ]:
            resp = cp_request(self.pipe, req).strip()
            check(resp.startswith(want), f"error {name}: {resp}")
        check(self.alive(), "process alive after error matrix")

    def t_tab_slot_xaml(self):
        self.ensure_session()
        ok_xaml = '<TextBlock xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Text="slot"/>'
        for edge, size in itertools.product(["right", "bottom"], ["300", "auto"]):
            before = self._applied_count()
            resp = cp_request(self.pipe, f"SET_TAB_SLOT|0|{edge}|{size}|{b64(ok_xaml)}").strip()
            check(resp.startswith("OK|") and f"edge={edge}" in resp, f"xaml slot edge={edge} size={size}: {resp}")
            wait_for(lambda: self._applied_count() > before, 5, f"xaml slot {edge} applied")
            clr = cp_request(self.pipe, f"SET_TAB_SLOT|0|{edge}|0|clear").strip()
            check(clr.startswith("OK|"), f"xaml slot clear edge={edge}: {clr}")
        for name, xaml, want in [
            ("x:Class", '<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" x:Class="A"/>', "ERR|x_class_forbidden"),
            ("event attr", '<Button xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Click="Go"/>', "ERR|event_attr_forbidden"),
            ("malformed", "<Grid", "ERR|"),
        ]:
            resp = cp_request(self.pipe, f"SET_TAB_SLOT|0|right|300|{b64(xaml)}").strip()
            check(resp.startswith(want), f"xaml reject {name}: {resp}")
        check(self.alive(), "process alive after xaml slot matrix")

    def t_tab_label_accent(self):
        self.ensure_session()
        for label in ["builder", "日本語ラベル", "x" * 32]:
            resp = cp_request(self.pipe, f"SET_TAB_LABEL|0|{b64(label)}").strip()
            check(resp.startswith("OK|") and "label=set" in resp, f"label {label[:10]!r}: {resp}")
        resp = cp_request(self.pipe, "SET_TAB_LABEL|0|clear").strip()
        check(resp.startswith("OK|") and "label=clear" in resp, f"label clear: {resp}")
        for color in ["#FF8800", "clear"]:
            resp = cp_request(self.pipe, f"SET_TAB_ACCENT|0|{color}").strip()
            check(resp.startswith("OK|"), f"accent {color}: {resp}")
        resp = cp_request(self.pipe, "SET_TAB_ACCENT|0|not-a-color").strip()
        check(resp.startswith("ERR|invalid_color"), f"accent invalid color: {resp}")
        time.sleep(0.5)
        check(self.alive(), "process alive after label/accent")

    # -- slot chrome: close button + drag splitter (touch-injected, no mouse)
    def _show_slot(self, tab: int, edge: str, kind: str) -> None:
        before = self._applied_count()
        if kind == "image":
            req = f"SET_TAB_IMAGE|{tab}|{edge}|auto|{b64(chr(10).join(self._pages(2)))}|{b64('chrome test')}"
        elif kind == "web":
            req = f"SET_TAB_WEB|{tab}|{edge}|auto|{b64(self._web_url())}|{b64('chrome test')}"
        else:
            xaml = '<TextBlock xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" Text="chrome test"/>'
            req = f"SET_TAB_SLOT|{tab}|{edge}|300|{b64(xaml)}"
        resp = cp_request(self.pipe, req).strip()
        check(resp.startswith("OK|"), f"show {kind} on {edge}: {resp}")
        wait_for(lambda: self._applied_count() > before, 5, f"{kind} {edge} applied")
        time.sleep(2.0 if kind == "web" else 0.8)  # layout + image decode / page load

    # -- web previews (SET_TAB_WEB), served from a local http server so no
    # network is needed and the page content is known pixel by pixel
    def _web_url(self, page: str = "web.html") -> str:
        if self.web is None:
            import functools
            import threading

            (self.fixtures / "web.html").write_text(WEB_FIXTURE_HTML, "utf-8")
            (self.fixtures / "keys.html").write_text(WEB_KEYS_HTML, "utf-8")
            (self.fixtures / "drag.html").write_text(WEB_CDP_HTML, "utf-8")
            handler = functools.partial(_QuietHandler, directory=str(self.fixtures))
            self.web = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
            threading.Thread(target=self.web.serve_forever, daemon=True).start()
        return f"http://127.0.0.1:{self.web.server_address[1]}/{page}"

    def t_tab_web_matrix(self):
        self.ensure_session()
        url = self._web_url()
        _, active = list_tabs(self.pipe)
        tabs = {"active": str(active)}
        tid = next((tok for ln in cp_request(self.pipe, "LIST_TABS").splitlines()[1:] for tok in ln.split("|") if tok.startswith("t_")), None)
        if tid:
            tabs["by_id"] = f"id={tid}"
        n = 0
        for (tab_kind, tab_sel), edge, size, cap, clear_via in itertools.product(
            tabs.items(), ["right", "bottom"], ["560", "auto"], [None, "web caption"], ["web", "image"]
        ):
            label = f"web tab={tab_kind} edge={edge} size={size} caption={cap is not None} clear={clear_via}"
            before = self.log_text().count("kind=web url=")
            req = f"SET_TAB_WEB|{tab_sel}|{edge}|{size}|{b64(url)}"
            if cap is not None:
                req += f"|{b64(cap)}"
            resp = cp_request(self.pipe, req).strip()
            check(resp.startswith("OK|") and f"edge={edge}" in resp and "kind=web" in resp, f"{label}: {resp}")
            wait_for(lambda: self.log_text().count("kind=web url=") > before, 5, f"{label} applied on UI thread")
            clr = cp_request(self.pipe, f"SET_TAB_{'WEB' if clear_via == 'web' else 'IMAGE'}|{tab_sel}|{edge}|0|clear").strip()
            check(clr.startswith("OK|") and "kind=clear" in clr, f"{label}: clear -> {clr}")
            check(self.alive(), f"{label}: process alive")
            n += 1
        print(f"  web matrix: {n} combinations")

    def t_tab_web_no_runtime(self):
        """On a PC without the WebView2 Runtime, only the web preview fails (ERR)
        and Ghostty keeps running. The missing runtime is forced with
        GHOSTTY_WEBVIEW2_RUNTIME=missing in a second, separate instance."""
        env = dict(os.environ, GHOSTTY_CONTROL_PLANE="1", KS_NO_ACTIVATE="1", GHOSTTY_WEBVIEW2_RUNTIME="missing",
                   GHOSTTY_INSTANCE_ID=os.environ.get("GHOSTTY_INSTANCE_ID", "smoke") + "-noruntime")
        proc = subprocess.Popen([str(self.exe)], env=env)
        try:
            def probe():
                try:
                    out = subprocess.run([self.deckpilot, "list", "--json"], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=10).stdout
                    return next((s["name"] for s in json.loads(out or "[]") if s.get("pid") == proc.pid and s.get("name")), None)
                except (subprocess.SubprocessError, json.JSONDecodeError):
                    return None
            session = wait_for(probe, 25, f"deckpilot to list no-runtime PID {proc.pid}", 0.5)
            pipe = rf"\\.\pipe\ghostty-winui3-{session}-{proc.pid}"
            for edge, size in itertools.product(["right", "bottom"], ["560", "auto"]):
                resp = cp_request(pipe, f"SET_TAB_WEB|0|{edge}|{size}|{b64(self._web_url())}").strip()
                check(resp.startswith("ERR|webview2_runtime_missing"), f"no runtime edge={edge} size={size}: {resp}")
            resp = cp_request(pipe, "SET_TAB_WEB|0|right|0|clear").strip()
            check(resp.startswith("OK|") and "kind=clear" in resp, f"no runtime: clear still works: {resp}")
            resp = cp_request(pipe, f"SET_TAB_IMAGE|0|right|560|{b64(self._pages(1)[0])}").strip()
            check(resp.startswith("OK|") and "kind=image" in resp, f"no runtime: image preview still works: {resp}")
            time.sleep(1.0)
            check(proc.poll() is None, "no runtime: Ghostty still running")
            resp = cp_request(pipe, "CAPABILITIES").strip()
            check(resp.startswith("OK|"), "no runtime: control plane still answers")
        finally:
            for h in top_windows_of(proc.pid):
                if class_name(h) == "GhosttyWindow":
                    user32.PostMessageW(h, WM_CLOSE, 0, 0)
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                proc.kill()

    def t_tab_web_errors(self):
        self.ensure_session()
        good = self._web_url()
        cases = [
            ("file scheme", b64("file:///C:/Windows/win.ini"), "ERR|url_scheme_not_allowed"),
            ("javascript scheme", b64("javascript:alert(1)"), "ERR|url_scheme_not_allowed"),
            ("data scheme", b64("data:text/html,hi"), "ERR|url_scheme_not_allowed"),
            ("ftp scheme", b64("ftp://example.com/"), "ERR|url_scheme_not_allowed"),
            ("relative", b64("web.html"), "ERR|url_scheme_not_allowed"),
            ("user info", b64("https://user@example.com/"), "ERR|invalid_url"),
            ("space", b64("https://example.com/a b"), "ERR|invalid_url"),
            ("quote", b64('https://example.com/"x'), "ERR|invalid_url"),
            ("no host", b64("https://"), "ERR|invalid_url"),
            ("non-ascii", b64("https://example.com/日本"), "ERR|invalid_url"),
            ("too long", b64("https://example.com/" + "a" * 5000), "ERR|url_too_large"),
            ("bad base64", "!!!", "ERR|invalid_base64"),
            ("empty", "", "ERR|empty_url"),
        ]
        for edge, (name, payload, want) in itertools.product(["right", "bottom"], cases):
            resp = cp_request(self.pipe, f"SET_TAB_WEB|0|{edge}|560|{payload}").strip()
            check(resp.startswith(want), f"web error {name} edge={edge}: {resp}")
        for name, req, want in [
            ("bad edge", f"SET_TAB_WEB|0|left|560|{b64(good)}", "ERR|invalid_edge"),
            ("bad size", f"SET_TAB_WEB|0|right|abc|{b64(good)}", "ERR|invalid_size"),
            ("missing tab", f"SET_TAB_WEB|99|right|560|{b64(good)}", "ERR|"),
            ("short usage", "SET_TAB_WEB|0|right", "ERR|usage: SET_TAB_WEB"),
            ("bad caption", f"SET_TAB_WEB|0|right|560|{b64(good)}|@@@@", "ERR|invalid_base64"),
        ]:
            resp = cp_request(self.pipe, req).strip()
            check(resp.startswith(want), f"web error {name}: {resp}")
        caps = cp_request(self.pipe, "CAPABILITIES")
        check("SET_TAB_WEB" in caps and "tab_web" in caps, "CAPABILITIES advertises SET_TAB_WEB")
        check(self.alive(), "process alive after web error matrix")

    # -- keyboard routing for web previews (FOCUS_TAB_WEB), in the background:
    # keys are posted to the UI thread's focus HWND, never SendInput.
    def _ui_focus_hwnd(self):
        class GUITHREADINFO(ctypes.Structure):
            _fields_ = [("cbSize", wt.DWORD), ("flags", wt.DWORD), ("hwndActive", wt.HWND), ("hwndFocus", wt.HWND),
                        ("hwndCapture", wt.HWND), ("hwndMenuOwner", wt.HWND), ("hwndMoveSize", wt.HWND),
                        ("hwndCaret", wt.HWND), ("rcCaret", wt.RECT)]
        gi = GUITHREADINFO(cbSize=ctypes.sizeof(GUITHREADINFO))
        user32.GetGUIThreadInfo(user32.GetWindowThreadProcessId(self.hwnd, None), ctypes.byref(gi))
        return gi.hwndFocus

    def _post_text(self, text: str) -> None:
        h = self._ui_focus_hwnd()
        for ch in text:
            user32.PostMessageW(h, 0x0102, ord(ch), 1)  # WM_CHAR
            time.sleep(0.04)

    def _post_key(self, vk: int, extended: bool = True) -> None:
        h = self._ui_focus_hwnd()
        lp = 1 | (0x1000000 if extended else 0)
        user32.PostMessageW(h, 0x0100, vk, lp)               # WM_KEYDOWN
        user32.PostMessageW(h, 0x0101, vk, lp | 0xC0000000)  # WM_KEYUP
        time.sleep(0.15)

    def _keys_box_value(self):
        uia, root = uia_root(self.hwnd)
        el = uia_find(uia, root, name="keys box")
        if not el:
            return None
        _, UIA = _uia()
        pat = el.GetCurrentPattern(10002)  # UIA_ValuePatternId
        return pat.QueryInterface(UIA.IUIAutomationValuePattern).CurrentValue if pat else None

    def t_tab_web_keys(self):
        """FOCUS_TAB_WEB moves the keyboard between a web preview and the
        terminal; text, arrows, Delete and Backspace reach the page only while
        it has focus; window activation (WM_SETFOCUS) returns the keyboard to
        the web preview that had it."""
        self.ensure_session()
        _, active = list_tabs(self.pipe)
        for e in ("right", "bottom"):
            cp_request(self.pipe, f"SET_TAB_IMAGE|{active}|{e}|0|clear")
        # Profile: the preset WEBVIEW2_USER_DATA_FOLDER is used, not overwritten.
        for edge in ("right", "bottom"):
            resp = cp_request(self.pipe, f"SET_TAB_WEB|{active}|{edge}|560|{b64(self._web_url('keys.html'))}").strip()
            check(resp.startswith("OK|") and "kind=web" in resp, f"{edge}: show keys page: {resp}")
            wait_for(lambda: self._keys_box_value() is not None, 15, f"{edge}: keys page loaded")
            # 1) keyboard to the web preview
            resp = cp_request(self.pipe, f"FOCUS_TAB_WEB|{active}|{edge}").strip()
            check(resp.startswith("OK|") and f"focus={edge}" in resp, f"{edge}: FOCUS_TAB_WEB -> {resp}")
            wait_for(lambda: class_name(self._ui_focus_hwnd()) == "Chrome_WidgetWin_0", 5, f"{edge}: WebView2 has the keyboard")
            mark = f"|{edge[0]}abc"
            self._post_text(mark)
            wait_for(lambda: (self._keys_box_value() or "").endswith(mark), 5, f"{edge}: text reached the page")
            self._post_key(0x25)  # Left
            self._post_key(0x25)
            self._post_text("X")
            wait_for(lambda: (self._keys_box_value() or "").endswith(f"|{edge[0]}aXbc"), 5, f"{edge}: arrows moved the caret")
            self._post_key(0x2E)  # Delete
            wait_for(lambda: (self._keys_box_value() or "").endswith(f"|{edge[0]}aXc"), 5, f"{edge}: Delete")
            self._post_key(0x08, extended=False)  # Backspace
            wait_for(lambda: (self._keys_box_value() or "").endswith(f"|{edge[0]}ac"), 5, f"{edge}: Backspace")
            check(True, f"{edge}: text, arrows, Delete, Backspace reached the page")
            # 2) window activation keeps the keyboard on the web preview
            user32.SendMessageW(self.hwnd, 0x0007, 0, 0)  # WM_SETFOCUS
            time.sleep(0.5)
            check(class_name(self._ui_focus_hwnd()) == "Chrome_WidgetWin_0", f"{edge}: WM_SETFOCUS kept the web preview focused")
            # 3) keyboard back to the terminal: page gets nothing more
            before = self._keys_box_value()
            resp = cp_request(self.pipe, f"FOCUS_TAB_WEB|{active}|terminal").strip()
            check(resp.startswith("OK|") and "focus=terminal" in resp, f"{edge}: FOCUS_TAB_WEB terminal -> {resp}")
            wait_for(lambda: class_name(self._ui_focus_hwnd()) != "Chrome_WidgetWin_0", 5, f"{edge}: terminal has the keyboard")
            self._post_text("zq")
            time.sleep(0.8)
            check(self._keys_box_value() == before, f"{edge}: page got no keys while the terminal had focus")
            user32.SendMessageW(self.hwnd, 0x0007, 0, 0)  # WM_SETFOCUS
            time.sleep(0.5)
            check(class_name(self._ui_focus_hwnd()) != "Chrome_WidgetWin_0", f"{edge}: WM_SETFOCUS kept the terminal focused")
            self._post_text("\b\b")  # tidy the prompt
            cp_request(self.pipe, f"SET_TAB_WEB|{active}|{edge}|0|clear")
        # Errors
        for req, want in [
            (f"FOCUS_TAB_WEB|{active}|left", "ERR|invalid_focus_target"),
            ("FOCUS_TAB_WEB|", "ERR|usage: FOCUS_TAB_WEB"),
            ("FOCUS_TAB_WEB|99999|right", "ERR|"),
        ]:
            resp = cp_request(self.pipe, req).strip()
            check(resp.startswith(want), f"{req} -> {resp}")
        log = self.log_text()
        check("webview2 user data folder left as is" in log, "preset WEBVIEW2_USER_DATA_FOLDER respected")
        check((self.webview_profile / "EBWebView").is_dir(), f"WebView2 profile created in {self.webview_profile}")
        check(self.alive(), "process alive after keyboard checks")

    def t_tab_web_interact(self):
        """The live page turns slides on click and scrolls, driven through UI
        Automation (Invoke / Scroll patterns) so the window never has to be on
        screen or receive real input."""
        self.ensure_session()
        _, active = list_tabs(self.pipe)
        for e in ("right", "bottom"):
            cp_request(self.pipe, f"SET_TAB_IMAGE|{active}|{e}|0|clear")
        for edge in ("right", "bottom"):
            self._show_slot(active, edge, "web")
            uia, root = uia_root(self.hwnd)
            # 1) Rendered: the page's slide button is in the accessibility tree.
            slide = wait_for(lambda: uia_find(uia, root, name="slide 1"), 15, f"{edge}: page loaded (slide 1)")
            check(True, f"{edge}: page rendered, slide 1 present")
            # 2) Page turning: clicking the slide goes to the next one.
            for n in (2, 3, 1):
                uia_invoke(slide)
                slide = wait_for(lambda n=n: uia_find(uia, root, name=f"slide {n}"), 6, f"{edge}: slide {n} after click")
                check(True, f"{edge}: click turned the page to slide {n}")
            # 3) Scroll: bring the end of the page into view; the slide at the
            # top moves up by the scrolled distance.
            before = uia_top(slide)
            end = wait_for(lambda: uia_find(uia, root, name="page end"), 6, f"{edge}: page end element")
            uia_scroll_into_view(end)
            after = wait_for(lambda: (t := uia_top(slide)) < before - 200 and t, 6, f"{edge}: page scrolled")
            check(True, f"{edge}: page scrolled (slide top {before} -> {after} px)")
            clr = cp_request(self.pipe, f"SET_TAB_WEB|{active}|{edge}|0|clear").strip()
            check(clr.startswith("OK|") and "kind=clear" in clr, f"{edge}: clear -> {clr}")
        check(self.alive(), "process alive after web interaction")

    def t_tab_web_cdp(self):
        import functools
        import socket
        import threading

        if not self.deckpilot:
            raise TestFailure("Deckpilot is required for CDP smoke; pass --deckpilot PATH")
        help_result = subprocess.run([self.deckpilot, "help"], capture_output=True, text=True,
                                     encoding="utf-8", errors="replace", timeout=10)
        if help_result.returncode != 0:
            raise TestFailure(f"Deckpilot help failed ({self.deckpilot}): {help_result.stderr.strip()}")
        if not any(line.split()[:1] == ["web"] for line in help_result.stdout.splitlines()):
            raise TestFailure(f"Deckpilot lacks the web command ({self.deckpilot}); pass --deckpilot PATH to a CDP-capable build")

        class OtherOriginServer(http.server.ThreadingHTTPServer):
            address_family = socket.AF_INET6

        other_page_loaded = threading.Event()

        class OtherOriginHandler(_QuietHandler):
            def do_GET(self):
                if self.path == "/ready":
                    other_page_loaded.set()
                    self.send_response(204)
                    self.end_headers()
                else:
                    super().do_GET()

        self.ensure_session()
        _, active = list_tabs(self.pipe)
        prefix = [self.deckpilot, "web", self.pipe, "--tab", str(active), "--edge", "right"]

        def web(*args):
            return subprocess.run([*prefix, *args], capture_output=True, text=True,
                                  encoding="utf-8", errors="replace", timeout=30)

        def show(url):
            response = cp_request(self.pipe, f"SET_TAB_WEB|{active}|right|auto|{b64(url)}").strip()
            check(response.startswith("OK|"), f"show CDP fixture: {response}")

        def shot(path, expected, seconds, description):
            last_observation = "no screenshot attempted"

            def matches():
                nonlocal last_observation
                output = web("shot", str(path))
                if output.returncode != 0:
                    last_observation = output.stderr.strip() or f"Deckpilot exited {output.returncode}"
                    if last_observation in {
                        "server: cdp_webview_not_found",
                        "server: cdp_webview_not_ready",
                        "server: cdp_origin_not_allowed",
                    }:
                        return False
                    raise TestFailure(f"CDP screenshot failed: {last_observation}")
                width = float(output.stdout.split()[0])
                samples = png_samples(path, width, [starts_at, ends_at])
                last_observation = f"sampled {samples}, expected {expected}"
                return samples == expected

            try:
                wait_for(matches, seconds, description)
            except TestFailure as err:
                if str(err).startswith("timed out"):
                    raise TestFailure(f"{err}; last observation: {last_observation}") from err
                raise

        starts_at, ends_at = (44, 44), (144, 104)
        shape, background = (255, 0, 187), (32, 40, 48)
        try:
            show(self._web_url("drag.html"))
            first = self.fixtures / "cdp-before.png"
            second = self.fixtures / "cdp-after.png"

            shot(first, [shape, background], 20, "CDP screenshot shows shape at its initial position")
            drag = web("drag", "44", "44", "144", "104", "--steps", "5")
            check(drag.returncode == 0, f"CDP drag: {drag.stderr.strip()}")

            shot(second, [background, shape], 10, "CDP screenshot shows shape after drag")
            denied = web("cdp", "Runtime.evaluate", "{}")
            check(denied.returncode != 0 and "cdp_method_not_allowed" in denied.stderr, "CDP method denied")
            (self.fixtures / "denied.html").write_text(
                '<!doctype html><script>fetch("/ready")</script>', "utf-8",
            )
            handler = functools.partial(OtherOriginHandler, directory=str(self.fixtures))
            with OtherOriginServer(("::1", 0), handler) as other_origin:
                threading.Thread(target=other_origin.serve_forever, daemon=True).start()
                try:
                    show(f"http://[::1]:{other_origin.server_address[1]}/denied.html")
                    check(other_page_loaded.wait(15), "denied origin page rendered")
                    denied = web("cdp", "Page.getLayoutMetrics", "{}")
                    check(denied.returncode != 0 and "cdp_origin_not_allowed" in denied.stderr, "CDP origin denied")
                finally:
                    other_origin.shutdown()
        finally:
            cp_request(self.pipe, f"SET_TAB_WEB|{active}|right|0|clear")

    def _grip(self, edge: str):
        return wait_for(lambda: find_grip(self.hwnd, edge), 4, f"{edge} splitter grip on screen")

    def t_slot_chrome_matrix(self):
        self.ensure_session()
        _, active = list_tabs(self.pipe)
        # Touch lands on whatever window is on top, so put the test window there
        # without activating it; it is restored to not-topmost afterwards.
        HWND_TOPMOST, HWND_NOTOPMOST = wt.HWND(-1), wt.HWND(-2)
        SWP = 0x0001 | 0x0002 | 0x0010 | 0x0040  # NOSIZE|NOMOVE|NOACTIVATE|SHOWWINDOW
        user32.ShowWindow(self.hwnd, 4)  # SW_SHOWNOACTIVATE
        user32.SetWindowPos(self.hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP)
        scale = user32.GetDpiForWindow(self.hwnd) / 96.0
        try:
            n = 0
            for edge, kind, action in itertools.product(["right", "bottom"], ["image", "xaml", "web"], ["close", "grow", "shrink"]):
                label = f"chrome edge={edge} kind={kind} action={action}"
                for e in ("right", "bottom"):
                    cp_request(self.pipe, f"SET_TAB_IMAGE|{active}|{e}|0|clear")
                time.sleep(0.3)
                self._show_slot(active, edge, kind)
                wr = window_rect(self.hwnd)
                if action == "close":
                    closes_before = self.log_text().count(f"closed by user edge={edge}")
                    # AutomationProperties.Name of the close button (tab_slot.zig closeButtonXaml);
                    # with a WebView2 in the slot UIA no longer exposes the glyph text itself.
                    r = wait_for(lambda: uia_find_by_name(self.hwnd, "Close preview"), 10, "close button via UIA")
                    touch_tap((r.left + r.right) // 2, (r.top + r.bottom) // 2)
                    wait_for(lambda: self.log_text().count(f"closed by user edge={edge}") > closes_before, 4, f"{label}: close logged")
                    time.sleep(0.4)
                    check(find_grip(self.hwnd, edge) is None, f"{label}: slot gone from screen")
                else:
                    g0 = self._grip(edge)
                    delta_dip = 120 if action == "grow" else -80
                    d = int(delta_dip * scale)
                    resized_before = self.log_text().count(f"user resized edge={edge}")
                    if edge == "right":
                        x0, y0 = wr.left + int(g0), (wr.top + wr.bottom) // 2
                        touch_drag(x0, y0, x0 - d, y0)
                    else:
                        x0, y0 = (wr.left + wr.right) // 2, wr.top + int(g0)
                        touch_drag(x0, y0, x0, y0 - d)
                    wait_for(lambda: self.log_text().count(f"user resized edge={edge}") > resized_before, 4, f"{label}: resize logged")
                    time.sleep(0.4)
                    g1 = self._grip(edge)
                    moved = g0 - g1
                    check_range(moved, d - 8 * scale, d + 8 * scale, f"{label}: splitter followed the drag ({g0:.0f}->{g1:.0f}px)")
                    # The next preview on this edge opens at the size the user picked.
                    self._show_slot(active, edge, kind)
                    g2 = self._grip(edge)
                    check_range(g2, g1 - 3, g1 + 3, f"{label}: next preview keeps the dragged size")
                check(self.alive(), f"{label}: process alive")
                n += 1
            print(f"  chrome matrix: {n} combinations")
        finally:
            user32.SetWindowPos(self.hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP)

    def t_capture_preview(self):
        """Leave a 3-page preview up for visual review (use --keep-open)."""
        self.ensure_session()
        resp = cp_request(self.pipe, f"SET_TAB_IMAGE|0|right|auto|{b64(chr(10).join(self._pages(3)))}|{b64('smoke 3 pages')}").strip()
        check(resp.startswith("OK|") and "pages=3" in resp, f"capture preview set: {resp}")

    # -- main
    def main(self) -> int:
        self.launch()
        try:
            self.run("phase1-lifecycle", self.t_lifecycle)
            self.run("test-02b-ime-overlay", self.t_ime_overlay)
            self.run("test-02c-drag-bar", self.t_drag_bar)
            self.run("test-03-window-ops", self.t_window_ops, foreground=True)
            self.run("phase2-session-detect", self.t_session_detect)
            self.run("phase2-send-show-roundtrip", self.t_send_show)
            self.run("phase3-ascii-input", self.t_ascii)
            self.run("phase3-input-tab-routing", self.t_tab_routing)
            self.run("tabslot-image-matrix", self.t_tab_image_matrix, attempts=1)
            self.run("tabslot-image-errors", self.t_tab_image_errors, attempts=1)
            self.run("tabslot-xaml", self.t_tab_slot_xaml, attempts=1)
            self.run("tabslot-label-accent", self.t_tab_label_accent, attempts=1)
            # The matrix immediately clears views that may still be starting.
            # Verify rendered pages before exercising that teardown path.
            self.run("tabslot-web-interact", self.t_tab_web_interact, attempts=1)
            self.run("tabslot-web-cdp", self.t_tab_web_cdp, attempts=1)
            self.run("tabslot-web-keys", self.t_tab_web_keys, attempts=1)
            self.run("tabslot-web-matrix", self.t_tab_web_matrix, attempts=1)
            self.run("tabslot-web-errors", self.t_tab_web_errors, attempts=1)
            self.run("tabslot-web-no-runtime", self.t_tab_web_no_runtime, attempts=1)
            self.run("tabslot-chrome-matrix", self.t_slot_chrome_matrix, attempts=1, foreground=True)
            self.run("tabslot-capture-preview", self.t_capture_preview, attempts=1)
        finally:
            if self.args.keep_open:
                print(f"  keeping Ghostty open (pid={self.proc.pid}, session={self.session})")
            else:
                self.stop()
                if self.web is not None:
                    self.web.shutdown()
            shutil.rmtree(self.fixtures, ignore_errors=True) if not self.args.keep_open else None
            if not self.args.keep_open and getattr(self, "webview_profile", None):
                time.sleep(1.0)  # let msedgewebview2 release the profile
                shutil.rmtree(self.webview_profile, ignore_errors=True)
        passed = sum(r["Status"] == "PASS" for r in self.results)
        failed = sum(r["Status"] == "FAIL" for r in self.results)
        skipped = sum(r["Status"] == "SKIP" for r in self.results)
        print("\n============================================")
        for r in self.results:
            print(f"  [{r['Status']}] {r['Name']} ({r['Time']}ms)" + (f"\n         {r['Error']}" if r["Error"] else ""))
        print(f"  {passed}/{len(self.results)} passed, {failed} failed, {skipped} skipped (foreground-only)")
        print("============================================")
        return failed


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--exe")
    ap.add_argument("--deckpilot", help="path to the Deckpilot executable (default: resolve from PATH)")
    ap.add_argument("--only", help="comma-separated test names or prefixes")
    ap.add_argument("--keep-open", action="store_true", help="leave Ghostty running for visual review")
    ap.add_argument("--foreground", action="store_true",
                    help="also run tests that put the window on screen (touch input, window moves)")
    return Suite(ap.parse_args()).main()


if __name__ == "__main__":
    sys.exit(main())
