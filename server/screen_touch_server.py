#!/usr/bin/env python3
"""ScreenTouch 服务端：接收手机 UDP 触摸帧，注入为 Linux 原生多点触摸屏（uinput）。

协议：UDP 每包一个 JSON（UTF-8）：
  {"t": 1234, "fingers": [{"id": 0, "x": 0.123, "y": 0.456, "down": true}, ...]}
x/y 为相对屏幕左上角的归一化坐标（0..1）。

用法：python3 screen_touch_server.py --width 2880 --height 1800 --port 5055
"""
import argparse
import json
import socket
import sys
import time

from evdev import AbsInfo, ecodes as e, UInput

MAX_FINGERS = 10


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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--width", type=int, default=2880)
    ap.add_argument("--height", type=int, default=1800)
    ap.add_argument("--port", type=int, default=5055)
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    inj = TouchInjector(args.width, args.height)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((args.host, args.port))
    sock.settimeout(1.0)
    print(f"listening on udp://{args.host}:{args.port} -> {args.width}x{args.height}", flush=True)

    last_frame = time.time()
    try:
        while True:
            try:
                data, addr = sock.recvfrom(65535)
            except socket.timeout:
                # 超过 0.5s 没收到帧，强制抬起防止卡住
                if inj.active and time.time() - last_frame > 0.5:
                    inj.release_all()
                continue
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
    except KeyboardInterrupt:
        pass
    finally:
        try:
            inj.release_all()
        except Exception:
            pass
        print("\nexit", flush=True)


if __name__ == "__main__":
    main()
