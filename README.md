# HP Engage 6.6 英寸显示器 macOS 点亮 + HiDPI + 触控 + 开机自启完整方案

本方案用于在 **macOS（Apple Silicon M 系列 / Intel）** 上点亮 **HP Engage 6.6" Customer Facing Display**（惠普 6.6 寸收银/客显屏），实现 **1440 × 720 HiDPI 高清显示**、**原生多点触控**以及**无外接显示器（Headless Mac mini）开机自动连接**。

---

## 一、硬件信息与原理

| 项目 | 参数 |
|---|---|
| 显示芯片 | Magic Control Technology (MCT) Trigger 6 (`T6-688SL`) |
| 显示 USB ID | `VID 0x03f0 / PID 0x0182`（`HP Engage 6.6" USB Controller`） |
| 触控 USB ID | `VID 0x03f0 / PID 0x0282`（`HP Engage 6.6" Touch`，标准 HID Multi-Touch） |
| 原生分辨率 | **1440 × 720**（物理面板 720 × 1440 @ 60Hz，横置旋转 90°） |
| 传输方式 | IOKit USB Bulk OUT 硬件 JPEG 压缩（Trigger 6 硬件解码 + 三缓冲，**满速 60 FPS**，单帧 ~7 ms；无需内核扩展、无需关闭 SIP） |

**工作原理**：
1. 通过 **BetterDisplay** 创建 2:1 比例虚拟显示器 `HP Engage 6.6`，默认开启 **1440 × 720 HiDPI**（2880 × 1440 2x 超采样渲染）。
2. `HP66Display.app` 通过 **ScreenCaptureKit** 以 60Hz 捕获虚拟屏画面，经 Apple Accelerate (`vImage`) 旋转并硬件编码为高质量 JPEG（q=0.88，单帧约 100–200 KB），通过 USB Bulk 推送至 Trigger 6 芯片硬件解码显示（支持 `--raw` 切换无损 BGR24，`--quality` 调整画质）。
3. 同时通过 **IOHIDManager** 监听 `03f0:0282` 触控板报告（ReportID 5，坐标 `0..1439 × 0..719`），实时映射为该显示器区域内的点击、拖动与双指滚动。

---

## 二、仓库目录说明

- `release/HP66Display.app.zip`：预编译好的 macOS（Apple Silicon arm64）应用程序包，可直接安装使用。
- `install.sh`：一键安装与配置脚本（自动安装 App、创建 BetterDisplay 虚拟屏、写入开机自启 LaunchAgent）。
- `src/`：完整驱动源码（`Trigger6USB.c/h`、`BridgingHeader.h`、`main.swift`、`TouchInput.swift`）。
- `Makefile`：本地重新编译脚本（Intel Mac 或自定义修改后运行 `make app`）。

---

## 三、快速部署步骤

### 前置条件
1. 将 HP Engage 6.6 寸显示器通过 USB 线连接到 Mac。
2. 安装并运行 **BetterDisplay**（`/Applications/BetterDisplay.app`）。

### 第一步：克隆仓库并运行一键安装脚本

```bash
git clone https://github.com/zxxz31/hp-engage-66-display-macos.git
cd hp-engage-66-display-macos
chmod +x install.sh
./install.sh
```

脚本会自动完成：
1. 解压并安装 `HP66Display.app` 到 `/Applications/HP66Display.app` 并执行本地签名；
2. 通过 BetterDisplay CLI 创建并连接 `HP Engage 6.6` 虚拟屏（1440 × 720 HiDPI）；
3. 安装开机自启项 `~/Library/LaunchAgents/com.local.hp66display.plist` 并立即启动。

> 如果目标 Mac 是 **Intel 芯片**，请先执行 `make app` 重新编译，再运行 `./install.sh`。

### 第二步：在系统设置中完成 3 项一次性授权
1. **隐私与安全性授权**（`系统设置 → 隐私与安全性`）：
   - **录屏与系统录音**：点 `+` 添加并勾选 `/Applications/HP66Display.app`
   - **辅助功能**：点 `+` 添加并勾选 `/Applications/HP66Display.app`
2. **BetterDisplay 开机自启**：
   - 在 BetterDisplay 设置中勾选 **登录时启动（Start at login）**。
3. **无外接显示器（Headless Mac mini）自动登录**：
   - 如不打算配主显示器，在 `系统设置 → 用户与群组 → 自动登录` 中选择你的账户（需先关闭 FileVault）。
   - 授权完成后重启生效，或执行以下命令立即重载服务：
     ```bash
     launchctl kickstart -k "gui/$(id -u)/com.local.hp66display"
     ```

---

## 四、常用参数微调

编辑 `~/Library/LaunchAgents/com.local.hp66display.plist` 中的 `ProgramArguments`：
- **画面上下颠倒**：将 `--rotate` 后的 `90` 改为 `270`。
- **触控方向反了 180°**：在参数列表中增加 `<string>--touch-flip</string>`。
- **修改后生效**：
  ```bash
  launchctl bootout "gui/$(id -u)/com.local.hp66display" 2>/dev/null
  launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.local.hp66display.plist
  ```
- **查看运行日志**：
  ```bash
  cat /tmp/hp66display.log
  ```

---

## 五、常见问题排查

- **开机或重启后屏幕显示纯绿色**：说明 USB 背光已点亮，但 `HP66Display.app` 尚未获得「录屏与系统录音」权限（或重新编译签名后需重新勾选）。在 `系统设置 → 隐私与安全性 → 录屏与系统录音` 中移除并重新添加勾选 `/Applications/HP66Display.app`，等待 5 秒即可自动恢复。
- **画面模糊、字非常小**：检查 `系统设置 → 显示器` 或 BetterDisplay，确认分辨率不是 `2880 × 1440 (LoDPI)`，切换回 `1440 × 720 (HiDPI)` 或更低逻辑分辨率的 HiDPI 模式即可。
- **触摸屏无法点击**：在 `系统设置 → 隐私与安全性 → 辅助功能` 中，将 `/Applications/HP66Display.app` 取消勾选再重新勾选（重新编译签名后需重新授权一次）。

---

## 六、从源码重新编译（可选）

需要已安装 Xcode Command Line Tools（`xcode-select --install`）：

```bash
make app
```
