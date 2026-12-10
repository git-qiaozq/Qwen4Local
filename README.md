# Qwen4Local · Qwen4 本地服务

一个 macOS 菜单栏应用：一键在 Apple Silicon Mac 上部署 [Qwen4-35B-A3B](https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF) 本地模型，提供 OpenAI 兼容 API。

> 作者：智昊（[@cnzhihao](https://github.com/cnzhihao)） · 官网：[fhxqtech.com](https://fhxqtech.com) · License: MIT

![icon](assets/icon-white-emerald.png)

## 功能

- **硬件检测 + 自动选档**：读取芯片与统一内存，按内置规则推荐量化版本（Q6/Q4/Q3/IQ2）
- **一键下载部署**：从 ModelScope 国内镜像下载 GGUF 权重（断点续传、实时进度），自动校验并启动
- **双服务架构**：主服务（256K 上下文，供主 agent）+ 子服务（128K，供子 agent），独立启停互不踩缓存
- **OpenAI 兼容**：同时支持 Chat Completions / Responses / Anthropic Messages 三种接口
- **菜单栏常驻**：Q4 logo 三态显示运行状态，可随时启停；退出 App 会停止主/子推理服务并释放内存
- **高级设置**：上下文长度、端口、GPU 层数、Flash Attention、KV Cache 量化均可调

## 硬件要求

- Apple Silicon（M 系列芯片）
- 统一内存 ≥ 24GB（推荐 48GB+）
- 磁盘空闲 ≥ 40GB（模型权重）

## 使用

1. 打开 App，自动检测硬件并推荐量化版本
2. 点击「下载并部署」——首次会自动准备 llama.cpp 与 modelscope 工具
3. 部署完成或再次打开 App 时，默认只启动主服务。需要子服务时，在菜单栏选择「启动 子服务」，或在服务面板的子服务一栏点击「启动」
4. 复制 Base URL / API Key / 模型 ID 到任意 OpenAI 兼容客户端

默认接口：

| 服务 | Base URL | 上下文 | 用途 |
|---|---|---|---|
| 主服务 | http://127.0.0.1:8080/v1 | 256K | 主 agent / 日常对话 |
| 子服务 | http://127.0.0.1:8081/v1 | 128K | 子 agent 并行任务 |

## 从源码构建

```bash
swiftc -O -framework AppKit Qwen4App.swift -o Qwen4Local
mkdir -p Qwen4Local.app/Contents/{MacOS,Resources}
cp Qwen4Local Qwen4Local.app/Contents/MacOS/
cp AppIcon.icns q4-status-on.png q4-status-off.png Qwen4Local.app/Contents/Resources/
cp Info.plist Qwen4Local.app/Contents/
codesign --force --deep --sign - Qwen4Local.app
```

依赖：macOS 13+、Xcode Command Line Tools（swiftc）。首次部署会自动安装 modelscope 并下载权重。

## 致谢

- [llama.cpp](https://github.com/ggml-org/llama.cpp) — 推理引擎
- [unsloth](https://huggingface.co/unsloth) — GGUF 动态量化权重
- [ModelScope](https://modelscope.cn) — 国内下载镜像

## License

[MIT](LICENSE) © 2026 智昊 (@cnzhihao) · fhxqtech.com
