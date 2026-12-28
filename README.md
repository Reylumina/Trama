# Trama

[![Platform](https://img.shields.io/badge/Platform-iOS_18.0%2B-black?style=flat-square&logo=apple)](https://developer.apple.com/ios/)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)

**Trama** 是原生 iOS 长篇小说写作应用，内置叙事档案、端侧多字段检索与三层缓存上下文。仓库下的 `Muse/` 是独立的短篇写作应用 **[Muse](Muse/README.md)**，只含灵感对话、正文召回与纯正文阅读。

---

## 1. 创作与叙事

![创作与叙事流程](assets/architecture-loop.svg)

创作台只在「采纳正文」时写入世界状态：

- **流式续写与多版本**：正文逐字流式输出，思考过程独立折叠。同一轮可切换多个版本，未采纳的草稿不入档案。
- **顶栏模型控制**：在顶栏直接切换服务商、拉取模型列表，微调思考档位与采样温度。
- **采纳提交与回滚**：采纳正文后写入剧情节点，后台异步抽取增量状态；撤销、重做或撤回对话时联动回滚。
- **选区改写**：改写选区时带入上下文、在场档案与仿写模板，改完同步修正正文偏移。
- **视角与场次隔离**：续写、改写与剧情推演遵循当前视角角色的已知范围，遮蔽未公开信息，并按场次界线隔开前场正文。
- **语料与文风提炼**：管理跨书共享语料库，也能从当前书稿提炼仿写模板与代表节选。
- **剧情推演与文风检查**：按需推演多条后续走向，本地核查旁白节奏。

---

## 2. 上下文编排与检索

![上下文编排与工具检索](assets/architecture-context.svg)

上下文按变动频率分为三层，长篇连贯与前缀缓存并重：

- **`Tier 0`（静态前缀）**：全局预设、启用技能、去 AI 味规则、仿写模板与常驻世界观。
- **`Tier 1`（历史对话）**：`ReFold` 按步长与低水位可逆折叠旧轮次，维持前缀缓存稳定。
- **`Tier 2`（动态工作区）**：卷纲脉络、本地检索片段、在场档案、当前场次正文、文风示范、视角约束与尾部风格锚定。
- **端侧检索**：内置内存多字段 BM25F 引擎与中文分词，本地召回早期正文、离场档案与历史事件。只读查前文工具默认关闭，按需开启。

---

## 3. 世界工作台、阅读与存储

![世界工作台与分文件加密存储](assets/architecture-storage.svg)

- **世界工作台**：分「档案 / 剧情 / 文风」三栏，管理人物、地点、物件与世界观，维护线性剧情时间线、伏笔与仿写模板，并带全书同步、离线记忆检查与平行分支。
- **阅读**：分层识别章节，带全文搜索与书签；内置燕麦暖纸、晨雾瓷白、松烟青纸三套纸感主题及深色模式。
- **用量统计**：本地按日、按模型统计 Token 消耗与缓存命中率，在设置页呈现趋势与构成。
- **本地加密与归档**：正文分页与叙事档案用 `AES-256-GCM` 加密保存，主密钥与 API Key 存入 Keychain；可导入导出 JSON 存档及常见编码 `.txt` 文件。

---

## 4. 模型服务商

可配置多个服务商实例，并为「世界更新」指定独立轻量模型。思考档位随协议与 `/models` 元数据自动匹配；后台结构化任务默认关闭思考：

| 服务商 | 接口协议 | 说明 |
|---|---|---|
| DeepSeek | Chat Completions | 思维链分流与缓存命中统计 |
| Claude | Anthropic Messages (`/v1/messages`) | Adaptive Thinking（`output_config.effort`）与双缓存断点 |
| Gemini | Gemini REST (`/v1beta`) | `thinkingConfig.thinkingLevel` 与隐式缓存统计 |
| OpenRouter | Chat Completions | 统一 `reasoning` 路由与 `/models` 推理档位识别 |
| 自定义服务商 | Chat Completions / Responses / Anthropic Messages | 内置主流端点预设（OpenAI、Kimi、智谱 Z.ai、通义千问、MiniMax、腾讯混元、Ollama Cloud、OpenCode Go、Command Code、OpenDesign），兼容本地免 Key 服务 |

---

## 5. 项目结构

```text
.github/workflows/ ci.yml（Linux 单测与静态检查 + 模拟器编译与 SelfCheck）、release-ipa.yml（未签名 IPA 打包）
assets/            架构图 SVG
Packages/TramaCore/ 共享纯 Swift 6 核心包（6 模块，无 UIKit/SwiftUI 依赖，177 项 Swift Testing 单元测试）：
  Sources/
    CoreTextKit/       BM25F、章节扫描、分词、中文分句裁剪与模板引擎
    CoreModelKit/      共享值类型、Codable 包装、JSONValue、分页与 Token 账本
    CoreContextKit/    PromptPrimitives、ReFold 滑窗、Think 标签流分割、Token 估算与 WorldDigest
    CoreLLMKit/        统一 HTTP 传输、四协议编解码、思考档位解析、远端元数据缓存与模型目录
    CoreRecallKit/     Muse 提示词装配、场景级正文召回、索引缓存与只读工具
    CoreNarrativeKit/  长篇叙事账本、剧情图、提示词装配、三段式编排、剧情推演、文风提炼、增量解析与回查工具
  Tests/TramaCoreTests/ 覆盖 6 个模块的 16 个 Swift Testing 套件（带 @Tag 分层）
Shared/            Trama 与 Muse 共用的 iOS 平台适配、加密存储、纸感设计系统与通用界面
App/               应用入口、根导航、平台适配器注册与署名
SelfCheck/         47 项 iOS 宿主集成自检（仅 Debug，异步并发 SelfCheckRunner）
Features/          Corpus、Library、Reader、Settings、Universe、World、Writer
Core/
  Archive/         JSON 存档编解码与恢复
  Design/          Trama 专属 Markdown 排版视图
  Models/          项目、对话与设置
  Narrative/       含平台 IO 与任务调度的叙事适配层（Ledger / Context / Sync / Tools）
  Store/           全局状态、增量索引与 Session/（单书会话、正文、对话与叙事协调器）
Muse/              独立短篇写作应用（详见 Muse/README.md）
script/            架构守卫、设计检查、表述检查与 Linux/WSL Swift 6 校验脚本
Taskfile.yml       本地校验与测试入口
Trama.xcodeproj/
Info.plist
```

---

## 6. 构建、测试与安装

- **环境要求**：iOS 18.0 及以上（iOS 26 启用 Liquid Glass）、Xcode 16.0 及以上，无第三方依赖。
- **本地校验（WSL2 Ubuntu + Swift 6）**：
  ```bash
  task test        # 运行 Packages/TramaCore 单元测试（-warnings-as-errors）
  task lint        # 运行 Trama 架构、设计、表述检查与 Swift 6 语法解析
  task typecheck   # 运行核心包单测与 Trama 非 UI 代码类型检查
  task check:all   # 运行 Trama lint + typecheck
  task check:both  # 运行 Trama 与 Muse 全量 lint + typecheck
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
- **未签名安装包**：`.github/workflows/release-ipa.yml` 按 `target`（`all` / `trama` / `muse`）产出 `Trama-unsigned.ipa` 与 `Muse-unsigned.ipa`，可用 AltStore、SideStore、Sideloadly 或 TrollStore 安装。

---

## 署名与许可证

- 早期原型参考 Android 版 **Frthink v0.8.236**（原作者 **Fr33**）。
- 本仓库原创 iOS 代码与文档采用 [MIT License](LICENSE) 许可。
