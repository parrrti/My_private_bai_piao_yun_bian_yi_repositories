# ScreenTouch

手机 LiDAR + 摄像头对着电脑屏幕 → 手指碰到屏幕就算触摸，通过 Wi‑Fi 发给电脑，电脑当成系统原生触摸屏。

- **手机端**（iPhone Pro，带 LiDAR）：ARKit 深度 + Vision 手部关键点，检测指尖到屏幕平面的距离，算屏幕坐标，UDP 发送。
- **电脑端**（Arch Linux）：Python 收 UDP，通过 uinput 建一个多点触摸屏设备（系统原生触摸事件，支持单指/双指/可配置最多 10 指）。

## 电脑端

```bash
cd server
python3 screen_touch_server.py --width 2880 --height 1800 --port 5055 --verbose
```

依赖：`python-evdev`（已装）。屏幕分辨率改成你实际的即可。

## 手机端构建

Arch 没有 Xcode，用 GitHub Actions（macos-14 机器）编未签名 IPA：

1. 推送到 GitHub 仓库后 Actions 自动跑 `Build unsigned IPA`，下载 artifact 里的 `ScreenTouch.ipa`。
2. 用 AltStore / SideStore 之类自签名安装到 iPhone Pro。
3. 首次安装要信任开发者证书。

## 使用

1. 手机和电脑同一 Wi‑Fi。手机 App 点「设置」，填电脑 IP（当前是 `192.168.1.186`）和端口 `5055`。
2. 手机支在能拍全电脑屏幕的位置，点「标定屏幕」，再按提示依次点**屏幕四角**：左上 → 右上 → 左下 → 右下。
3. 标定后手指移到屏幕上，指尖贴到屏幕就会触发触摸，屏幕上的青圈是识别到的落点。
4. 在设置里可调「碰到/离开阈值」和最多手指数。

## 文件

- `server/screen_touch_server.py` — 电脑端
- `ios/ScreenTouch/` — iPhone 端（xcodegen 工程）
- `.github/workflows/build-ipa.yml` — 云构建

