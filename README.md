# MicRouter

> 让小米蓝牙语音遥控器 2 Pro（配合 [SayAll](https://github.com/HD838A/remote-mic-app)）与电脑键盘 `Fn` 语音输入自动分流麦克风的轻量级 macOS 工具。  
> Lightweight macOS utility that automatically routes the system default microphone between Xiaomi Bluetooth Remote 2 Pro (via SayAll) and your regular microphone.

## 解决什么问题？

使用 SayAll + 微信输入法 / 豆包输入法 / Typeless 等“按住 `Fn` 语音输入”的工具时，通常会遇到两难：

- 如果输入法麦克风设为**固定虚拟麦（如 `MiRemoteV 2ch`）**：遥控器能用，但按键盘 `Fn` 说话时外接/内置麦克风没反应。
- 如果改用切换系统默认输入设备的方式：切换默认输入会触发 macOS CoreAudio 重建 `CADefaultDeviceAggregate`，导致 SayAll 的 `AVAudioEngine` 短暂回退到系统扬声器（出现爆音、扬声器短暂串音、开头约 1.4 秒吞字）。

**MicRouter v2.0 的做法（无切换音频桥接模式 · 默认推荐）**：
将 `MiRemoteV 2ch` 变成**统一语音输入总线**，**永远不修改 macOS 系统默认输入设备**：
- **你的设置**：macOS 系统默认输入保持在物理麦（USB 麦 / 内置麦 / AirPods）；微信输入法等语音输入工具的麦克风固定选 `MiRemoteV 2ch`。
- **按住遥控器语音键**：MicRouter 完全不干预 CoreAudio，SayAll 直出 `MiRemoteV 2ch` → **0 延迟、0 爆音、0 扬声器串音**。
- **按住电脑键盘 `Fn` 键**：MicRouter 通过底层双独立 CoreAudio `AudioUnit`（自动重采样 + 6ms 淡入淡出防爆音，内置 75ms 快捷键防误触），实时把你当前的系统默认物理麦桥接转发进 `MiRemoteV 2ch`；松手即停，平时零占用。
- **兼容模式**：菜单栏仍保留传统的「系统默认输入切换」模式，供不支持指定麦克风的输入工具使用。

## 特性

- **双形态，共享同一套核心引擎（零第三方依赖、纯原生 Swift）**：
  - **菜单栏 App（`MicRouter.app`）**：适合日常使用。支持状态显示、暂停/恢复、目标虚拟麦切换、延迟调节、开机自启（`SMAppService`），以及**隐藏菜单栏图标**（寸土寸金的菜单栏也能干干净净；需要再次显示时，重新打开 `MicRouter` 即可）。
  - **极客 CLI 模式（`mic-router`）**：无界面、可自定义 VID/PID/Usage、延迟、超时保护，支持通过 `LaunchAgent` 后台常驻运行。
- **多语言支持**：内置 **简体中文 / 繁體中文 / English / 日本語**，默认自动跟随系统语言，也支持在菜单栏内随时切换、即时生效。
- **安全防卡死**：
  - 启动时若发现上次异常退出导致系统卡在虚拟麦，自动恢复到可用物理麦克风。
  - 蓝牙断连、系统休眠、单次按住超时（默认 120s）均自动恢复原麦克风。
- **开箱即用的权限引导**：未授权时自动弹出原生引导窗口，支持一键跳转系统设置、**直接把窗口里的 App 图标拖进「输入监控」列表**，授权后自动检测并关闭窗口。
- **低权限要求**：仅需 macOS「输入监控（Input Monitoring）」权限，无需辅助功能权限，不监听键盘、不录音、不联网。

## 快速开始

需要 macOS 13+ 与 Xcode Command Line Tools（`xcode-select --install`）。

### 1. 菜单栏 App 模式（推荐）

#### 方式 A：通过 Homebrew 一键安装与管理（推荐）

```bash
# 首次使用可先信任个人 Tap（新版 Homebrew 如提示 untrusted）
brew trust nanoac/tap

# 安装（如需跳过首次 Gatekeeper 提示，可加 --no-quarantine）
brew install --cask nanoac/tap/mic-router
open /Applications/MicRouter.app

# 升级 / 重装修复
brew upgrade --cask nanoac/tap/mic-router
brew reinstall --cask nanoac/tap/mic-router

# 卸载（自动退出正在运行的进程；加 --zap 可一并清理偏好设置与日志）
brew uninstall --cask nanoac/tap/mic-router
brew uninstall --cask --zap nanoac/tap/mic-router
```

> 提示：彻底卸载（`--zap`）后，如需连同系统「输入监控」里的授权记录一起清掉，可执行 `tccutil reset ListenEvent com.microuter.app`。

#### 方式 B：从源码构建安装

```bash
make install-app
open /Applications/MicRouter.app
```

首次启动时会自动弹出三步权限引导窗口，点击 **「打开『输入监控』设置」** 开启 `MicRouter` 开关并按提示「退出并重新打开」即可生效。

- **隐藏菜单栏图标**：点击菜单栏图标 →「隐藏菜单栏图标…」。隐藏后程序继续在后台静默运行。
- **重新显示图标**：在 Spotlight / Raycast 或 `/Applications` 中再次打开 `MicRouter` 即可恢复图标并弹出菜单。

### 为什么需要「输入监控」与「麦克风」权限？

这里是 MicRouter 所需的全部权限与严格隐私边界：

1. **输入监控（Input Monitoring）**：
   - 小米蓝牙语音遥控器 2 Pro 在 macOS 中被识别为蓝牙 HID 外设；键盘 `Fn` 按键也需要监听 `flagsChanged` 修饰键状态以区分“遥控器”和“键盘 `Fn`”。
   - 在 [`Sources/Core/RemoteHIDMonitor.swift`](Sources/Core/RemoteHIDMonitor.swift) 与 [`Sources/Core/KeyboardFnMonitor.swift`](Sources/Core/KeyboardFnMonitor.swift) 中，只判断遥控器语音键与独立 `Fn` 键的按下/松开状态，不记录任何打字内容。
2. **麦克风（Microphone，仅音频桥接模式需要）**：
   - 仅在你**按住电脑键盘 `Fn` 说话时**短暂打开物理麦，通过底层 CoreAudio [`Sources/Core/AudioBridge.swift`](Sources/Core/AudioBridge.swift) 实时转发到本地虚拟麦 `MiRemoteV 2ch`，松手即立刻释放设备。待机和按遥控器时完全不开启麦克风。
3. **100% 开源可审计**：纯原生 Swift 编写，零第三方依赖、不录音、不落盘、不联网、不收集任何数据。

### 2. 极客 CLI 模式

也可以通过 Homebrew 直接安装并用 `brew services` 托管后台常驻：

```bash
brew install nanoac/tap/mic-router
brew services start nanoac/tap/mic-router    # 开机自启
brew services restart nanoac/tap/mic-router  # 重启修复
brew services stop nanoac/tap/mic-router     # 停止
```

或从源码编译运行：

```bash
make cli

# 查看所有音频输入设备与自动检测到的 SayAll 虚拟麦
./build/mic-router --list-devices

# 前台运行（默认自动适配 SayAll 虚拟麦与 0.5s 恢复延迟）
./build/mic-router

# 自定义参数运行
./build/mic-router --remote-uid MiRemoteV2ch_UID --delay 0.4 --max-hold 90

# 一键安装为后台 LaunchAgent（开机自启）
make install-cli

# 卸载 LaunchAgent
make uninstall-cli
```

查看全部命令行选项：

```bash
./build/mic-router --help
```

## 项目结构

```text
Sources/
├── Core/
│   ├── AudioDeviceManager.swift   # CoreAudio 设备枚举、SayAll 配置读取、物理麦智能回退
│   ├── RemoteHIDMonitor.swift     # IOHIDManager 硬件按键监听与热插拔
│   └── MicRouterEngine.swift      # 切换状态机与防卡死保护
├── App/
│   ├── Localization.swift         # 多语言支持（简体中文 / 繁體中文 / English / 日本語）
│   └── main.swift                 # 轻量原生菜单栏 App（支持隐藏图标与 SMAppService 自启）
└── CLI/
    └── main.swift                 # 极客命令行版本
scripts/
├── build-app.sh                   # 构建并签名 MicRouter.app
└── install-launchagent.sh         # 安装/卸载 CLI LaunchAgent
```

## License

[MIT](LICENSE)
