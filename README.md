# Filee for iOS

基于开源项目 [KnifeLemon/Filee](https://github.com/KnifeLemon/Filee) 核心理念重写的 iOS 版离线文件转换器（SwiftUI）。

**选文件 → 圆环选格式 → 本地转换。** 文件永不上传。

## 功能

- **图片**：HEIC/JPG/PNG/TIFF/BMP 互转、质量/尺寸/灰度、GIF 逐帧、多图合成 PDF
- **PDF**：逐页导出图片、合并、压缩、**提取文字生成 DOCX/TXT、每页转 PPTX**
- **Office 文档**：DOCX/XLSX/PPTX/TXT/MD/HTML 互转 PDF/DOCX/XLSX/PPTX/TXT/MD/CSV（含 XLSX↔CSV）
- **音视频**：MP4/MOV/M4V 转码、M4A/CAF/WAV
- 批量并行转换、进度、预览分享、"只显示适合当前文件的格式"圆环、设置
- 全程离线（Office 转换用自研 OOXML 读写 + 系统框架，不依赖外部引擎）

## 构建 IPA

**先看 [`安装指南.md`](安装指南.md)。** 摘要：

- 编译 iOS App 需要 macOS + Xcode（无 Mac 可用 GitHub Actions 云端编译）。
- 云端：把本目录推到 GitHub → Actions → 运行 `Build Filee IPA` → 下载 `Filee-ipa` artifact，解压得到**唯一产物 `Filee.ipa`**。
- Mac 本地：`bash scripts/build_local.sh` → 产出 `build/Filee.ipa`。
- **ipa 为 ad-hoc 签名**，供后续自签：用 Sideloadly / AltStore 以个人 Apple ID 重签名安装（7 天有效），或 Xcode 直接 Run。

## 技术栈

Swift 5.9 · SwiftUI · iOS 16+ · ImageIO · PDFKit · AVFoundation · ZIPFoundation · XMLParser · Core Graphics · Swift Concurrency

## 说明

本项目是对 Filee 交互理念的独立 iOS 实现，非官方移植。Office 转换是"内容级"抽取重排版，不 100% 还原复杂版式；老二进制格式（doc/xls/ppt）与 Apple 格式（pages/numbers/key）不支持。详见安装指南的"已知限制"。
