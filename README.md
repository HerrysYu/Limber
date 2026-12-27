# 顺手（Limber）

macOS 上的语音桌面助手。你说要做什么，它看着屏幕替你动手；你随时插话，或者碰一下鼠标，它就停下来让开。

> **In English:** Limber is a voice-driven desktop assistant for macOS. You talk, it watches your screen and operates the Mac for you. Speak up or touch the mouse and it stops and gives way. The interface and docs are in Chinese. Very early; read the warnings below before running it.

![桌面上的样子](design/01-桌面.png)

<sub>这是设计稿，不是实拍。</sub>

## 先看这个

这是很早期的版本，2026 年 12 月 27 日才第一次真的用起来，只在一台 M2 Max、macOS 26.6 上试过。能用，也会出错。

- **它能在你的 Mac 上跑任何终端命令和 Python，不先问你，也没有沙盒。** 别在放着重要东西又没有备份的机器上用。
- **开着的时候，麦克风的声音和主屏幕的画面会实时传给 OpenAI。** 不想被看到的应用，加进设置里的“不看名单”。
- **花的是你自己的钱。** 语音加画面每分钟约 $0.07，操作模型另算。设置里有每日上限，默认 $5，到了就收工。
- 在界面上发送、付款、删除、覆盖文件之前，它会弹出卡片等你点头。从终端做的不会问。
- 密码框里的内容它不读。但它打字时不检查光标是不是停在密码框里，密码请自己输。

## 跑起来

要准备：

- Apple 芯片的 Mac，macOS 14 或更新
- Xcode（开发时用的是 27.3）
- 一张代码签名证书。在 Xcode 里登录 Apple ID，就能生成一张 Apple Development 证书
- OpenAI API key，账号要能用 `gpt-live-1.2` 和 `gpt-6-luna`

```bash
git clone https://github.com/HerrysYu/Limber.git
cd Limber
scripts/pack.sh "Apple Development"
open dist/顺手.app
```

第一次打包要写明用哪张证书，之后直接跑 `scripts/pack.sh`。证书要固定：系统按签名认应用，签名一变，三项权限都得重给。

第一次打开会带你给权限（辅助功能、屏幕录制、麦克风）、填 key。key 只存在这台 Mac 的钥匙串里，也可以用 `scripts/save-key.sh` 从终端存。

## 怎么用

它待在菜单栏里，没有主窗口。

- **⌃⌥S** 开始，再按一次收工
- 直接说，比如“打开备忘录，新建一条，标题写今天的日期”
- 做到一半可以改口，也可以伸手去动鼠标，它会停下
- **连按两次 Esc**，立刻停手
- 不方便说话，点菜单栏图标，打字也行

## 怎么做的

GPT-Live-1.2 负责听和说；GPT-6 Luna 决定每一步做什么，用 Responses delegation 托管；本地程序是身体、眼睛和幕后，也管打断。

| 文件夹 | 是什么 |
| --- | --- |
| `Sources/Core` | 纯逻辑：动作、路线、确认规则、计费、协议 |
| `Sources/Operator` | 任务管家：接模型的调用，管版本、打断和确认 |
| `Sources/Body` | 身体：鼠标、键盘、剪贴板，以及发现你伸手 |
| `Sources/Perception` | 眼睛：录屏、过程拼图、用无障碍读界面 |
| `Sources/Voice` | 声音和连接：WebRTC、实时画面、听你开口 |
| `Sources/Shell` | 幕后：终端和 Python |
| `Sources/App` | 界面，以及把上面几块接起来 |
| `Spikes` | 写应用之前用来验证想法的脚本，会联网、会花钱 |

想知道为什么这么做，看 [方案](docs/方案.md)、[接口](docs/接口.md) 和 [验证结论](docs/验证结论.md)。还没在真机上试过的，见 [还没写的](docs/还没写的.md)。

## 测试

```bash
scripts/test.py
```

不联网，不动你的鼠标，也不用给权限。模型、桌面、录屏和麦克风都是假的，所以测试全过不等于真机上没问题。

## 许可证

[MIT](LICENSE)。依赖 [stasel/WebRTC](https://github.com/stasel/WebRTC) 的预编译包，它有自己的许可证。
