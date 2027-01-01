#!/usr/bin/env python3
"""ScreenTouch 服务端：接收手机 UDP 触摸帧，注入为 Linux 原生多点触摸屏（uinput）。

协议：UDP 每包一个 JSON（UTF-8）：
  {"t": 1234, "fingers": [{"id": 0, "x": 0.123, "y": 0.456, "down": true}, ...]}
x/y 为相对屏幕左上角的归一化坐标（0..1）。

用法：python3 screen_touch_server.py --width 2880 --height 1800 --port 5055
"""
import argparse
import base64
import json
import struct
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import sys

if sys.platform == "win32":
    import ctypes
    from ctypes import wintypes
else:
    from evdev import AbsInfo, ecodes as e, UInput

MAX_FINGERS = 10


if sys.platform == "win32":
    class POINTER_INFO(ctypes.Structure):
        _fields_ = [
            ("pointerType", wintypes.DWORD),
            ("pointerId", wintypes.DWORD),
            ("frameId", wintypes.DWORD),
            ("pointerFlags", wintypes.DWORD),
            ("sourceDevice", wintypes.HANDLE),
            ("hwndTarget", wintypes.HWND),
            ("ptPixelLocation", wintypes.POINT),
            ("ptHimetricLocation", wintypes.POINT),
            ("ptPixelLocationRaw", wintypes.POINT),
            ("ptHimetricLocationRaw", wintypes.POINT),
            ("dwTime", wintypes.DWORD),
            ("historyCount", wintypes.DWORD),
            ("InputData", wintypes.DWORD),
            ("dwKeyStates", wintypes.DWORD),
            ("PerformanceCount", ctypes.c_ulonglong),
            ("ButtonChangeType", ctypes.c_int),
        ]

    class POINTER_TOUCH_INFO(ctypes.Structure):
        _fields_ = [
            ("pointerInfo", POINTER_INFO),
            ("touchFlags", wintypes.UINT),
            ("touchMask", wintypes.UINT),
            ("rcContact", wintypes.RECT),
            ("rcContactRaw", wintypes.RECT),
            ("orientation", wintypes.UINT),
            ("pressure", wintypes.UINT),
        ]


class FingerSmoother:
    """服务端平滑：EMA 低通 + 跳点剔除，防止触摸坐标乱跳。"""

    def __init__(self, alpha=0.35, jump=0.18, max_hold=6):
        self.alpha = alpha
        self.jump = jump
        self.max_hold = max_hold
        self.state: dict[int, dict] = {}

    def update(self, fingers: list[dict]) -> list[dict]:
        out = []
        seen = set()
        for f in fingers:
            try:
                fid = int(f.get("id", 0))
                x = float(f.get("x", 0)); y = float(f.get("y", 0))
            except Exception:
                continue
            if not f.get("down", True):
                out.append(f)
                continue
            seen.add(fid)
            st = self.state.get(fid)
            if st is None:
                st = {"x": x, "y": y, "reject": 0}
                self.state[fid] = st
            else:
                dx = x - st["x"]; dy = y - st["y"]
                dist = (dx * dx + dy * dy) ** 0.5
                if dist > self.jump:
                    # 突变：拒绝这一帧，保持原位置（最多保持 max_hold 帧，之后强制跟随）
                    st["reject"] += 1
                    if st["reject"] < self.max_hold:
                        out.append({**f, "x": st["x"], "y": st["y"], "down": True})
                        continue
                    # 持续跳说明真的移动了，直接跳到新位置
                    st["x"], st["y"] = x, y
                    st["reject"] = 0
                else:
                    a = self.alpha
                    st["x"] += (x - st["x"]) * a
                    st["y"] += (y - st["y"]) * a
                    st["reject"] = 0
            out.append({**f, "x": st["x"], "y": st["y"], "down": True})
        for fid in list(self.state):
            if fid not in seen:
                self.state.pop(fid, None)
        return out


class WinTouchInjector:
    """Windows 原生触摸注入（InjectTouchInput），系统看到的是真触屏。"""

    PT_TOUCH = 0x00000002
    TOUCH_MASK = 0x1 | 0x2 | 0x4  # contactarea | orientation | pressure
    FLAG_INRANGE = 0x2
    FLAG_INCONTACT = 0x4
    FLAG_DOWN = 0x10000
    FLAG_UPDATE = 0x20000
    FLAG_UP = 0x40000
    FLAG_PRIMARY = 0x2000

    def __init__(self, width, height, name="ScreenTouch"):
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
        except Exception:
            pass
        self.width = int(width)
        self.height = int(height)
        self.user32 = ctypes.WinDLL("user32", use_last_error=True)
        self.active: dict[int, tuple[int, int]] = {}
        self.down_seen: set[int] = set()
        self.user32.InitializeTouchInjection.argtypes = [wintypes.UINT, wintypes.DWORD]
        self.user32.InitializeTouchInjection.restype = wintypes.BOOL
        self.user32.InjectTouchInput.argtypes = [wintypes.UINT, ctypes.POINTER(POINTER_TOUCH_INFO)]
        self.user32.InjectTouchInput.restype = wintypes.BOOL
        if not self.user32.InitializeTouchInjection(10, 3):  # TOUCH_FEEDBACK_NONE
            raise OSError(f"InitializeTouchInjection 失败 code={ctypes.get_last_error()}")

    def _make(self, pid: int, x: int, y: int, flags: int):
        ti = POINTER_TOUCH_INFO()
        ti.pointerInfo.pointerType = self.PT_TOUCH
        ti.pointerInfo.pointerId = pid
        ti.pointerInfo.pointerFlags = flags
        ti.pointerInfo.ptPixelLocation = wintypes.POINT(x, y)
        ti.touchFlags = 0
        ti.touchMask = self.TOUCH_MASK
        ti.rcContact = wintypes.RECT(max(0, x - 4), max(0, y - 4), min(self.width, x + 4), min(self.height, y + 4))
        ti.rcContactRaw = ti.rcContact
        ti.orientation = 90
        ti.pressure = 0x8000
        return ti

    def apply(self, fingers: list[dict]):
        batch = []
        new_active: dict[int, tuple[int, int]] = {}
        seen = set()
        for f in fingers:
            fid = int(f.get("id", 0))
            if not f.get("down", True):
                continue
            seen.add(fid)
            x = max(0, min(self.width - 1, int(round(float(f["x"]) * (self.width - 1)))))
            y = max(0, min(self.height - 1, int(round(float(f["y"]) * (self.height - 1)))))
            pid = fid + 1
            flags = self.FLAG_INRANGE | self.FLAG_INCONTACT | self.FLAG_UPDATE
            if fid not in self.down_seen:
                flags |= self.FLAG_DOWN
                if not self.down_seen:
                    flags |= self.FLAG_PRIMARY
                self.down_seen.add(fid)
            batch.append(self._make(pid, x, y, flags))
            new_active[fid] = (x, y)
        # 抬起
        for fid, (x, y) in self.active.items():
            if fid not in seen:
                batch.append(self._make(fid + 1, x, y, self.FLAG_UP))
        self.active = new_active
        self.down_seen &= seen
        if batch:
            arr = (POINTER_TOUCH_INFO * len(batch))(*batch)
            ok = self.user32.InjectTouchInput(len(batch), arr)
            if not ok:
                err = ctypes.get_last_error()
                if err != getattr(self, "_last_err", None):
                    self._last_err = err
                    print(f"[InjectTouchInput 失败 code={err}]", flush=True)

    def release_all(self):
        batch = [self._make(fid + 1, x, y, self.FLAG_UP) for fid, (x, y) in self.active.items()]
        self.active.clear()
        self.down_seen.clear()
        if batch:
            arr = (POINTER_TOUCH_INFO * len(batch))(*batch)
            self.user32.InjectTouchInput(len(batch), arr)


if sys.platform == "win32":
    class _MOUSEINPUT(ctypes.Structure):
        _fields_ = [
            ("dx", wintypes.LONG),
            ("dy", wintypes.LONG),
            ("mouseData", wintypes.DWORD),
            ("dwFlags", wintypes.DWORD),
            ("time", wintypes.DWORD),
            ("dwExtraInfo", ctypes.c_void_p),
        ]

    class _INPUTUNION(ctypes.Union):
        _fields_ = [("mi", _MOUSEINPUT)]

    class _INPUT(ctypes.Structure):
        _fields_ = [("type", wintypes.DWORD), ("u", _INPUTUNION)]


class WinMouseInjector:
    """Windows 绝对鼠标注入（SendInput），兼容性最好（所有桌面程序/游戏都认）。"""

    MOUSEEVENTF_MOVE = 0x0001
    MOUSEEVENTF_ABSOLUTE = 0x8000
    MOUSEEVENTF_LEFTDOWN = 0x0002
    MOUSEEVENTF_LEFTUP = 0x0004

    def __init__(self, width, height, name="ScreenTouch Mouse"):
        self.width = max(1, int(width))
        self.height = max(1, int(height))
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
        except Exception:
            pass
        self.user32 = ctypes.WinDLL("user32", use_last_error=True)
        self.user32.SendInput.argtypes = [wintypes.UINT, ctypes.POINTER(_INPUT), ctypes.c_int]
        self.user32.SendInput.restype = wintypes.UINT
        self.active: dict[int, tuple[int, int]] = {}
        self.down_seen: set[int] = set()
        self._dbg: dict[int, tuple[float, bool]] = {}
        self.dragging = False
        self.last_pos = (-1, -1)

    def _send(self, flags, dx=0, dy=0):
        inp = _INPUT()
        inp.type = 0  # INPUT_MOUSE
        inp.u.mi.dx = dx
        inp.u.mi.dy = dy
        inp.u.mi.mouseData = 0
        inp.u.mi.dwFlags = flags
        inp.u.mi.time = 0
        inp.u.mi.dwExtraInfo = None
        n = self.user32.SendInput(1, ctypes.byref(inp), ctypes.sizeof(_INPUT))
        if n != 1:
            err = ctypes.get_last_error()
            if err:
                print(f"[SendInput 失败 code={err}]", flush=True)

    def _abs(self, x, y):
        ax = int(round(x * 65535 / (self.width - 1))) if self.width > 1 else 0
        ay = int(round(y * 65535 / (self.height - 1))) if self.height > 1 else 0
        self._send(self.MOUSEEVENTF_MOVE | self.MOUSEEVENTF_ABSOLUTE, ax, ay)

    def apply(self, fingers: list[dict]):
        # 50ms 去抖：同一手指 50ms 内不允许反相切换，防止抬手/放手指重复刷
        now = time.time()
        debounced = []
        for f in fingers:
            fid = int(f.get("id", 0))
            want_down = bool(f.get("down", True))
            last_t, last_state = self._dbg.get(fid, (0.0, False))
            if fid in self._dbg and want_down != last_state and now - last_t < 0.05:
                want_down = last_state  # 保持原状态
            if fid not in self._dbg or want_down != last_state:
                self._dbg[fid] = (now, want_down)
            debounced.append({**f, "down": want_down})
        fingers = debounced
        seen = set()
        first = None
        for f in fingers:
            fid = int(f.get("id", 0))
            if not f.get("down", True):
                continue
            seen.add(fid)
            x = max(0, min(self.width - 1, int(round(float(f["x"]) * (self.width - 1)))))
            y = max(0, min(self.height - 1, int(round(float(f["y"]) * (self.height - 1)))))
            if first is None:
                first = (fid, x, y)
            self.active[fid] = (x, y)
            if fid not in self.down_seen:
                self.down_seen.add(fid)
        if first is not None:
            fid, x, y = first
            if (x, y) != self.last_pos:
                self._abs(x, y)
                self.last_pos = (x, y)
            if not self.dragging:
                self.dragging = True
                self._send(self.MOUSEEVENTF_LEFTDOWN)
        for fid in list(self.active):
            if fid not in seen:
                self.active.pop(fid, None)
                self.down_seen.discard(fid)
        if not self.active and self.dragging:
            self.dragging = False
            self._send(self.MOUSEEVENTF_LEFTUP)

    def release_all(self):
        self.active.clear()
        self.down_seen.clear()
        if self.dragging:
            self.dragging = False
            self._send(self.MOUSEEVENTF_LEFTUP)


