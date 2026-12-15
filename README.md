# 随声字幕 LiveSub

随声字幕是一款 iPhone 和 iPad 实时字幕应用。系统授权后，它从其他 App 的数字音频中识别对白并在设备端翻译成简体中文。支持英语、日语、韩语和俄语，可自动判断语言，也可手动指定。

字幕可显示为 Safari 视频网页上的透明叠字、跨 App 的系统画中画，或应用内字幕。可以选择中文、双语或原文，并调节字幕样式和字号。画中画窗口的位置、大小和底色由系统控制。

## 编译与安装

- 开发环境为 Xcode 27.0 和 iOS 27 SDK。目标设备需运行 iOS 27 或 iPadOS 27 及以上版本。
- 工程使用 Apple 系统框架。识别与翻译资源由设备系统管理，首次使用时按应用和系统提示准备所需语种。
- 将 GitHub 源码下载或克隆到 Mac，打开 `LiveSub.xcodeproj`。连接 iPhone 或 iPad，完成配对并按系统提示启用开发者模式。
- 在 **Signing & Capabilities** 为 **LiveSub** 和 **LiveSubSafari** 选择同一个开发团队，由 Xcode 管理签名。如果默认 Bundle Identifier 无法注册，改写 `Config/LiveSub.xcconfig` 中的 `LIVESUB_BUNDLE_ID`。主应用、Safari 扩展和共享钥匙串组都从该设置派生。
- 在 Xcode 选择 **LiveSub** 方案和目标设备，然后点 **Run**。公开工程使用 Release 配置。

## 开始字幕

1. 打开随声字幕，选择对白语言、字幕语言和显示位置。
2. 点「开始字幕」。按系统提示授权共享整个屏幕，随后切到视频 App 播放。
3. 使用 Safari 透明字幕时，先在设备的「设置 → App → Safari 浏览器 → 扩展 → 随声字幕」启用扩展，再从播放页的 Safari 菜单选择「随声字幕」。使用其他视频 App 时，在随声字幕中选择「系统画中画」。
4. 播放结束后，回到应用点「停止」。

应用仅处理系统授权提供的数字音频，语音识别和翻译在设备端运行。字幕与原始音频不会由应用上传或写入文件。受系统或内容保护限制，部分片源可能无法提供可采集的音频。

## 许可证

Copyright © 2026 liubaobao992-ai. 本项目采用 GNU General Public License v3.0。见 [LICENSE](LICENSE)。
