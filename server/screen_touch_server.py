#!/usr/bin/env python3
"""ScreenTouch 服务端：接收手机 UDP 触摸帧，注入为 Linux 原生多点触摸屏（uinput）。

协议：UDP 每包一个 JSON（UTF-8）：
  {"t": 1234, "fingers": [{"id": 0, "x": 0.123, "y": 0.456, "down": true}, ...]}
x/y 为相对屏幕左上角的归一化坐标（0..1）。

用法：python3 screen_touch_server.py --width 2880 --height 1800 --port 5055
"""
import argparse
import json
import os
import shutil
import socket
import sys
import time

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
        self.user32 = ctypes.windll.user32
        self.active: dict[int, tuple[int, int]] = {}
        self.down_seen: set[int] = set()
        if not self.user32.InitializeTouchInjection(10, 3):  # TOUCH_FEEDBACK_NONE
            raise OSError("InitializeTouchInjection 失败（可能已用满？）")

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
            self.user32.InjectTouchInput(len(batch), arr)

    def release_all(self):
        batch = [self._make(fid + 1, x, y, self.FLAG_UP) for fid, (x, y) in self.active.items()]
        self.active.clear()
        self.down_seen.clear()
        if batch:
            arr = (POINTER_TOUCH_INFO * len(batch))(*batch)
            self.user32.InjectTouchInput(len(batch), arr)


class WinMouseInjector:
    """退路：注入失败时用鼠标模拟（SetCursorPos + mouse_event）。"""

    def __init__(self, width, height, name="ScreenTouch Mouse"):
        self.width = width
        self.height = height
        self.user32 = ctypes.windll.user32
        self.active: dict[int, tuple[int, int]] = {}
        self.down_seen: set[int] = set()
        self.dragging = False

    def _down(self):
        self.user32.mouse_event(0x0002, 0, 0, 0, 0)  # LEFTDOWN

    def _up(self):
        self.user32.mouse_event(0x0004, 0, 0, 0, 0)  # LEFTUP

    def apply(self, fingers: list[dict]):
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
            self.user32.SetCursorPos(x, y)
            if not self.dragging:
                self.dragging = True
                self._down()
        for fid in list(self.active):
            if fid not in seen:
                self.active.pop(fid, None)
                self.down_seen.discard(fid)
        if not self.active and self.dragging:
            self.dragging = False
            self._up()

    def release_all(self):
        self.active.clear()
        self.down_seen.clear()
        if self.dragging:
            self.dragging = False
            self._up()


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


def home_disk_warning():
    """检查用户 home 所在磁盘空间，快满时返回警告字符串。"""
    try:
        path = os.path.expanduser("~")
        du = shutil.disk_usage(path)
        used_pct = du.used / du.total * 100
        free_gb = du.free / (1024 ** 3)
        if used_pct >= 90 or free_gb < 2.0:
            return f"⚠ 警告：home 快满了！{path} 已用 {used_pct:.0f}%，只剩 {free_gb:.1f} GB，建议清理"
    except Exception:
        pass
    return ""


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
    w = home_disk_warning()
    if w:
        print(w, flush=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--width", type=int, default=None)
    ap.add_argument("--height", type=int, default=None)
    ap.add_argument("--no-pause", action="store_true", help="出错退出时不暂停")
    ap.add_argument("--mouse", action="store_true", help="Windows: 用鼠标模拟代替原生触摸注入")
    ap.add_argument("--port", type=int, default=5055)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--verbose", action="store_true")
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
        if args.mouse:
            inj = WinMouseInjector(args.width, args.height)
            print("模式: 鼠标模拟（--mouse）")
        else:
            try:
                inj = WinTouchInjector(args.width, args.height)
                print("触摸注入已就绪: Windows 原生触摸 (InjectTouchInput)")
                print("  注: 这是进程内注入的虚拟触屏，不会出现在设备管理器 / 设置里的触摸设备列表，这是正常现象")
                print("  手指碰到屏幕后，鼠标位置就是落点；若系统里仍有某些窗口不响应，可用 --mouse 换鼠标模拟")
            except Exception as exc:
                print("原生触摸注入初始化失败:", exc, "-> 自动改用鼠标模拟")
                inj = WinMouseInjector(args.width, args.height)
    else:
        inj = TouchInjector(args.width, args.height)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.host, args.port))
    sock.settimeout(1.0)
    print(f"listening on udp://{args.host}:{args.port} -> {args.width}x{args.height}", flush=True)

    last_frame = time.time()
    start_time = time.time()
    last_peer = None
    last_rx = time.time()
    told_wait = False
    prev_down_count = 0
    last_disk_check = time.time()
    try:
        while True:
            try:
                data, addr = sock.recvfrom(65535)
            except socket.timeout:
                # 超过 0.5s 没收到帧，强制抬起防止卡住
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
            fingers = msg.get("fingers", [])
            if args.verbose:
                print(time.strftime("%H:%M:%S"), addr[0], fingers, flush=True)
            inj.apply(fingers)
            last_frame = time.time()
            # 给操作者反馈：触摸点变化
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
            # 周期检查磁盘
            if time.time() - last_disk_check > 60:
                last_disk_check = time.time()
                w = home_disk_warning()
                if w:
                    print(w, flush=True)
            try:
                sock.sendto(("{\"ack\":%s}" % msg.get("t", 0)).encode(), addr)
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


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        import traceback
        traceback.print_exc()
        if sys.platform == "win32" and "--no-pause" not in sys.argv:
            try:
                input("\n出错了，按回车退出...")
            except Exception:
                pass
        sys.exit(1)