class TouchInjector:
    def __init__(self, width, height, name="ScreenTouch Virtual Touchscreen"):
        self.width = width
        self.height = height
        caps = {
            e.EV_ABS: [
                (e.ABS_MT_SLOT, AbsInfo(0, 0, MAX_FINGERS - 1, 0, 0, 0)),
                (e.ABS_MT_TRACKING_ID, AbsInfo(0, 0, 65535, 0, 0, 0)),
                (e.ABS_MT_POSITION_X, AbsInfo(0, 0, width - 1, 0, 0, 0)),
                (e.ABS_MT_POSITION_Y, AbsInfo(0, 0, height - 1, 0, 0, 0)),
                (e.ABS_MT_PRESSURE, AbsInfo(0, 0, 255, 0, 0, 0)),
                (e.ABS_MT_TOUCH_MAJOR, AbsInfo(0, 0, 100, 0, 0, 0)),
                (e.ABS_X, AbsInfo(0, 0, width - 1, 0, 0, 0)),
                (e.ABS_Y, AbsInfo(0, 0, height - 1, 0, 0, 0)),
            ],
            e.EV_KEY: [e.BTN_TOUCH, e.BTN_TOOL_FINGER],
        }
        self.dev = UInput(
            caps,
            name=name,
            input_props=[e.INPUT_PROP_DIRECT],
            vendor=0x1234,
            product=0x5678,
            version=1,
        )
        self.active: dict[int, int] = {}  # finger id -> slot
        self._dbg: dict[int, tuple[float, bool]] = {}
        self.next_slot = 0
        self.down_seen: set[int] = set()

    def _pick_slot(self, fid: int) -> int:
        if fid in self.active:
            return self.active[fid]
        used = set(self.active.values())
        for s in range(MAX_FINGERS):
            if s not in used:
                self.active[fid] = s
                return s
        # 满了，挤掉 slot 最大那个
        old = max(self.active, key=lambda k: self.active[k])
        slot = self.active.pop(old)
        self.down_seen.discard(old)
        self.dev.write(e.EV_ABS, e.ABS_MT_SLOT, slot)
        self.dev.write(e.EV_ABS, e.ABS_MT_TRACKING_ID, -1)
        self.active[fid] = slot
        return slot

    def _release_finger(self, fid: int):
        slot = self.active.pop(fid, None)
        if slot is None:
            return
        self.dev.write(e.EV_ABS, e.ABS_MT_SLOT, slot)
        self.dev.write(e.EV_ABS, e.ABS_MT_TRACKING_ID, -1)

    def apply(self, fingers: list[dict]):
        # 50ms 去抖：同一手指 50ms 内不允许反相切换，防止抬手/放手指重复刷
        now = time.time()
        debounced = []
        for f in fingers:
            fid = int(f.get("id", 0))
            want_down = bool(f.get("down", True))
            last_t, last_state = self._dbg.get(fid, (0.0, False))
            if fid in self._dbg and want_down != last_state and now - last_t < 0.05:
                want_down = last_state  # 保持原状态
            if fid not in self._dbg or want_down != last_state:
                self._dbg[fid] = (now, want_down)
            debounced.append({**f, "down": want_down})
        fingers = debounced
        seen = set()
        for f in fingers:
            fid = int(f.get("id", 0))
            seen.add(fid)
            if not f.get("down", True):
                continue
            slot = self._pick_slot(fid)
            x = max(0, min(self.width - 1, int(round(float(f["x"]) * (self.width - 1)))))
            y = max(0, min(self.height - 1, int(round(float(f["y"]) * (self.height - 1)))))
            self.dev.write(e.EV_ABS, e.ABS_MT_SLOT, slot)
            if fid not in self.down_seen:
                self.dev.write(e.EV_ABS, e.ABS_MT_TRACKING_ID, fid + 1)
                self.down_seen.add(fid)
            self.dev.write(e.EV_ABS, e.ABS_MT_POSITION_X, x)
            self.dev.write(e.EV_ABS, e.ABS_MT_POSITION_Y, y)
            self.dev.write(e.EV_ABS, e.ABS_MT_PRESSURE, 128)
            self.dev.write(e.EV_ABS, e.ABS_MT_TOUCH_MAJOR, 20)
        # 抬起消失的手指
        for fid in list(self.active):
            if fid not in seen:
                self._release_finger(fid)
                self.down_seen.discard(fid)
        # 释放按下状态残留
        self.down_seen &= seen
        if self.active:
            first = next(iter(self.active.values()))
            self.dev.write(e.EV_KEY, e.BTN_TOUCH, 1)
            self.dev.write(e.EV_KEY, e.BTN_TOOL_FINGER, 1)
            # 同步一个有效的主坐标，部分合成器需要
            self.dev.write(e.EV_ABS, e.ABS_X, 0)
            self.dev.write(e.EV_ABS, e.ABS_Y, 0)
        else:
            self.dev.write(e.EV_KEY, e.BTN_TOUCH, 0)
            self.dev.write(e.EV_KEY, e.BTN_TOOL_FINGER, 0)
        self.dev.syn()

    def release_all(self):
        for fid in list(self.active):
            self._release_finger(fid)
        self.down_seen.clear()
        self.dev.write(e.EV_KEY, e.BTN_TOUCH, 0)
        self.dev.syn()


def local_ips():
    """返回本机常见的局域网 IPv4 地址列表。"""
    ips = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ips.append(s.getsockname()[0])
        s.close()
    except Exception:
        pass
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if ip and not ip.startswith("127.") and ip not in ips:
                ips.append(ip)
    except Exception:
        pass
    return ips


def print_banner(port, width, height):
    ips = local_ips()
    line = "=" * 46
    print(line)
    print("  ScreenTouch Server  (手机 = 摄像头+LiDAR，电脑 = 触屏)")
    print(line)
    if ips:
        print("  本机 IP（手机「设置」里填这个）:")
        for ip in ips:
            print(f"      {ip}")
            print(f"      端口 {port}   （IP + 端口 = {ip}:{port}）")
    else:
        print("  没拿到本机 IP，先在命令行运行 ipconfig / ip addr 看一下")
    print(f"  屏幕分辨率: {width} x {height}")
    print(f"  监听: 0.0.0.0:{port} (UDP)")
    print(line)
    print("  用法: 手机点「标定屏幕」→ 依次点屏幕四角 → 手指碰到屏幕就触发触摸")
    print("  按 Ctrl+C 退出")
    print(line, flush=True)


# ============ 点云建模 + 电脑端选屏幕 ============
CLOUD_LOCK = threading.Lock()
CLOUD = {"pts": []}          # 最新点云 [[x,y,z,r,g,b], ...]
CLOUD_CHUNKS = {}            # 帧 id -> {seq: bytes}
PREVIEW = {"jpeg": b"", "w": 0, "h": 0, "ts": 0}
PREVIEW_CHUNKS = {}
DEPTH = {"arr": None, "gw": 0, "gh": 0, "dw": 0, "dh": 0,
         "fx": 0.0, "fy": 0.0, "cx": 0.0, "cy": 0.0, "ts": 0.0,
         "flipX": True, "flipY": True}
DEPTH_CHUNKS = {}
MIRROR = {"x": True}   # 前置画面整体水平镜像（点云几何和贴图一起镜像，坐标系统一用镜像后的）
SCREEN = {"origin": None, "u": None, "v": None, "n": None, "uu": 1.0, "vv": 1.0,
          "camSide": 1.0, "zoom": 1.0, "selected": False}
STATE = {"enter": 0.005, "zone": 0.02, "inj": None, "last_print": 0.0, "flipX": False, "flipY": True, "remote": False}
AI_STATUS = {"json": {}}
TRACKS = {}
NEXT_ID = [100]
DENOISE = {"prev": None, "w": 0, "h": 0}


def _cross(a, b):
    return (a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0])


def _dot(a, b):
    return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]


def _sub(a, b):
    return (a[0]-b[0], a[1]-b[1], a[2]-b[2])


def _norm(a):
    l = (a[0]*a[0]+a[1]*a[1]+a[2]*a[2]) ** 0.5
    return (a[0]/l, a[1]/l, a[2]/l) if l > 1e-9 else (0.0, 0.0, 0.0)


def depth_unproject(d, nx, ny):
    W, H = DEPTH["dw"], DEPTH["dh"]
    fx, fy, cx, cy = DEPTH["fx"], DEPTH["fy"], DEPTH["cx"], DEPTH["cy"]
    if fx <= 1 or fy <= 1 or W <= 0:
        return None
    px = nx * W
    py = ny * H
    x = (px - cx) / fx * d
    if MIRROR["x"]:
        x = -x
    return (x, (py - cy) / fy * d, d)


