# Trama

[![Platform](https://img.shields.io/badge/Platform-iOS_18.0%2B-black?style=flat-square&logo=apple)](https://developer.apple.com/ios/)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)
[![CI](https://github.com/Reylumina/Trama/actions/workflows/ci.yml/badge.svg)](https://github.com/Reylumina/Trama/actions/workflows/ci.yml)
[![Release Unsigned IPA](https://github.com/Reylumina/Trama/actions/workflows/release-ipa.yml/badge.svg)](https://github.com/Reylumina/Trama/actions/workflows/release-ipa.yml)

**Trama** 是一款原生 iOS 长篇小说写作应用，核心包含叙事档案、端侧多字段检索与三层缓存上下文编排。仓库的 `Muse/` 目录同时维护面向短篇创作的独立应用 **[Muse](Muse/README.md)**，专注灵感对话、正文召回与纯正文阅读。

---

## 1. 创作与叙事

![创作与叙事流程](assets/architecture-loop.svg)

创作台以「采纳正文」作为世界状态更新的分界：

- **流式续写与多版本**：支持流式生成正文、独立折叠思考过程与同轮多版本切换；未采纳的草稿不写入世界状态。
- **顶栏快捷模型控制**：在创作台顶栏切换服务商、拉取模型，并调整思考强度与采样温度。
- **采纳提交与回滚**：采纳正文后记录剧情节点并在后台抽取增量状态；撤销、重做或撤回对话时同步回滚。
- **选区改写**：改写选区时自动带入前后文、在场档案与仿写模板，并同步更新正文偏移。
- **视角与场次隔离**：续写、选区改写与剧情推演均遵循当前视角角色的限知范围，遮蔽未公开秘密，按场次边界隔离前场正文。
- **语料收集与文风提炼**：支持全局共享语料库管理，以及按本书正文自动提炼仿写模板与代表性节选。
- **剧情推演与文风检查**：支持按需生成多条候选剧情走向，以及本地旁白节奏检查。

---

## 2. 上下文编排与检索

![上下文编排与工具检索](assets/architecture-context.svg)

上下文按更新频率分为三层，兼顾长篇连贯性与前缀缓存命中率：

- **`Tier 0`（静态前缀）**：全局预设、启用技能、去 AI 味规范、仿写模板与常驻世界观。
- **`Tier 1`（历史对话）**：`ReFold` 按步长与低水位可逆折叠历史轮次，保护前缀缓存。
- **`Tier 2`（动态工作区）**：卷纲脉络、本地检索片段、在场档案状态、当前场次正文、文风示范、视角约束与尾部风格锚定。
- **端侧检索**：内置内存多字段 BM25F 检索引擎与中文分词，本地召回早期正文、离场档案与历史事件；另提供默认关闭的只读查前文工具开关。

---

## 3. 世界工作台、阅读与存储

![世界工作台与分文件加密存储](assets/architecture-storage.svg)

- **世界工作台**：分为「档案 / 剧情 / 文风」三栏，管理人物、地点、物件、世界观四类档案，以及线性剧情时间线、伏笔追踪与仿写模板。支持全书同步、离线记忆检查与书架平行分支。
- **阅读**：支持分层章节识别、全文搜索与书签，内置燕麦暖纸、晨雾瓷白、松烟青纸三套纸感主题及对应深色模式。
- **用量统计**：本地按日与按模型记录 Token 消耗及缓存命中率，在设置页展示趋势与构成。
- **本地加密与归档**：正文分页与叙事档案使用 `AES-256-GCM` 加密存储，主密钥与 API Key 存入系统 Keychain，支持 JSON 存档与常见编码 `.txt` 导入导出。

---

## 4. 模型服务商

支持配置多个服务商实例，可为「世界更新」指定独立轻量模型。思考档位按协议与 `/models` 返回的能力自动匹配，后台结构化任务自动关闭思考：

| 服务商 | 接口协议 | 说明 |
|---|---|---|
| DeepSeek | Chat Completions | 思维链分流与缓存命中统计 |
| Claude | Anthropic Messages (`/v1/messages`) | Adaptive Thinking（`output_config.effort`）与双缓存断点 |
| Gemini | Gemini REST (`/v1beta`) | `thinkingConfig.thinkingLevel` 与隐式缓存统计 |
| OpenRouter | Chat Completions | 统一 `reasoning` 路由与 `/models` 推理能力识别 |
| 自定义服务商 | Chat Completions / Responses / Anthropic Messages | 内置主流端点预设（OpenAI、Kimi、智谱 Z.ai、通义千问、MiniMax、腾讯混元、Ollama Cloud、OpenCode Go、Command Code、OpenDesign），支持本地免 Key 服务 |

---

## 5. 项目结构

```text
.github/workflows/ ci.yml（Linux TramaCore 测试 + 模拟器编译与 SelfCheck）、release-ipa.yml（未签名 IPA 打包）
assets/            架构图 SVG
Packages/TramaCore/ 共享纯 Swift 6 后端包（6 模块，零 UIKit/SwiftUI 依赖，含 87 项纯 Swift Testing 单元测试）：
  Sources/
    CoreTextKit/       BM25F、章节扫描、分词、中文分句裁剪与模板引擎
    CoreModelKit/      共享值类型、Codable 包装、JSONValue、分页与 Token 用量账本
    CoreContextKit/    ReFold 滑窗、Think 标签流分割、Token 估算与正文切段（WorldDigest）
    CoreLLMKit/        统一 HTTP 传输、四端协议编解码、思考能力解析、上游元数据缓存与模型目录
    CoreRecallKit/     Muse 场景级正文召回索引与只读查阅工具
    CoreNarrativeKit/  长篇叙事账本、剧情图、两阶段增量解析、只读回查工具、文风提炼、视角盲区过滤、审计与文风检查
  Tests/TramaCoreTests/ 覆盖全部 6 个模块的 13 个 Swift Testing 套件（带 @Tag 分层）
Shared/            Trama 与 Muse 共用的 iOS 平台壳层与通用 UI（URLSession/UIKit 适配、加密存储底座、纸感设计系统、共享界面）
App/               应用入口、根导航、平台适配器注册与署名
SelfCheck/         iOS 宿主集成自检（仅 Debug；覆盖加密落盘、归档、Session/Store 与提示词装配）
Features/          Corpus、Library、Reader、Settings、Universe、World、Writer
Core/
  Archive/         JSON 存档编解码与恢复
  Design/          Trama 专属 Markdown 排版视图
  Models/          项目、语料库、对话、设置与宇宙模型
  Narrative/       需要平台 IO / 协调 / 提示词装配的叙事壳层（Ledger / Context / Sync / Tools）
  Prompts/         提示词模板、Tier 0 统一装配与文风提炼
  Store/           全局状态、增量索引与 Session/（单书会话、正文、对话与叙事协调器）
Muse/              独立短篇写作应用（详见 Muse/README.md）
script/            架构守卫、设计/表述检查与 WSL Swift 6 校验脚本
Taskfile.yml       统一本地校验与测试入口
Trama.xcodeproj/
Info.plist
```

---

## 6. 构建、测试与安装

- **环境要求**：iOS 18.0 及以上（iOS 26 启用 Liquid Glass）、Xcode 16.0 及以上，无第三方依赖。
- **本地校验（WSL2 Ubuntu + Swift 6）**：
  ```bash
  task test        # 运行 Packages/TramaCore 单元测试（含 -warnings-as-errors）
  task lint        # 运行 Trama & Muse 架构/设计/表述严格检查与 WSL swiftc -parse
  task typecheck   # 运行核心包单测与 Trama/Muse 全量非 UI 代码真 swiftc -typecheck
  task check:all   # 一键运行 lint + typecheck
  ```
- **模拟器编译（macOS）**：
  ```bash
  git clone https://github.com/Reylumina/Trama.git
  cd Trama
  xcodebuild -project Trama.xcodeproj -scheme Trama \
    -destination 'generic/platform=iOS Simulator' build
  ```
  编译 Muse：
  ```bash
  xcodebuild -project Muse/Muse.xcodeproj -scheme Muse \
    -destination 'generic/platform=iOS Simulator' build
  ```
- **未签名安装包**：`.github/workflows/release-ipa.yml`（按 `target` 选择 `all` / `trama` / `muse`）构建 `Trama-unsigned.ipa` 与 `Muse-unsigned.ipa`，可通过 AltStore、SideStore、Sideloadly 或 TrollStore 安装。

---

## 署名与许可证

- 早期原型架构参考 Android 版 **Frthink v0.8.236**（原作者 **Fr33**）。
- 本仓库原创 iOS 代码与文档基于 [MIT License](LICENSE) 开源。
