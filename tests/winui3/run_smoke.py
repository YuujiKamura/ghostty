"""WinUI3 smoke suite without PowerShell.

Python port of the core of run-all-tests.ps1 (lifecycle, IME overlay, drag
bar, window ops, CP roundtrip, CP input, input tab routing) plus a generated
matrix for the tab-slot control-plane commands (SET_TAB_IMAGE / SET_TAB_SLOT /
SET_TAB_LABEL / SET_TAB_ACCENT).

Why it exists: run-all-tests.ps1 needs pwsh, and pwsh cannot start while the
AMSI provider (Defender) is wedged. This runner uses only the Python standard
library (ctypes) so the same checks still run in that state.

Usage: python tests/winui3/run_smoke.py [--exe PATH] [--only NAME,NAME]
                                        [--keep-open]
Exit code = number of failed tests.
"""

from __future__ import annotations

import argparse
import base64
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


# ------------------------------------------------------------------ fixtures

def write_png(path: Path, w: int, h: int, rgb: tuple[int, int, int]) -> None:
    row = b"\x00" + bytes(rgb) * w
    raw = row * h

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    path.write_bytes(png)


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
        self.deckpilot = shutil.which("deckpilot")
        self.fixtures = Path(tempfile.mkdtemp(prefix="ghostty-smoke-"))

    # -- harness
    def run(self, name: str, fn, attempts: int = 2) -> None:
        if self.only and name not in self.only and not any(name.startswith(o) for o in self.only):
            print(f"  SKIP: {name}")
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
                out = subprocess.run([self.deckpilot, "list", "--json"], capture_output=True, text=True, timeout=10).stdout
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
        print(f"=== Launching {exe} ===", flush=True)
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
        time.sleep(0.5)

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
            self.run("test-03-window-ops", self.t_window_ops)
            self.run("phase2-session-detect", self.t_session_detect)
            self.run("phase2-send-show-roundtrip", self.t_send_show)
            self.run("phase3-ascii-input", self.t_ascii)
            self.run("phase3-input-tab-routing", self.t_tab_routing)
            self.run("tabslot-image-matrix", self.t_tab_image_matrix, attempts=1)
            self.run("tabslot-image-errors", self.t_tab_image_errors, attempts=1)
            self.run("tabslot-xaml", self.t_tab_slot_xaml, attempts=1)
            self.run("tabslot-label-accent", self.t_tab_label_accent, attempts=1)
            self.run("tabslot-capture-preview", self.t_capture_preview, attempts=1)
        finally:
            if self.args.keep_open:
                print(f"  keeping Ghostty open (pid={self.proc.pid}, session={self.session})")
            else:
                self.stop()
            shutil.rmtree(self.fixtures, ignore_errors=True) if not self.args.keep_open else None
        passed = sum(r["Status"] == "PASS" for r in self.results)
        failed = sum(r["Status"] == "FAIL" for r in self.results)
        print("\n============================================")
        for r in self.results:
            print(f"  [{r['Status']}] {r['Name']} ({r['Time']}ms)" + (f"\n         {r['Error']}" if r["Error"] else ""))
        print(f"  {passed}/{len(self.results)} passed, {failed} failed")
        print("============================================")
        return failed


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--exe")
    ap.add_argument("--only", help="comma-separated test names or prefixes")
    ap.add_argument("--keep-open", action="store_true", help="leave Ghostty running for visual review")
    return Suite(ap.parse_args()).main()


if __name__ == "__main__":
    sys.exit(main())
