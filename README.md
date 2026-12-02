# MacSearch

轻量级 macOS 本地文件快速搜索工具，基于 SwiftUI 原生开发，支持自定义全局快捷键一键唤起。

## 功能特点

- 原生 SwiftUI 界面，启动与检索响应迅速
- 支持实时文件名搜索与结果排序（按最新修改时间优先等）
- 支持自定义全局快捷键唤起搜索窗口
- Universal Binary，同时原生支持 Apple Silicon (arm64) 与 Intel (x86_64)

## 系统要求

- macOS 14.0 (Sonoma) 及以上

## 下载安装

1. 前往本仓库的 [Releases](../../releases) 页面下载最新的 `MacSearch-macOS.zip`。
2. 解压后将 `MacSearch.app` 拖入「应用程序（Applications）」文件夹即可使用。
3. 首次打开如遇系统提示未验证开发者，可在「系统设置 → 隐私与安全性」中点击「仍要打开」。

## 从源码构建

需要已安装 Xcode Command Line Tools（Swift 6）：

```bash
./build.sh
```

构建完成后会在当前目录生成 `MacSearch.app` 与 `MacSearch-macOS.zip`。

## License

[MIT](LICENSE)