def depth_sample(nx, ny):
    """在降采样深度网格上取 3x3 有效中位数，返回 (d, 是否有值)。"""
    arr = DEPTH["arr"]
    gw, gh = DEPTH["gw"], DEPTH["gh"]
    if arr is None or gw <= 1:
        return None
    cx = min(gw - 1, max(0, int(nx * gw)))
    cy = min(gh - 1, max(0, int(ny * gh)))
    vals = []
    for dy in (-1, 0, 1):
        for dx in (-1, 0, 1):
            x, y = cx + dx, cy + dy
            if 0 <= x < gw and 0 <= y < gh:
                v = arr[y * gw + x]
                if v > 0.05:
                    vals.append(v)
    if not vals:
        return None
    vals.sort()
    return vals[len(vals) // 2]
PEER = {"addr": None}
VIEWER_HTML = r"""<!doctype html><html><head><meta charset="utf-8"><title>ScreenTouch 点云选屏幕</title>
<style>body{margin:0;background:#111;color:#ddd;font:13px sans-serif;overflow:hidden}
#c{display:block;width:100vw;height:100vh;cursor:grab}
#hud{position:fixed;left:10px;top:10px;background:#000b;padding:10px 14px;border-radius:8px;line-height:1.7;max-width:360px;z-index:5}
#hud b{font-size:14px} button{font-size:13px;padding:6px 12px;margin:2px 4px 2px 0;border-radius:6px;border:0;background:#2a7;color:#fff;cursor:pointer}
button:disabled{background:#555} input[type=range]{width:150px;vertical-align:middle}
.row{margin-top:4px} #st{color:#ff0}</style></head><body>
<canvas id="c"></canvas>
<div id="hud">
<b>点云 + 贴图选屏幕</b><br>
1. 拖动旋转 · 滚轮缩放 · <b>WASD 移动摄像机</b><br>
2. 依次点屏幕点云上的 <span style="color:#ff0">3 个点</span> 确定屏幕平面<br>
3. 出现长方形后：拖内部移动，<b>Shift+拖动 / Q E 前后移动</b>，<b>Z X 平面内旋转</b>，<b>方向键 ← → 水平旋转 / ↑ ↓ X轴俯仰（按住 Ctrl 微调）</b>，拖黄色角缩放（比例锁定电脑屏幕）<br>
<div class="row">起点 <input id="enter" type="range" min="0" max="50" step="1" value="5"><span id="enterv">5</span> mm
厚度 <input id="zone" type="range" min="2" max="200" step="1" value="20"><span id="zonev">20</span> mm</div>
<div class="row"><button id="reset">重选平面</button><button id="ok" disabled>确认屏幕（厚度=检测厚度）</button><button id="mirror">画面镜像：开</button></div>
<div class="row">AI：<button id="aiStart">开始采集</button><button id="aiTrain">训练</button><button id="aiInfer" disabled>AI推理：关</button></div>
<div class="row" id="aiHint">选好屏幕后点「开始采集」，按提示把手指放到屏幕目标位置再按空格确认</div>
<div class="row" id="aiSt"></div>
<div class="row" id="st">等手机发数据（前置模式）…</div>
</div>
<script>
let pts=[],texCanvas=null,texReady=false;
let yaw=0.5,pitch=-0.35,dist=1.0,center=[0,0,0],fitted=false;
let planePts=[];        // 3 clicked points
let rect=null;          // {C:[x,y,z], U:[..], V:[..], N:[..], hw:0.3, hh:0.3, ratio:1.6}
let drag=null;
let cloudTs=0;
const cv=document.getElementById('c'),ctx=cv.getContext('2d');
const imgEl=new Image();
const texCv=document.createElement('canvas'),texCtx=texCv.getContext('2d',{willReadFrequently:true});
let texW=0,texH=0;
function resize(){cv.width=innerWidth;cv.height=innerHeight;}
addEventListener('resize',resize);resize();
const V={
 add:(a,b)=>[a[0]+b[0],a[1]+b[1],a[2]+b[2]], sub:(a,b)=>[a[0]-b[0],a[1]-b[1],a[2]-b[2]],
 mul:(a,s)=>[a[0]*s,a[1]*s,a[2]*s], dot:(a,b)=>a[0]*b[0]+a[1]*b[1]+a[2]*b[2],
 cross:(a,b)=>[a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]],
 len:a=>Math.hypot(a[0],a[1],a[2]), norm:a=>{const l=V.len(a);return l>1e-9?[a[0]/l,a[1]/l,a[2]/l]:[0,0,0];}
};
function rot(p){const x=p[0]-center[0],y=p[1]-center[1],z=p[2]-center[2];
 const cy=Math.cos(yaw),sy=Math.sin(yaw),cp=Math.cos(pitch),sp=Math.sin(pitch);
 const x1=cy*x+sy*z, z1=-sy*x+cy*z; const y1=cp*y-sp*z1, z2=sp*y+cp*z1;
 return [x1,y1,z2];}
function invRot(v){const cy=Math.cos(yaw),sy=Math.sin(yaw),cp=Math.cos(pitch),sp=Math.sin(pitch);
 let x1=v[0],y1=v[1],z2=v[2];
 const y=cp*y1+sp*z2, z1=-sp*y1+cp*z2;
 const x=cy*x1-sy*z1, z=sy*x1+cy*z1;
 return [x,y,z];}
const keys={};
addEventListener('keydown',e=>{const k=e.key.toLowerCase();keys['control']=e.ctrlKey;if('wasdqezx'.includes(k)||k.startsWith('arrow')){keys[k]=true;e.preventDefault();}});
addEventListener('keyup',e=>{const k=e.key.toLowerCase();keys['control']=e.ctrlKey;if('wasdqezx'.includes(k)||k.startsWith('arrow')){keys[k]=false;}});
function moveCamera(){
 const step=Math.max(0.004,dist*0.018);
 if(keys['w']){const d=invRot([0,0,step]);center=[center[0]+d[0],center[1]+d[1],center[2]+d[2]];}
 if(keys['s']){const d=invRot([0,0,-step]);center=[center[0]+d[0],center[1]+d[1],center[2]+d[2]];}
 if(keys['a']){const d=invRot([-step,0,0]);center=[center[0]+d[0],center[1]+d[1],center[2]+d[2]];}
 if(keys['d']){const d=invRot([step,0,0]);center=[center[0]+d[0],center[1]+d[1],center[2]+d[2]];}
 if(rect){
  const nstep=Math.max(0.005,rect.hw*0.02)*(keys['control']?0.2:1);
  let N=rect.N; if(V.dot(N,V.mul(rect.C,-1))<0)N=V.mul(N,-1);
  if(keys['q']||keys['e']){
   const dir=(keys['q']?1:-1)*nstep;
   rect.C=V.add(rect.C,V.mul(N,dir));
   center=[rect.C[0],rect.C[1],rect.C[2]];
  }
  if(keys['z']||keys['x']){
   const fine=keys['control']?0.18:1;
   const a=(keys['z']?1:-1)*0.02*fine;
   const ca=Math.cos(a),sa=Math.sin(a);
   const U=rect.U,Vv=rect.V;
   rect.U=V.norm(V.add(V.mul(U,ca),V.mul(Vv,sa)));
   rect.V=V.norm(V.add(V.mul(U,-sa),V.mul(Vv,ca)));
  }
  if(keys['arrowleft']||keys['arrowright']||keys['arrowup']||keys['arrowdown']){
   const rotAxis=(v,axis,a)=>{const ca=Math.cos(a),sa=Math.sin(a);
    const k=V.norm(axis);
    return V.add(V.add(V.mul(v,ca),V.mul(V.cross(k,v),sa)),V.mul(k,V.dot(k,v)*(1-ca)));};
   const fine=keys['control']?0.18:1;
   let a=0;
   if(keys['arrowleft'])a+=0.025*fine; if(keys['arrowright'])a-=0.025*fine;
   if(a!==0){const ax=[0,1,0];
    rect.U=V.norm(rotAxis(rect.U,ax,a)); rect.V=V.norm(rotAxis(rect.V,ax,a)); rect.N=V.norm(V.cross(rect.U,rect.V));}
   let b=0;
   if(keys['arrowup'])b+=0.025*fine; if(keys['arrowdown'])b-=0.025*fine;
   if(b!==0){const ax=[1,0,0];
    rect.U=V.norm(rotAxis(rect.U,ax,b)); rect.V=V.norm(rotAxis(rect.V,ax,b)); rect.N=V.norm(V.cross(rect.U,rect.V));}
  }
 }
}
function project(p){const r=rot(p);const d=dist+r[2]; // 相机在 (0,0,-dist) 朝 +z
 if(d<=0.03)return null; const f=Math.min(innerWidth,innerHeight)*0.85;
 return [innerWidth/2+f*r[0]/d, innerHeight/2-f*r[1]/d, d];}
function fitCloud(){if(!pts.length)return;let cx=0,cy=0,cz=0;for(const p of pts){cx+=p[0];cy+=p[1];cz+=p[2];}
 cx/=pts.length;cy/=pts.length;cz/=pts.length;center=[cx,cy,cz];let m=0;for(const p of pts){const d=Math.hypot(p[0]-cx,p[1]-cy,p[2]-cz);if(d>m)m=d;}
 dist=m*1.8+0.15;fitted=true;}
function fitTexture(){if(!imgEl.complete||!imgEl.naturalWidth)return;const w=imgEl.naturalWidth,h=imgEl.naturalHeight;
 if(texReady&&w===texW&&h===texH&&imgEl._done===true){/*每次仍更新画面*/}
 texW=w;texH=h;texCv.width=w;texCv.height=h;texCtx.drawImage(imgEl,0,0);
 texPixels=texCtx.getImageData(0,0,w,h).data;texReady=true;rebuildColors();}
let mirrorTex=true, texPixels=null, cols=[];
function textureColor(u,v){if(mirrorTex)u=1-u;if(!texReady||!texPixels)return null;const x=Math.max(0,Math.min(texW-1,Math.floor(u*texW)));
 const y=Math.max(0,Math.min(texH-1,Math.floor(v*texH)));const i=(y*texW+x)*4;const d=texPixels;
 return [Math.min(255,d[i]*1.35+25),Math.min(255,d[i+1]*1.35+25),Math.min(255,d[i+2]*1.35+25)];}
function rebuildColors(){cols=new Array(pts.length);for(let i=0;i<pts.length;i++){const p=pts[i];cols[i]=textureColor(p[3],p[4])||[120,180,220];}}
function refreshImg(){const im=new Image();im.onload=()=>{imgEl.src=im.src;};im.src='/preview.jpg?t='+Date.now();}
let grid=null, gw=0, gh=0;
function rebuildPts(){pts=[];if(!grid)return;for(const c of grid){if(c)pts.push(c);}rebuildColors();}
function loadCloud(){fetch('/cloud').then(r=>r.json()).then(d=>{
 if(d.cells&&d.cells.length){grid=d.cells;gw=d.gw;gh=d.gh;rebuildPts();cloudTs=Date.now();
  if(!fitted)fitCloud();window.screenRatio=d.ratio||window.screenRatio||1.6;}
}).catch(()=>{});
 document.getElementById('st').textContent=pts.length?('面建模 '+pts.length+' 点 · 贴图'+(texReady?'已加载':'加载中')):'等手机发数据（前置模式）…';}
setInterval(loadCloud,1000);setInterval(refreshImg,900);setInterval(fitTexture,600);refreshImg();loadCloud();

function draw(){
 moveCamera();
 const W=innerWidth,H=innerHeight;ctx.fillStyle='#111';ctx.fillRect(0,0,W,H);
 const f=Math.min(W,H)*0.85;
 // 点云 + 贴图着色：按颜色分桶批量画路径，避免上万个 fillStyle 切换
 if(pts.length){
  const buckets=new Map();
  for(let i=0;i<pts.length;i++){
   const p=pts[i];const r=rot(p);const d=dist+r[2];if(d<=0.03)continue;
   const sx=W/2+f*r[0]/d, sy=H/2-f*r[1]/d;
   if(sx<-10||sx>W+10||sy<-10||sy>H+10)continue;
   const col=cols[i]||[120,180,220];
   const key=((col[0]>>4)<<8)|((col[1]>>4)<<4)|(col[2]>>4);
   let b=buckets.get(key);
   if(!b){b={c:col,a:[]};buckets.set(key,b);}
   const s=Math.max(2,Math.min(5,4.5*0.5/d));
   b.a.push(sx,sy,s);
  }
  for(const b of buckets.values()){
   ctx.fillStyle='rgb('+b.c[0]+','+b.c[1]+','+b.c[2]+')';
   ctx.beginPath();
   const a=b.a;
   for(let j=0;j<a.length;j+=3){ctx.rect(a[j]-a[j+2]/2,a[j+1]-a[j+2]/2,a[j+2],a[j+2]);}
   ctx.fill();
  }
 }
 // 已点的平面点
 for(const p of planePts){const q=project(p);if(!q)continue;ctx.beginPath();ctx.arc(q[0],q[1],6,0,7);ctx.fillStyle='#0f0';ctx.fill();}
 // 长方形 + 厚度
 if(rect){
  const C=rect.C,U=rect.U,Vv=rect.V,hw=rect.hw,hh=rect.hh;
  const c=[V.add(C,V.add(V.mul(U,-hw),V.mul(Vv,-hh))),V.add(C,V.add(V.mul(U,hw),V.mul(Vv,-hh))),
           V.add(C,V.add(V.mul(U,hw),V.mul(Vv,hh))),V.add(C,V.add(V.mul(U,-hw),V.mul(Vv,hh)))];
  const pr=c.map(project);
  // 厚度方向：朝向相机的法线
  let N=rect.N;if(V.dot(N,V.mul(C,-1))<0)N=V.mul(N,-1);
  const zmm=parseFloat(document.getElementById('zone').value)/1000;
  const c2=c.map(p=>V.add(p,V.mul(N,zmm)));
  const pr2=c2.map(project);
  if(pr2.every(Boolean)){ctx.strokeStyle='rgba(0,220,255,.5)';ctx.lineWidth=1;
   for(let i=0;i<4;i++){ctx.beginPath();ctx.moveTo(pr[i][0],pr[i][1]);ctx.lineTo(pr2[i][0],pr2[i][1]);ctx.stroke();}
   ctx.beginPath();for(let i=0;i<4;i++){const q=pr2[i];i?ctx.lineTo(q[0],q[1]):ctx.moveTo(q[0],q[1]);}ctx.closePath();ctx.stroke();}
  if(pr.every(Boolean)){ctx.strokeStyle='#0ff';ctx.lineWidth=2;
   ctx.beginPath();for(let i=0;i<4;i++){const q=pr[i];i?ctx.lineTo(q[0],q[1]):ctx.moveTo(q[0],q[1]);}ctx.closePath();ctx.stroke();
   for(let i=0;i<4;i++){ctx.beginPath();ctx.arc(pr[i][0],pr[i][1],7,0,7);ctx.fillStyle='#ff0';ctx.fill();}}
 }
 requestAnimationFrame(draw);}
requestAnimationFrame(draw);

function clickHit(e){
 // 返回最近的点云点（屏幕空间 18px 内）
 let best=null,bd=18;
 for(const p of pts){const q=project(p);if(!q)continue;const d=Math.hypot(q[0]-e.clientX,q[1]-e.clientY);if(d<bd){bd=d;best=p;}}
 return best?[best[0],best[1],best[2]]:null;
}
function nearCorner(e){if(!rect)return -1;const C=rect.C,U=rect.U,Vv=rect.V,hw=rect.hw,hh=rect.hh;
 for(let i=0;i<4;i++){const sx=(i==0||i==3)?-1:1, sy=(i<2)?-1:1;
  const p=V.add(C,V.add(V.mul(U,sx*hw),V.mul(Vv,sy*hh)));const q=project(p);if(q&&Math.hypot(q[0]-e.clientX,q[1]-e.clientY)<20)return i;}
 return -1;}
function inRect(e){const pr=rectCorners();if(!pr.every(Boolean))return false;
 let inside=false;for(let i=0,j=3;i<4;j=i++){const xi=pr[i][0],yi=pr[i][1],xj=pr[j][0],yj=pr[j][1];
  if(((yi>e.clientY)!=(yj>e.clientY))&&(e.clientX<(xj-xi)*(e.clientY-yi)/(yj-yi)+xi))inside=!inside;}return inside;}
function rectCorners(){const C=rect.C,U=rect.U,Vv=rect.V,hw=rect.hw,hh=rect.hh;
 return [V.add(C,V.add(V.mul(U,-hw),V.mul(Vv,-hh))),V.add(C,V.add(V.mul(U,hw),V.mul(Vv,-hh))),
         V.add(C,V.add(V.mul(U,hw),V.mul(Vv,hh))),V.add(C,V.add(V.mul(U,-hw),V.mul(Vv,hh)))].map(project);}
let lastX=0,lastY=0,downMoved=0;
cv.onmousedown=e=>{lastX=e.clientX;lastY=e.clientY;downMoved=0;drag=null;
 if(rect){const ci=nearCorner(e);if(ci>=0){drag={mode:'size',ci:ci,hw:rect.hw};return;}
  if(inRect(e)){drag={mode:'move'};return;}}
 drag={mode:'orbit'};};
addEventListener('mouseup',()=>{drag=null;});
cv.onmousemove=e=>{if(!drag)return;const dx=e.clientX-lastX,dy=e.clientY-lastY;lastX=e.clientX;lastY=e.clientY;downMoved+=Math.abs(dx)+Math.abs(dy);
 if(drag.mode==='orbit'){yaw+=dx*0.008;pitch=Math.max(-1.5,Math.min(1.5,pitch+dy*0.008));}
 else if(drag.mode==='move'&&rect&&e.shiftKey){
  // Shift+拖动：沿屏幕法线前后移动选区
  const C=rect.C;
  let N=rect.N; if(V.dot(N,V.mul(C,-1))<0)N=V.mul(N,-1);
  rect.C=V.add(C,V.mul(N,-dy*Math.max(0.0008,rect.hw*0.004)));
  center=[rect.C[0],rect.C[1],rect.C[2]];
 } else if(drag.mode==='move'&&rect){
  // 屏幕像素位移映射到屏幕平面 U/V 方向
  const C=rect.C,step=Math.max(0.02,rect.hw*0.2);
  const q0=project(C),qu=project(V.add(C,V.mul(rect.U,step))),qv=project(V.add(C,V.mul(rect.V,step)));
  if(q0&&qu&&qv){const a=[qu[0]-q0[0],qu[1]-q0[1]],b=[qv[0]-q0[0],qv[1]-q0[1]];
   const det=a[0]*b[1]-a[1]*b[0];if(Math.abs(det)>1e-6){
    const du=(dx*b[1]-dy*b[0])/det*step, dv=(a[0]*dy-a[1]*dx)/det*step;
    rect.C=V.add(C,V.add(V.mul(rect.U,du),V.mul(rect.V,dv)));
    center=[rect.C[0],rect.C[1],rect.C[2]];}}
 } else if(drag.mode==='size'&&rect){
  // 拖动的那个角直接跟鼠标：在屏幕空间对 hw 做牛顿迭代，让角点投影贴住鼠标
  const ci=drag.ci, sx=(ci===0||ci===3)?-1:1, sy=(ci<2)?-1:1;
  const cornerAt=h=>{const p=V.add(rect.C,V.add(V.mul(rect.U,sx*h),V.mul(rect.V,sy*h/rect.ratio)));return project(p);};
  let h=rect.hw;
  for(let it=0;it<4;it++){
   const q=cornerAt(h); if(!q)break;
   const eps=Math.max(0.005,h*0.01);
   const q2=cornerAt(h+eps); if(!q2)break;
   const fx=q[0]-e.clientX, fy=q[1]-e.clientY;
   const dfx=(q2[0]-q[0])/eps, dfy=(q2[1]-q[1])/eps;
   const den=dfx*dfx+dfy*dfy;
   if(den<1e-6)break;
   let dh=-(fx*dfx+fy*dfy)/den;
   if(dh>h*0.5)dh=h*0.5; if(dh<-h*0.5)dh=-h*0.5;
   h+=dh;
   if(Math.hypot(fx,fy)<1.5)break;
  }
  h=Math.max(0.02,Math.min(4,h));
  rect.hw=h; rect.hh=h/rect.ratio;
 }
};
cv.onwheel=e=>{e.preventDefault();if(rect&&(e.ctrlKey||e.shiftKey)){let nhw=rect.hw*(e.deltaY>0?1.06:0.94);rect.hw=Math.max(0.02,Math.min(3,nhw));rect.hh=rect.hw/rect.ratio;return;}
 dist*=e.deltaY>0?1.12:0.89;if(dist<0.08)dist=0.08;if(dist>20)dist=20;};
cv.onclick=e=>{if(downMoved>6)return;
 if(rect)return;
 const p=clickHit(e);if(!p)return;
 planePts.push(p);
 if(planePts.length===3)buildRect();
};
function buildRect(){
 // 旋转中心优化：先把视角中心移到所点平面点附近
 const g0=planePts[0];
 center=[(planePts[0][0]+planePts[1][0]+planePts[2][0])/3,(planePts[0][1]+planePts[1][1]+planePts[2][1])/3,(planePts[0][2]+planePts[1][2]+planePts[2][2])/3];
 const A=planePts[0],B=planePts[1],C=planePts[2];
 let N=V.norm(V.cross(V.sub(B,A),V.sub(C,A)));
 if(V.len(N)<0.1){planePts=[];return;}
 // 临时平面基
 let T1=V.sub([1,0,0],V.mul(N,V.dot(N,[1,0,0])));
 if(V.len(T1)<0.15)T1=V.sub([0,1,0],V.mul(N,V.dot(N,[0,1,0])));
 T1=V.norm(T1);let T2=V.norm(V.cross(N,T1));
 // 收集平面附近点云
 const planeList=[];
 for(const p of pts){const rel=V.sub(p,A);if(Math.abs(V.dot(rel,N))<0.025){planeList.push([V.dot(rel,T1),V.dot(rel,T2)]);}}
 // 用平面内点云 PCA 找屏幕长轴（自动横/竖）
 let ang=0;
 if(planeList.length>12){
  let mx=0,my=0;for(const q of planeList){mx+=q[0];my+=q[1];}mx/=planeList.length;my/=planeList.length;
  let cxx=0,cyy=0,cxy=0;for(const q of planeList){const dx=q[0]-mx,dy=q[1]-my;cxx+=dx*dx;cyy+=dy*dy;cxy+=dx*dy;}
  ang=0.5*Math.atan2(2*cxy,cxx-cyy);
 }
 const longAxis=V.norm(V.add(V.mul(T1,Math.cos(ang)),V.mul(T2,Math.sin(ang))));
 const shortAxis=V.norm(V.cross(N,longAxis));
 // 横屏：宽沿长轴；竖屏：宽沿短轴
 let U,Vv;
 if((window.screenRatio||1.6)>=1){U=longAxis;Vv=shortAxis;}else{U=shortAxis;Vv=longAxis;}
 // U 朝相机右边（x>0），V 朝下（y>0）
 if(U[0]<0)U=V.mul(U,-1);
 if(Vv[1]<0)Vv=V.mul(Vv,-1);
 // 范围
 let minU=1e9,maxU=-1e9,minV=1e9,maxV=-1e9;
 for(const p of pts){const rel=V.sub(p,A);if(Math.abs(V.dot(rel,N))<0.025){const u=V.dot(rel,U),v=V.dot(rel,Vv);
  if(u<minU)minU=u;if(u>maxU)maxU=u;if(v<minV)minV=v;if(v>maxV)maxV=v;}}
 let cu=0,cv=0,hw=0.25;
 const ratio=window.screenRatio||1.6;
 if(minU<maxU&&(maxU-minU)>0.08&&(maxV-minV)>0.05){
  cu=(minU+maxU)/2;cv=(minV+maxV)/2;
  hw=Math.max((maxU-minU)/2, (maxV-minV)/2*ratio);hw=Math.min(Math.max(hw,0.05),2.5);
 } else { cu=V.dot(V.sub(B,A),U)/2; }
 const Cc=V.add(A,V.add(V.mul(U,cu),V.mul(Vv,cv)));
 rect={C:Cc,U:U,V:Vv,N:N,hw:hw,hh:hw/ratio,ratio:ratio};
 center=[Cc[0],Cc[1],Cc[2]];   // 之后旋转以选区中心为轴
 if(dist<rect.hw*2.5)dist=rect.hw*2.5;
 document.getElementById('ok').disabled=false;
 document.getElementById('st').textContent='长方形已生成：拖内部移动 / 拖黄角缩放 / 调厚度后确认';
}
document.getElementById('mirror').onclick=()=>{mirrorTex=!mirrorTex;document.getElementById('mirror').textContent='画面镜像：'+(mirrorTex?'开':'关');};
document.getElementById('reset').onclick=()=>{rect=null;planePts=[];document.getElementById('ok').disabled=true;document.getElementById('st').textContent='重新点 3 个点确定屏幕平面';};
document.getElementById('enter').oninput=e=>document.getElementById('enterv').textContent=e.target.value;
document.getElementById('zone').oninput=e=>document.getElementById('zonev').textContent=e.target.value;
document.getElementById('ok').onclick=()=>{if(!rect)return;
 const body={center:rect.C,u:rect.U,v:rect.V,hw:rect.hw,hh:rect.hh,
  enter_mm:parseFloat(document.getElementById('enter').value),zone_mm:parseFloat(document.getElementById('zone').value)};
 document.getElementById('st').textContent='发送中…';
 fetch('/select',{method:'POST',body:JSON.stringify(body)}).then(r=>r.text().then(t=>({ok:r.ok,t:t}))).then(x=>{
  document.getElementById('st').textContent=x.ok?'✓ 已锁定屏幕：'+x.t:'✗ '+x.t;}).catch(e=>{document.getElementById('st').textContent='失败 '+e;});};

// ===== AI 标定采集 / 训练 / 推理 =====
const AI_TARGETS=[[1/6,1/6],[0.5,1/6],[5/6,1/6],[1/6,0.5],[0.5,0.5],[5/6,0.5],[1/6,5/6],[0.5,5/6],[5/6,5/6]];
let aiActive=false, aiIdx=0, aiRep=0, aiInferOn=false;
function aiPost(body){return fetch('/ai',{method:'POST',body:JSON.stringify(body)}).then(r=>r.text().then(t=>({ok:r.ok,t})));}
function aiPrompt(){
 if(!aiActive)return;
 const t=AI_TARGETS[aiIdx];
 document.getElementById('aiHint').textContent='AI采集：把手指放到电脑屏幕目标 '+((aiIdx%3)+1)+','+((Math.floor(aiIdx/3))+1)+'（'+(aiIdx+1)+'/9，第'+(aiRep+1)+'/2次），放好后按空格确认';
}
document.getElementById('aiStart').onclick=()=>{
 aiPost({action:'start'}).then(x=>{
  if(!x.ok){document.getElementById('aiHint').textContent='AI采集失败：'+x.t;return;}
  aiActive=true;aiIdx=0;aiRep=0;aiPrompt();document.getElementById('aiInfer').disabled=true;document.getElementById('aiSt').textContent='已发送采集指令，等手机回应（手机需装 2.5.0 IPA）…';
  aiPost({action:'target',x:AI_TARGETS[0][0],y:AI_TARGETS[0][1]});
 });
};
document.getElementById('aiTrain').onclick=()=>{
 aiActive=false; aiPost({action:'hidetarget'});
 aiPost({action:'train'}).then(x=>{document.getElementById('aiHint').textContent=x.ok?'已开始训练（轮数按手机设置）…':('训练失败：'+x.t);});
};
document.getElementById('aiInfer').onclick=()=>{
 aiPost({action:'infer',on:!aiInferOn}).then(x=>{if(x.ok){aiInferOn=!aiInferOn;
  document.getElementById('aiInfer').textContent='AI推理：'+(aiInferOn?'开':'关');}});
};
addEventListener('keydown',e=>{
 if(e.code==='Space'&&aiActive){e.preventDefault();
  aiPost({action:'sample'}).then(x=>{
   if(x.ok){document.getElementById('aiHint').textContent=x.t;
    if(x.t.indexOf('完成')>=0){aiActive=false;aiPost({action:'hidetarget'});}}
  });
 }
});
setInterval(()=>{fetch('/ai_status').then(r=>r.json()).then(d=>{
 if(d&&d.msg){document.getElementById('aiSt').textContent=d.msg;
  if(d.ready)document.getElementById('aiInfer').disabled=false;}
}).catch(()=>{});},1000);
</script></body></html>"""


def build_textured_cloud():
    """深度网格反投影成点云（2x 双线性加密 + 贴图 uv，无效为 None）。"""
    ratio = float(UDP_SOCK.get("w", 1920)) / max(1.0, float(UDP_SOCK.get("h", 1080)))
    arr = DEPTH["arr"]
    if arr is None:
        return {"gw": 0, "gh": 0, "cells": [], "ratio": ratio,
                "w": UDP_SOCK.get("w", 1920), "h": UDP_SOCK.get("h", 1080)}
    gw, gh = DEPTH["gw"], DEPTH["gh"]
    scale = 2
    ow, oh = gw * scale, gh * scale
    cells = []

    def sample_grid(fx, fy):
        # fx, fy in source grid coordinates (cell centers at +0.5)
        x0 = int(fx); y0 = int(fy)
        tx = fx - x0; ty = fy - y0
        acc = 0.0; wsum = 0.0; vals = []
        for dy, wx in ((0, 1 - ty), (1, ty)):
            for dx, wy in ((0, 1 - tx), (1, tx)):
                xx, yy = x0 + dx, y0 + dy
                if 0 <= xx < gw and 0 <= yy < gh:
                    v = arr[yy * gw + xx]
                    if v > 0.05:
                        w = (1 - tx if dx == 0 else tx) * (1 - ty if dy == 0 else ty)
                        acc += v * w
                        wsum += w
                        vals.append(v)
        if not vals:
            return None
        if max(vals) - min(vals) > 0.06:
            return None
        d = vals[0] if wsum <= 1e-6 else acc / wsum
        if not (d > 0.05 and max(vals) - min(vals) <= 0.06):
            return None
        return d

    for yog in range(oh):
        ny = (yog + 0.5) / oh
        fy = ny * gh - 0.5
        for xog in range(ow):
            nx = (xog + 0.5) / ow
            fx = nx * gw - 0.5
            d = sample_grid(fx, fy)
            if d is None:
                cells.append(None)
                continue
            w = depth_unproject(d, nx, ny)
            if w is None:
                cells.append(None)
                continue
            u = 1.0 - ny
            v = nx
            cells.append([round(w[0], 4), round(w[1], 4), round(w[2], 4), round(u, 4), round(v, 4)])
    return {"gw": ow, "gh": oh, "cells": cells, "ratio": ratio,
            "w": UDP_SOCK.get("w", 1920), "h": UDP_SOCK.get("h", 1080)}


def set_screen_from_corners(corners):
    """用四角 3D 点建立屏幕平面（按电脑屏幕比例矫正）。"""
    p0, p1, p2, p3 = corners
    ratio = max(0.1, float(UDP_SOCK.get("w", 1920)) / max(1.0, float(UDP_SOCK.get("h", 1080))))
    u = _sub(p1, p0)
    v = _sub(p2, p0)
    w = (sum(x*x for x in u) ** 0.5 + sum(x*x for x in _sub(p3, p2)) ** 0.5) / 2
    h = (sum(x*x for x in v) ** 0.5 + sum(x*x for x in _sub(p3, p1)) ** 0.5) / 2
    if w < 0.02 or h < 0.02:
        raise ValueError("四角太近，重新选")
    c = ((p0[0]+p1[0]+p2[0]+p3[0]) / 4, (p0[1]+p1[1]+p2[1]+p3[1]) / 4, (p0[2]+p1[2]+p2[2]+p3[2]) / 4)
    eu = _norm(_sub(p1, p0))
    n = _norm(_cross(_sub(p1, p0), _sub(p2, p0)))
    ev = _norm(_cross(n, eu))
    if _dot(ev, _sub(p2, p0)) < 0:
        ev = (-ev[0], -ev[1], -ev[2])
    hw = w / 2
    hh = (w / ratio) / 2
    tl = (c[0] - eu[0]*hw - ev[0]*hh, c[1] - eu[1]*hw - ev[1]*hh, c[2] - eu[2]*hw - ev[2]*hh)
    tr = (c[0] + eu[0]*hw - ev[0]*hh, c[1] + eu[1]*hw - ev[1]*hh, c[2] + eu[2]*hw - ev[2]*hh)
    bl = (c[0] - eu[0]*hw + ev[0]*hh, c[1] - eu[1]*hw + ev[1]*hh, c[2] - eu[2]*hw + ev[2]*hh)
    planeU = _sub(tr, tl)
    planeV = _sub(bl, tl)
    planeN = _norm(_cross(planeU, planeV))
    camSide = 1.0 if _dot((-tl[0], -tl[1], -tl[2]), planeN) >= 0 else -1.0
    SCREEN.update({"origin": tl, "u": planeU, "v": planeV, "n": planeN,
                   "uu": _dot(planeU, planeU), "vv": _dot(planeV, planeV),
                   "camSide": camSide, "selected": True})
    TRACKS.clear()
    print("✓ 屏幕已锁定：屏幕 %.0f×%.0f cm" % (
        (sum(x*x for x in planeU) ** 0.5)*100, (sum(x*x for x in planeV) ** 0.5)*100), flush=True)


def _frame_blobs(arr, gw, gh):
    """从一帧深度网格提取检测区域内的连通团（含降噪后的世界坐标和屏幕归一化坐标）。"""
    O, U, V, N = SCREEN["origin"], SCREEN["u"], SCREEN["v"], SCREEN["n"]
    uu, vv, camSide = SCREEN["uu"], SCREEN["vv"], SCREEN["camSide"]
    enter, zone = STATE["enter"], STATE["zone"]
    top = enter + zone
    mask = [False] * (gw * gh)
    for gy in range(gh):
        ny = (gy + 0.5) / gh
        base = gy * gw
        for gx in range(gw):
            d = arr[base + gx]
            if d <= 0.05:
                continue
            nx = (gx + 0.5) / gw
            w = depth_unproject(d, nx, ny)
            if w is None:
                continue
            rel = _sub(w, O)
            sd = _dot(rel, N) * camSide
            if sd <= enter or sd >= top:
                continue
            a = _dot(rel, U) / uu
            b = _dot(rel, V) / vv
            if -0.02 <= a <= 1.02 and -0.02 <= b <= 1.02:
                mask[base + gx] = True
    mask2 = [False] * (gw * gh)
    for gy in range(gh):
        base = gy * gw
        for gx in range(gw):
            c = 0
            for dy in (-1, 0, 1):
                yy = gy + dy
                if yy < 0 or yy >= gh:
                    continue
                row = yy * gw
                for dx in (-1, 0, 1):
                    xx = gx + dx
                    if 0 <= xx < gw and mask[row + xx]:
                        c += 1
            if c >= 3:
                mask2[base + gx] = True
    seen = bytearray(gw * gh)
    blobs = []
    for idx in range(gw * gh):
        if not mask2[idx] or seen[idx]:
            continue
        stack = [idx]
        seen[idx] = 1
        pts = []
        while stack:
            cur = stack.pop()
            cy = cur // gw
            cx = cur % gw
            pts.append((cx, cy))
            for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                nx2, ny2 = cx + dx, cy + dy
                if 0 <= nx2 < gw and 0 <= ny2 < gh:
                    ni = ny2 * gw + nx2
                    if mask2[ni] and not seen[ni]:
                        seen[ni] = 1
                        stack.append(ni)
        if not (2 <= len(pts) <= 500):
            continue
        sx = sy = sz = 0.0
        sa = sb = 0.0
        nvalid = 0
        for cx, cy in pts:
            d = arr[cy * gw + cx]
            nx = (cx + 0.5) / gw
            ny = (cy + 0.5) / gh
            w = depth_unproject(d, nx, ny)
            if w is None:
                continue
            sx += w[0]; sy += w[1]; sz += w[2]
            rel = _sub(w, O)
            sa += _dot(rel, U) / uu
            sb += _dot(rel, V) / vv
            nvalid += 1
        if nvalid == 0:
            continue
        world = (sx / nvalid, sy / nvalid, sz / nvalid)
        a = sa / nvalid
        b = sb / nvalid
        if STATE.get("flipX", False):
            a = 1.0 - a
        if STATE.get("flipY", False):
            b = 1.0 - b
        a = min(max(a, 0.0), 1.0)
        b = min(max(b, 0.0), 1.0)
        blobs.append({"world": world, "x": a, "y": b, "area": len(pts)})
    return blobs


def detect_loop():
    """服务端 60Hz 输出：每来一帧深度更新目标，帧间线性插值出平滑触点再注入。"""
    last_depth_ts = [0.0]
    last_out = []
    while True:
        time.sleep(1.0 / 60.0)
        try:
            if STATE.get("remote"):
                continue
            if not SCREEN["selected"] or DEPTH["arr"] is None or STATE["inj"] is None:
                continue
            now = time.time()
            if now - DEPTH["ts"] > 0.6:
                if TRACKS or last_out:
                    STATE["inj"].apply([])
                    STATE["prev_n"] = 0
                    TRACKS.clear()
                    last_out = []
                continue
            gw, gh = DEPTH["gw"], DEPTH["gh"]
            if DEPTH["ts"] != last_depth_ts[0]:
                last_depth_ts[0] = DEPTH["ts"]
                raw = DEPTH["arr"]
                prev = DENOISE["prev"]
                if prev is None or DENOISE["w"] != gw or DENOISE["h"] != gh:
                    prev = [0.0] * (gw * gh)
                    DENOISE["prev"] = prev
                    DENOISE["w"] = gw
                    DENOISE["h"] = gh
                arr = [0.0] * (gw * gh)
                for i in range(gw * gh):
                    d = raw[i]
                    pd = prev[i]
                    if d > 0.05:
                        if pd > 0.05 and abs(d - pd) < 0.05:
                            arr[i] = pd * 0.45 + d * 0.55
                        else:
                            arr[i] = d
                    prev[i] = arr[i]
                blobs = _frame_blobs(arr, gw, gh)
                used = set()
                new_tracks = {}
                for b in blobs:
                    best = None
                    bestd = 0.06
                    for tid, tr in TRACKS.items():
                        if tid in used:
                            continue
                        dd = sum((tr["world"][k] - b["world"][k]) ** 2 for k in range(3)) ** 0.5
                        if dd < bestd:
                            bestd = dd
                            best = tid
                    if best is None:
                        tid = NEXT_ID[0]
                        NEXT_ID[0] += 1
                        tr = {"id": tid, "world": b["world"],
                              "px": b["x"], "py": b["y"], "x": b["x"], "y": b["y"],
                              "pts": now, "pts0": now,
                              "first": now, "last": now}
                    else:
                        used.add(best)
                        old = TRACKS[best]
                        tr = {"id": best,
                              "world": tuple(old["world"][k] * 0.5 + b["world"][k] * 0.5 for k in range(3)),
                              "px": old["x"], "py": old["y"],
                              "x": old["x"] * 0.5 + b["x"] * 0.5,
                              "y": old["y"] * 0.5 + b["y"] * 0.5,
                              "pts": old["pts"], "pts0": now,
                              "first": old["first"], "last": now}
                    new_tracks[tr["id"]] = tr
                for tid, old in TRACKS.items():
                    if tid in new_tracks:
                        continue
                    if now - old["last"] <= 0.15:
                        tr = dict(old)
                        tr["px"] = old["x"]; tr["py"] = old["y"]
                        tr["pts0"] = now
                        new_tracks[tid] = tr
                TRACKS.clear()
                TRACKS.update(new_tracks)

            # 帧间线性插值：从上帧目标 (px,py) 线性走到本帧目标 (x,y)，时长约一帧深度间隔
            emitted = []
            for tr in TRACKS.values():
                if now - tr["first"] < 0.05:
                    continue
                dur = max(0.06, min(0.35, tr["pts0"] - tr["pts"]))
                frac = min(1.15, max(0.0, (now - tr["pts0"]) / dur))
                ox = tr["px"] + (tr["x"] - tr["px"]) * frac
                oy = tr["py"] + (tr["y"] - tr["py"]) * frac
                tr["ox"] = min(max(ox, 0.0), 1.0)
                tr["oy"] = min(max(oy, 0.0), 1.0)
                emitted.append(tr)
            if len(emitted) > 4:
                emitted = sorted(emitted, key=lambda t: t["ox"])[:4]
            fingers = [{"id": t["id"], "x": round(t["ox"], 4), "y": round(t["oy"], 4), "down": True}
                       for t in emitted]
            prev_n = STATE.get("prev_n", 0)
            if len(fingers) != prev_n:
                STATE["prev_n"] = len(fingers)
                if fingers:
                    print("✓ 触摸检测：%d 个物体在检测区域 %s" % (
                        len(fingers),
                        " ".join("(%.2f,%.2f)" % (f["x"], f["y"]) for f in fingers)), flush=True)
                else:
                    print("✓ 检测区域已清空（抬起）", flush=True)
            STATE["inj"].apply(fingers)
        except Exception as exc:
            print("detect err:", exc, flush=True)


def make_viewer_handler(args):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def _send(self, code, ctype, body):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.startswith("/ai_status"):
                self._send(200, "application/json", json.dumps(AI_STATUS.get("json", {})).encode())
                return
            if self.path.startswith("/preview.jpg"):
                with CLOUD_LOCK:
                    body = PREVIEW["jpeg"]
                self._send(200, "image/jpeg", body)
            elif self.path.startswith("/cloud"):
                with CLOUD_LOCK:
                    body = json.dumps(build_textured_cloud(), separators=(",", ":")).encode()
                self._send(200, "application/json", body)
            elif self.path.startswith("/"):
                self._send(200, "text/html; charset=utf-8", VIEWER_HTML.encode("utf-8"))
            else:
                self._send(404, "text/plain", b"not found")

        def do_POST(self):
            if self.path.startswith("/ai"):
                n = int(self.headers.get("Content-Length", "0"))
                try:
                    req = json.loads(self.rfile.read(n).decode("utf-8") or "{}")
                    act = req.get("action", "")
                    addr = PEER.get("addr")
                    if addr is None:
                        raise ValueError("手机还没连上")
                    msg = {"t": int(time.time() * 1000), "cmd": ""}
                    if act == "target":
                        tx = float(req.get("x", 0.5)); ty = float(req.get("y", 0.5))
                        pattern_control(True, target=(tx, ty))
                        self._send(200, "text/plain", "ok")
                        return
                    if act == "hidetarget":
                        AI_SEQ["active"] = False
                        pattern_control(False)
                        self._send(200, "text/plain", "ok")
                        return
                    if act == "start":
                        msg["cmd"] = "aistart"
                        AI_SEQ.update({"active": True, "idx": 0, "rep": 0})
                        PATTERN_STATE["target"] = tuple(AI_TARGET_GRID[0])
                        AI_STATUS["json"] = {"msg": "采集开始：把手指放到电脑屏幕白色圆点上，按空格确认"}
                    elif act == "sample":
                        out = ai_next_sample()
                        self._send(200, "text/plain", out)
                        return
                    elif act == "reseq":
                        AI_SEQ.update({"active": False, "idx": 0, "rep": 0})
                    elif act == "train":
                        msg["cmd"] = "aitrain"
                    elif act == "infer":
                        msg["cmd"] = "aiinfer"
                        msg["on"] = bool(req.get("on", True))
                    else:
                        raise ValueError("unknown action")
                    UDP_SOCK["sock"].sendto(json.dumps(msg).encode(), addr)
                    print(f"→ 已向手机 {addr[0]} 发送 AI 指令: {msg.get('cmd')}", flush=True)
                    self._send(200, "text/plain", "ok")
                except Exception as exc:
                    self._send(400, "text/plain", str(exc).encode())
                return
            if not self.path.startswith("/select"):
                self._send(404, "text/plain", b"not found")
                return
            n = int(self.headers.get("Content-Length", "0"))
            try:
                req = json.loads(self.rfile.read(n).decode("utf-8"))
                addr = PEER.get("addr")
                if "center" in req and "hw" in req:
                    C = [float(x) for x in req["center"]]
                    U = _norm([float(x) for x in req["u"]])
                    Vv = [float(x) for x in req["v"]]
                    N = _norm(_cross(U, Vv))
                    Vv = _norm(_cross(N, U))
                    hw = float(req["hw"]); hh = float(req["hh"])
                    if hw < 0.01 or hh < 0.01:
                        raise ValueError("长方形太小")
                    tl = tuple(C[i] - U[i]*hw - Vv[i]*hh for i in range(3))
                    planeU = tuple(U[i]*2*hw for i in range(3))
                    planeV = tuple(Vv[i]*2*hh for i in range(3))
                    planeN = _norm(_cross(planeU, planeV))
                    camSide = 1.0 if _dot((-tl[0], -tl[1], -tl[2]), planeN) >= 0 else -1.0
                    SCREEN.update({"origin": tl, "u": planeU, "v": planeV, "n": planeN,
                                   "uu": _dot(planeU, planeU), "vv": _dot(planeV, planeV),
                                   "camSide": camSide, "selected": True})
                    TRACKS.clear()
                    STATE["enter"] = max(0.0005, float(req.get("enter_mm", STATE["enter"]*1000)) / 1000.0)
                    STATE["zone"] = max(0.002, float(req.get("zone_mm", STATE["zone"]*1000)) / 1000.0)
                    print("✓ 电脑选屏：%.0f×%.0f cm，检测区域 %.0f~%.0f mm" % (
                        hw*200, hh*200, STATE["enter"]*1000, (STATE["enter"]+STATE["zone"])*1000), flush=True)
                    udp_send_to_phone({
                        "t": int(time.time() * 1000), "cmd": "plane",
                        "o": list(tl), "u": list(planeU), "v": list(planeV), "n": list(planeN),
                        "enter": STATE["enter"], "zone": STATE["zone"],
                        "flipX": STATE["flipX"], "flipY": STATE["flipY"],
                        "w": args.width, "h": args.height,
                    })
                    self._send(200, "text/plain", "%.0f×%.0f cm 已锁定，已同步给手机（可开始 AI 采集）" % (hw*200, hh*200))
                elif "pixels" in req:
                    pts = req.get("pixels", [])
                    if len(pts) != 4:
                        raise ValueError("need 4 points")
                    if DEPTH["arr"] is None:
                        raise ValueError("还没收到手机的深度数据（等手机前置模式连上）")
                    if time.time() - DEPTH["ts"] > 2.0:
                        raise ValueError("手机深度数据停了，检查连接")
                    corners = []
                    for i, p in enumerate(pts):
                        # 浏览器画面是顺时针转 90° 的，换回深度原始横向坐标
                        nx = min(max(float(p[1]), 0.0), 1.0)
                        ny = min(max(1.0 - float(p[0]), 0.0), 1.0)
                        d = depth_sample(nx, ny)
                        if d is None:
                            raise ValueError(f"第{i+1}个角没测到深度，请点屏幕上清晰一点的位置")
                        corners.append(depth_unproject(d, nx, ny))
                    set_screen_from_corners(corners)
                    print("✓ 电脑选定屏幕四角：宽 %.0f cm 高 %.0f cm" % (
                        (math.hypot(*_sub(corners[1], corners[0])) * 100) if False else
                        (sum(x*x for x in _sub(corners[1], corners[0])) ** 0.5 * 100),
                        (sum(x*x for x in _sub(corners[2], corners[0])) ** 0.5 * 100)), flush=True)
                    self._send(200, "text/plain", "ok")
                else:
                    corners = req.get("corners", [])
                    if len(corners) != 4:
                        raise ValueError("need 4 corners")
                    if addr is not None:
                        msg = {"t": int(time.time() * 1000), "cmd": "screen", "corners": corners,
                               "w": args.width, "h": args.height}
                        UDP_SOCK["sock"].sendto(json.dumps(msg).encode(), addr)
                        print("✓ 电脑已选定屏幕四角(3D)，已发给手机 " + addr[0], flush=True)
                    self._send(200, "text/plain", "ok")
            except Exception as exc:
                self._send(400, "text/plain", str(exc).encode())

    return H


PEER_SAVE = {}
UDP_SOCK = {"sock": None}


def udp_send_to_phone(obj):
    addr = PEER.get("addr")
    if addr is not None and UDP_SOCK.get("sock") is not None:
        try:
            UDP_SOCK["sock"].sendto(json.dumps(obj).encode(), addr)
            return True
        except Exception:
            pass
    return False


AI_TARGET_GRID = [[1/6, 1/6], [0.5, 1/6], [5/6, 1/6],
                  [1/6, 0.5], [0.5, 0.5], [5/6, 0.5],
                  [1/6, 5/6], [0.5, 5/6], [5/6, 5/6]]
AI_SEQ = {"active": False, "idx": 0, "rep": 0}
AI_REPS = 2


def ai_next_sample():
    """服务端维护采集序列：发 sample 给手机，并切到下一个目标（全屏窗口按空格也会调这里）。"""
    if not AI_SEQ["active"]:
        return "当前不在采集状态"
    idx = AI_SEQ["idx"]
    tx, ty = AI_TARGET_GRID[idx]
    udp_send_to_phone({"t": int(time.time() * 1000), "cmd": "sample", "x": tx, "y": ty})
    AI_SEQ["rep"] += 1
    msg = "已采集 目标(%d,%d) 第%d/%d次" % (idx % 3 + 1, idx // 3 + 1, AI_SEQ["rep"], AI_REPS)
    print("✓ " + msg, flush=True)
    if AI_SEQ["rep"] >= AI_REPS:
        AI_SEQ["rep"] = 0
        AI_SEQ["idx"] += 1
    if AI_SEQ["idx"] >= len(AI_TARGET_GRID):
        AI_SEQ["active"] = False
        PATTERN_STOP.set()
        PATTERN_STATE["on"] = False
        PATTERN_STATE["target"] = None
        msg = "采集完成（9 个目标×%d 次）！回网页点「训练」" % AI_REPS
        AI_STATUS["json"] = {"msg": msg}
        print("✓ " + msg, flush=True)
    else:
        nxt = AI_TARGET_GRID[AI_SEQ["idx"]]
        PATTERN_STATE["target"] = (nxt[0], nxt[1])
        nxt_msg = "下一个目标：屏幕 (%d,%d)（%d/9，第%d/%d次）" % (
            AI_SEQ["idx"] % 3 + 1, AI_SEQ["idx"] // 3 + 1,
            AI_SEQ["idx"] + 1, AI_SEQ["rep"] + 1, AI_REPS)
        AI_STATUS["json"] = {"msg": "已采集，" + nxt_msg}
        msg = "请把手指放到屏幕 " + nxt_msg
    return msg


def start_viewer(args):
    port = args.viewer_port
    try:
        srv = ThreadingHTTPServer(("0.0.0.0", port), make_viewer_handler(args))
    except Exception as exc:
        print(f"⚠ 点云选屏幕网页没启动（端口 {port}）：{exc}", flush=True)
        return
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    ips = local_ips() or ["127.0.0.1"]
    print(f"✓ 电脑端选屏幕网页: http://{ips[0]}:{port}/ （浏览器打开，点云上点3个点定平面，拖长方形调好厚度后确认）", flush=True)
    print(f"  本机也可用: http://127.0.0.1:{port}/", flush=True)


def handle_depth_chunk(msg):
    """手机分片发来的深度网格（Float32 小端，无效=0）+ 内参。"""
    try:
        fid = msg.get("id")
        seq = int(msg.get("seq", 0))
        total = int(msg.get("total", 1))
        raw = base64.b64decode(msg.get("data", ""))
    except Exception:
        return
    buf = DEPTH_CHUNKS.setdefault(fid, {"total": total, "parts": {}})
    buf["parts"][seq] = raw
    buf["total"] = total
    if len(buf["parts"]) < total:
        if len(DEPTH_CHUNKS) > 4:
            for k in list(DEPTH_CHUNKS.keys()):
                if k != fid:
                    DEPTH_CHUNKS.pop(k, None)
        return
    data = b"".join(buf["parts"].get(i, b"") for i in range(total))
    DEPTH_CHUNKS.pop(fid, None)
    try:
        gw = int(msg.get("gw", 0)); gh = int(msg.get("gh", 0))
        if gw * gh * 4 != len(data) or gw <= 0:
            return
        arr = list(struct.unpack("<" + "f" * (gw * gh), data))
        with CLOUD_LOCK:
            DEPTH.update({
                "arr": arr, "gw": gw, "gh": gh,
                "dw": int(msg.get("dw", gw)), "dh": int(msg.get("dh", gh)),
                "fx": float(msg.get("fx", 0)), "fy": float(msg.get("fy", 0)),
                "cx": float(msg.get("cx", 0)), "cy": float(msg.get("cy", 0)),
                "ts": time.time(),
                "flipX": bool(msg.get("flipX", True)),
                "flipY": bool(msg.get("flipY", True)),
            })
    except Exception:
        pass


def handle_preview_chunk(msg):
    """手机分片发来的相机预览 JPEG（实时画面，电脑上点四角用）。"""
    try:
        fid = msg.get("id")
        seq = int(msg.get("seq", 0))
        total = int(msg.get("total", 1))
        raw = base64.b64decode(msg.get("data", ""))
    except Exception:
        return
    buf = PREVIEW_CHUNKS.setdefault(fid, {"total": total, "parts": {}})
    buf["parts"][seq] = raw
    buf["total"] = total
    if len(buf["parts"]) < total:
        if len(PREVIEW_CHUNKS) > 4:
            for k in list(PREVIEW_CHUNKS.keys()):
                if k != fid:
                    PREVIEW_CHUNKS.pop(k, None)
        return
    data = b"".join(buf["parts"].get(i, b"") for i in range(total))
    PREVIEW_CHUNKS.pop(fid, None)
    if data[:2] == b"\xff\xd8":
        with CLOUD_LOCK:
            PREVIEW["jpeg"] = data
            PREVIEW["w"] = int(msg.get("vw", 0))
            PREVIEW["h"] = int(msg.get("vh", 0))
            PREVIEW["ts"] = time.time()


def handle_cloud_chunk(msg):
    """手机分片发来的点云：重组后保存最新点云。"""
    try:
        fid = msg.get("id")
        seq = int(msg.get("seq", 0))
        total = int(msg.get("total", 1))
        raw = base64.b64decode(msg.get("data", ""))
    except Exception:
        return
    buf = CLOUD_CHUNKS.setdefault(fid, {"total": total, "parts": {}})
    buf["parts"][seq] = raw
    buf["total"] = total
    if len(buf["parts"]) < total:
        # 防止旧帧堆积
        if len(CLOUD_CHUNKS) > 6:
            for k in list(CLOUD_CHUNKS.keys()):
                if k != fid:
                    CLOUD_CHUNKS.pop(k, None)
        return
    data = b"".join(buf["parts"].get(i, b"") for i in range(total))
    CLOUD_CHUNKS.pop(fid, None)
    pts = []
    for off in range(0, len(data) - 15, 16):
        x, y, z, c = struct.unpack_from("<fffI", data, off)
        pts.append([round(x, 4), round(y, 4), round(z, 4), (c >> 16) & 255, (c >> 8) & 255, c & 255])
    if pts:
        with CLOUD_LOCK:
            CLOUD["pts"] = pts


PATTERN_STOP = threading.Event()
# corner: -1 = 全屏纯白（旧模式）；0..3 = 屏幕四角白块（左上/右上/左下/右下），引导用户用手点电脑屏幕
PATTERN_STATE = {"on": False, "corner": -1, "target": None}


def _show_pattern_win32(stop_event):
    """Windows 原生 Win32 全屏纯白标定画面（手机从侧面/正面拍白色屏幕区域自动定屏幕形状），Esc 或手机指令退出。"""
    user32 = ctypes.windll.user32
    gdi32 = ctypes.windll.gdi32

    WNDPROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, ctypes.c_void_p, ctypes.c_uint, ctypes.c_size_t, ctypes.c_ssize_t)

    class WNDCLASSW(ctypes.Structure):
        _fields_ = [
            ("style", ctypes.c_uint),
            ("lpfnWndProc", WNDPROC),
            ("cbClsExtra", ctypes.c_int),
            ("cbWndExtra", ctypes.c_int),
            ("hInstance", ctypes.c_void_p),
            ("hIcon", ctypes.c_void_p),
            ("hCursor", ctypes.c_void_p),
            ("hbrBackground", ctypes.c_void_p),
            ("lpszMenuName", ctypes.c_wchar_p),
            ("lpszClassName", ctypes.c_wchar_p),
        ]

    class RECT(ctypes.Structure):
        _fields_ = [("left", ctypes.c_long), ("top", ctypes.c_long), ("right", ctypes.c_long), ("bottom", ctypes.c_long)]

    class PAINTSTRUCT(ctypes.Structure):
        _fields_ = [
            ("hdc", ctypes.c_void_p),
            ("fErase", wintypes.BOOL),
            ("rcPaint", RECT),
            ("fRestore", wintypes.BOOL),
            ("fIncUpdate", wintypes.BOOL),
            ("rgbReserved", ctypes.c_byte * 32),
        ]

    class MSG(ctypes.Structure):
        _fields_ = [("hwnd", ctypes.c_void_p), ("message", ctypes.c_uint),
                    ("wParam", ctypes.c_size_t), ("lParam", ctypes.c_ssize_t),
                    ("time", ctypes.c_uint), ("pt", ctypes.c_long * 2)]

    W, H = user32.GetSystemMetrics(0), user32.GetSystemMetrics(1)
    state = {"done": False}

    def wndproc(hwnd, msg, wparam, lparam):
        if msg == 0x000F:  # WM_PAINT
            ps = PAINTSTRUCT()
            hdc = user32.BeginPaint(hwnd, ctypes.byref(ps))
            brush = gdi32.CreateSolidBrush(0x00FFFFFF)
            r = RECT(0, 0, W, H)
            user32.FillRect(hdc, ctypes.byref(r), brush)
            tgt = PATTERN_STATE.get("target")
            if tgt is not None:
                dark = gdi32.CreateSolidBrush(0x00000000)
                user32.FillRect(hdc, ctypes.byref(r), dark)
                gdi32.DeleteObject(dark)
                tx = int(tgt[0] * W); ty = int(tgt[1] * H)
                rad = int(min(W, H) * 0.045)
                rr = RECT(tx - rad, ty - rad, tx + rad, ty + rad)
                user32.FillRect(hdc, ctypes.byref(rr), brush)
                inner = gdi32.CreateSolidBrush(0x00000000)
                rad2 = max(4, rad // 4)
                rr2 = RECT(tx - rad2, ty - rad2, tx + rad2, ty + rad2)
                user32.FillRect(hdc, ctypes.byref(rr2), inner)
                gdi32.DeleteObject(inner)
                corner = -2
            else:
                corner = PATTERN_STATE.get("corner", -1)
            if corner >= 0:
                # 黑底 + 目标角大白块
                dark = gdi32.CreateSolidBrush(0x00000000)
                user32.FillRect(hdc, ctypes.byref(r), dark)
                gdi32.DeleteObject(dark)
                m = int(min(W, H) * 0.05)
                sq = int(min(W, H) * 0.10)
                cx = m if corner in (0, 2) else W - m
                cy = m if corner in (0, 1) else H - m
                if corner in (0, 2):
                    sr = RECT(cx, cy, cx + sq, cy + sq)
                else:
                    sr = RECT(cx - sq, cy, cx, cy + sq)
                if corner in (1, 3):
                    sr = RECT(sr.left, sr.top, sr.right, sr.bottom)
                if corner in (2, 3):
                    sr = RECT(sr.left, H - m - sq if corner in (0, 1) else sr.top, sr.right, sr.bottom)
                # 简化：按角重算
                if corner == 0:
                    sr = RECT(m, m, m + sq, m + sq)
                elif corner == 1:
                    sr = RECT(W - m - sq, m, W - m, m + sq)
                elif corner == 2:
                    sr = RECT(m, H - m - sq, m + sq, H - m)
                else:
                    sr = RECT(W - m - sq, H - m - sq, W - m, H - m)
                user32.FillRect(hdc, ctypes.byref(sr), brush)
            gdi32.DeleteObject(brush)
            user32.EndPaint(hwnd, ctypes.byref(ps))
            return 0
        if msg == 0x0100 and wparam == 0x20:  # Space：确认采集
            try:
                ai_next_sample()
            except Exception as exc:
                print("sample err:", exc, flush=True)
            return 0
        if msg == 0x0100 and wparam == 0x1B:  # Esc
            stop_event.set()
            return 0
        if msg == 0x0002:
            user32.PostQuitMessage(0)
            return 0
        return user32.DefWindowProcW(hwnd, msg, wparam, lparam)

    proc = WNDPROC(wndproc)
    hinst = ctypes.windll.kernel32.GetModuleHandleW(None)
    cls = WNDCLASSW()
    cls.style = 0x0001 | 0x0002
    cls.lpfnWndProc = proc
    cls.hInstance = hinst
    cls.hbrBackground = gdi32.CreateSolidBrush(0x00FFFFFF)
    cls.lpszClassName = "ScreenTouchPattern"
    user32.RegisterClassW(ctypes.byref(cls))
    hwnd = user32.CreateWindowExW(0x8, "ScreenTouchPattern", "ScreenTouch Pattern",
                                  0x80000000 | 0x10000000, 0, 0, W, H, None, None, hinst, None)
    user32.ShowWindow(hwnd, 5)
    user32.SetForegroundWindow(hwnd)
    print("标定画面已全屏显示（纯白）：手机点「联合标定」自动识别屏幕，完成后自动关闭", flush=True)
    msg = MSG()
    last_sig = None
    while not stop_event.is_set():
        while user32.PeekMessageW(ctypes.byref(msg), None, 0, 0, 1) > 0:
            if msg.message == 0x0012:  # WM_QUIT
                stop_event.set()
                break
            user32.TranslateMessage(ctypes.byref(msg))
            user32.DispatchMessageW(ctypes.byref(msg))
        sig = (PATTERN_STATE.get("corner", -1), PATTERN_STATE.get("target"))
        if sig != last_sig:
            last_sig = sig
            user32.InvalidateRect(hwnd, None, True)
        time.sleep(0.01)
    try:
        user32.DestroyWindow(hwnd)
    except Exception:
        pass


def _show_pattern_tk(stop_event):
    """Linux 全屏纯白标定画面（tkinter），Esc 或手机指令退出。"""
    import tkinter as tk
    root = tk.Tk()
    root.attributes("-fullscreen", True)
    root.configure(bg="black")
    canvas = tk.Canvas(root, bg="black", highlightthickness=0)
    canvas.pack(fill="both", expand=True)
    root.bind("<Escape>", lambda e: stop_event.set())
    root.bind("<space>", lambda e: ai_next_sample())
    last_sig = [None]

    def watch():
        if stop_event.is_set():
            try:
                root.destroy()
            except Exception:
                pass
            return
        corner = PATTERN_STATE.get("corner", -1)
        tgt = PATTERN_STATE.get("target")
        sig = (corner, tgt)
        if sig != last_sig[0]:
            last_sig[0] = sig
            w = root.winfo_screenwidth()
            h = root.winfo_screenheight()
            canvas.delete("all")
            canvas.configure(bg="black")
            canvas.create_rectangle(0, 0, w, h, fill="black", outline="black")
            if tgt is not None:
                tx = int(tgt[0] * w); ty = int(tgt[1] * h)
                rad = int(min(w, h) * 0.045)
                canvas.create_oval(tx - rad, ty - rad, tx + rad, ty + rad, fill="white", outline="white")
                rad2 = max(4, rad // 4)
                canvas.create_oval(tx - rad2, ty - rad2, tx + rad2, ty + rad2, fill="black", outline="black")
            elif corner >= 0:
                m = int(min(w, h) * 0.05)
                sq = int(min(w, h) * 0.10)
                x0 = m if corner in (0, 2) else w - m - sq
                y0 = m if corner in (0, 1) else h - m - sq
                canvas.create_rectangle(x0, y0, x0 + sq, y0 + sq, fill="white", outline="white")
            else:
                canvas.configure(bg="white")
                canvas.create_rectangle(0, 0, w, h, fill="white", outline="white")
        root.after(30, watch)

    watch()
    print("标定画面已全屏显示（纯白）：手机点「联合标定」自动识别屏幕，完成后自动关闭", flush=True)
    root.mainloop()


def show_pattern(stop_event=None):
    ev = stop_event or PATTERN_STOP
    ev.clear()
    if sys.platform == "win32":
        _show_pattern_win32(ev)
    else:
        _show_pattern_tk(ev)


def pattern_control(on, corner=-1, target=None):
    """开关标定画面。corner>=0 显示角白块；target=(nx,ny) 在屏幕该位置显示大圆点（AI 采集目标）。"""
    global _pattern_thread
    try:
        _pattern_thread
    except NameError:
        _pattern_thread = None
    PATTERN_STATE["on"] = bool(on)
    PATTERN_STATE["corner"] = corner if on else -1
    PATTERN_STATE["target"] = target if on else None
    if on:
        if _pattern_thread is not None and _pattern_thread.is_alive():
            return True
        PATTERN_STOP.clear()
        _pattern_thread = threading.Thread(target=show_pattern, args=(PATTERN_STOP,), daemon=True)
        _pattern_thread.start()
        return True
    else:
        PATTERN_STOP.set()
        if _pattern_thread is not None and _pattern_thread.is_alive():
            _pattern_thread.join(timeout=1.0)
            if _pattern_thread.is_alive():
                print("⚠ 标定画面没关掉，请按 Esc", flush=True)
        return True


def serve_loop(args, inj, sock):
    smoother = FingerSmoother(alpha=max(0.05, min(1.0, args.smooth_alpha))) if not args.no_smooth else None
    last_frame = time.time()
    start_time = time.time()
    last_peer = None
    last_rx = time.time()
    told_wait = False
    prev_down_count = 0
    try:
        while True:
            try:
                data, addr = sock.recvfrom(65535)
            except socket.timeout:
                if inj.active and time.time() - last_frame > 0.5:
                    inj.release_all()
                if last_peer is None and not told_wait and time.time() - start_time > 10:
                    told_wait = True
                    ips = ", ".join(local_ips()) or "?"
                    print(f"⚠ 还没收到手机数据。手机「设置」里 IP 要填 {ips}，端口 {args.port}，且同一 Wi-Fi；Windows 防火墙要允许 python/ScreenTouchServer.exe 的 UDP 入站。", flush=True)
                if last_peer is not None and time.time() - last_rx > 10:
                    print(f"⚠ 超过 10 秒没收到 {last_peer[0]} 的数据了（手机暂停/退出/掉 Wi-Fi？）", flush=True)
                    last_peer = None
                continue
            if last_peer != addr:
                last_peer = addr
                print(f"✓ 手机已连上: {addr[0]}:{addr[1]}", flush=True)
            last_rx = time.time()
            try:
                msg = json.loads(data.decode("utf-8"))
            except Exception as exc:
                print("bad packet:", exc, flush=True)
                continue
            PEER["addr"] = addr
            if msg.get("cmd") == "aistatus":
                AI_STATUS["json"] = msg
                st = msg.get("state", "")
                if st:
                    print("AI:", st, ("样本 %s" % msg.get("samples")) if "samples" in msg else "", flush=True)
                try:
                    sock.sendto(("{\"ack\":%s}" % msg.get("t", 0)).encode(), addr)
                except Exception:
                    pass
                continue
            if msg.get("cmd") == "model":
                on = bool(msg.get("on", True))
                STATE["remote"] = on
                if on:
                    TRACKS.clear()
                    STATE["prev_n"] = 0
                    try:
                        inj.apply([])
                    except Exception:
                        pass
                print("✓ 手机端 AI 推理模式:", "开（触控由手机模型发送）" if on else "关（恢复电脑端检测）", flush=True)
                try:
                    sock.sendto(("{\"ack\":%s}" % msg.get("t", 0)).encode(), addr)
                except Exception:
                    pass
                continue
            if msg.get("cmd") == "depth":
                handle_depth_chunk(msg)
                try:
                    sock.sendto(("{\"ack\":%s,\"w\":%d,\"h\":%d}" % (msg.get("t", 0), args.width, args.height)).encode(), addr)
                except Exception:
                    pass
                continue
            if msg.get("cmd") == "preview":
                handle_preview_chunk(msg)
                try:
                    sock.sendto(("{\"ack\":%s,\"w\":%d,\"h\":%d}" % (msg.get("t", 0), args.width, args.height)).encode(), addr)
                except Exception:
                    pass
                continue
            if msg.get("cmd") == "cloud":
                handle_cloud_chunk(msg)
                try:
                    sock.sendto(("{\"ack\":%s,\"w\":%d,\"h\":%d}" % (msg.get("t", 0), args.width, args.height)).encode(), addr)
                except Exception:
                    pass
                continue
            if msg.get("cmd") == "pattern":
                on = bool(msg.get("on", True))
                corner = int(msg.get("corner", -1))
                pattern_control(on, corner)
                if not on:
                    print("✓ 手机请求关闭标定画面", flush=True)
                elif corner >= 0:
                    names = ["左上", "右上", "左下", "右下"]
                    print(f"✓ 标定：请在电脑屏幕上用手指点「{names[corner]}」角的白色方块", flush=True)
                else:
                    print("✓ 手机请求显示全屏纯白", flush=True)
                try:
                    sock.sendto(("{\"ack\":%s,\"pattern\":%s,\"corner\":%d,\"w\":%d,\"h\":%d}" % (
                        msg.get("t", 0), "1" if on else "0", corner, args.width, args.height)).encode(), addr)
                except Exception:
                    pass
                continue
            if msg.get("hb"):
                # 心跳包：只回 ACK，不能当成“抬起所有手指”
                try:
                    sock.sendto(("{\"ack\":%s,\"w\":%d,\"h\":%d}" % (
                        msg.get("t", 0), args.width, args.height)).encode(), addr)
                except Exception:
                    pass
                continue
            fingers = msg.get("fingers", [])
            if smoother is not None:
                fingers = smoother.update(fingers)
            if args.verbose:
                print(time.strftime("%H:%M:%S"), addr[0], fingers, flush=True)
            inj.apply(fingers)
            last_frame = time.time()
            down_now = [f for f in fingers if f.get("down", True)]
            if len(down_now) != prev_down_count:
                if down_now:
                    pts = ", ".join("(%d,%d)" % (int(round(float(f["x"]) * (args.width - 1))),
                                                 int(round(float(f["y"]) * (args.height - 1))))
                                    for f in down_now)
                    print(f"✓ 收到触摸：{len(down_now)} 指点 {pts}", flush=True)
                else:
                    print("✓ 手指抬起", flush=True)
            prev_down_count = len(down_now)
            try:
                sock.sendto(("{\"ack\":%s,\"w\":%d,\"h\":%d}" % (msg.get("t", 0), args.width, args.height)).encode(), addr)
            except Exception:
                pass
    except KeyboardInterrupt:
        pass
    finally:
        try:
            inj.release_all()
        except Exception:
            pass
        print("\nexit", flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--width", type=int, default=None)
    ap.add_argument("--height", type=int, default=None)
    ap.add_argument("--no-pause", action="store_true", help="出错退出时不暂停")
    ap.add_argument("--mouse", action="store_true", help="兼容旧参数（现在默认就是鼠标注入）")
    ap.add_argument("--touch", action="store_true", help="Windows: 改用 InjectTouchInput 原生触摸注入（默认 SendInput 鼠标）")
    ap.add_argument("--flip-x", action="store_true", help="触控 X 左右翻转（默认不翻）")
    ap.add_argument("--no-flip-y", action="store_true", help="触控 Y 不再上下翻转（默认上下翻转）")
    ap.add_argument("--enter-mm", type=float, default=5.0, help="检测区域起点（离屏幕平面多少 mm 开始算触控）")
    ap.add_argument("--zone-mm", type=float, default=20.0, help="检测区域厚度 mm（默认 20mm）")
    ap.add_argument("--viewer-port", type=int, default=8766, help="点云选屏幕网页端口（默认 8766）")
    ap.add_argument("--no-viewer", action="store_true", help="不启动点云选屏幕网页")
    ap.add_argument("--pattern", action="store_true", help="启动时全屏显示纯白标定画面（手机「联合标定」会自动开关，Esc 也可关）")
    ap.add_argument("--port", type=int, default=5055)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--verbose", action="store_true")
    ap.add_argument("--smooth-alpha", type=float, default=0.35, help="坐标平滑系数 0.1~1，越小越平滑(默认 0.35)")
    ap.add_argument("--no-smooth", action="store_true", help="关闭服务端坐标平滑")
    args = ap.parse_args()

    if args.width is None or args.height is None:
        if sys.platform == "win32":
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
            args.width = args.width or ctypes.windll.user32.GetSystemMetrics(0)
            args.height = args.height or ctypes.windll.user32.GetSystemMetrics(1)
        else:
            args.width = args.width or 2880
            args.height = args.height or 1800

    print_banner(args.port, args.width, args.height)

    if sys.platform == "win32":
        if args.touch:
            try:
                inj = WinTouchInjector(args.width, args.height)
                print("模式: Windows 原生触摸注入 (InjectTouchInput，--touch)")
            except Exception as exc:
                print("原生触摸注入初始化失败:", exc, "-> 改用 SendInput 绝对鼠标")
                inj = WinMouseInjector(args.width, args.height)
        else:
            inj = WinMouseInjector(args.width, args.height)
            print("模式: SendInput 绝对鼠标注入（默认，兼容所有程序；想试原生触摸加 --touch）")
    else:
        inj = TouchInjector(args.width, args.height)

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.host, args.port))
    sock.settimeout(1.0)
    UDP_SOCK["sock"] = sock
    UDP_SOCK["w"] = args.width
    UDP_SOCK["h"] = args.height
    STATE["inj"] = inj
    STATE["enter"] = max(0.0005, args.enter_mm / 1000.0)
    STATE["zone"] = max(0.002, args.zone_mm / 1000.0)
    STATE["flipX"] = bool(getattr(args, "flip_x", False))
    STATE["flipY"] = not bool(getattr(args, "no_flip_y", False))
    threading.Thread(target=detect_loop, daemon=True).start()
    if not getattr(args, "no_viewer", False):
        start_viewer(args)
    print(f"listening on udp://{args.host}:{args.port} -> {args.width}x{args.height}", flush=True)

    if args.pattern:
        t = threading.Thread(target=serve_loop, args=(args, inj, sock), daemon=True)
        t.start()
        print("模式: --pattern 启动即显示全屏纯白标定画面（手机联定后自动关闭，Esc 也可关）", flush=True)
        show_pattern()
        sys.exit(0)
    serve_loop(args, inj, sock)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        import traceback
        traceback.print_exc()
        if sys.platform == "win32" and "--no-pause" not in sys.argv:
            try:
                input("\n出错了，按回车退出...")
            except Exception:
                pass
        sys.exit(1)
