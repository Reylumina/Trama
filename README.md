# Trama

[![Platform](https://img.shields.io/badge/Platform-iOS_18.0%2B-black?style=flat-square&logo=apple)](https://developer.apple.com/ios/)
[![Swift](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org)

**Trama** 是一款原生 iOS 长篇小说写作应用，内置叙事档案、端侧多字段检索与三层缓存上下文编排。同仓库的 `Muse/` 目录维护独立的短篇写作应用 **[Muse](Muse/README.md)**，舍弃世界档案与语料库，将重心留给灵感对话、正文召回与纯正文阅读。

---

## 1. 创作与叙事

![创作与叙事流程](assets/architecture-loop.svg)

世界状态只在「采纳正文」时写入，草稿试写与定稿互不干扰：

- **流式续写与多版本**：正文逐字流式生成，思考过程独立折叠；同一轮可切换多个候选版本，未采纳的草稿不入叙事账本。
- **顶栏模型控制**：在创作台顶栏直接切换服务商、拉取远端模型列表，并即时调节思考档位与采样温度。
- **采纳提交与回滚**：采纳正文后记入剧情节点，后台异步抽取增量状态；撤销、重做或撤回对话时同步回滚时间线。
- **选区改写**：局部改写自动汇入前后语境、在场档案与仿写模板，定稿后同步重算正文偏移。
- **视角与场次隔离**：续写、改写与剧情推演均严格遵守当前视角角色的认知边界，遮蔽未公开秘密，并按场次分隔线隔开前场正文。
- **语料库与文风提炼**：既可跨书积累共享语料，也可从当前书稿自动提炼仿写模板与代表性节选。
- **剧情推演与文风体检**：按需推演多条后续剧情分支，在本地检视旁白密度与行文节奏。

---

## 2. 上下文编排与检索

![上下文编排与工具检索](assets/architecture-context.svg)

上下文按更新频次切分为三层，既护住长篇叙事的连贯脉络，又稳住大模型的 KV 前缀缓存命中率：

- **Tier 0（静态前缀）**：全局预设、启用技能、去 AI 味规则、仿写模板与常驻世界观。
- **Tier 1（历史对话）**：ReFold 按步长与低水位可逆折叠早期轮次，让前缀缓存持续命中。
- **Tier 2（动态工作区）**：卷纲脉络、端侧检索片段、在场档案状态、当前场次正文、文风示范、视角约束与尾部风格锚定。
- **端侧检索**：内置内存多字段 BM25F 检索引擎与中文分词，本地召回早期正文、离场档案与历史事件；只读查前文工具默认关闭，按需开启。

---

## 3. 世界工作台、阅读与存储

![世界工作台与分文件加密存储](assets/architecture-storage.svg)

- **世界工作台**：分「档案 / 剧情 / 文风」三栏，分别管理人物、地点、物件与世界观，梳理线性剧情时间线、伏笔与仿写模板，并内置全书同步、离线记忆核查与书架平行分支。
- **沉浸阅读**：自动识别分层卷章目录，配合全文搜索与书签定位；内置燕麦暖纸、晨雾瓷白、松烟青纸三套纸感主题及对应的深色展墙。
- **用量统计**：本地按日、按模型记录 Token 消耗与缓存命中率，在设置页直观呈现趋势与构成。
- **本地加密与归档**：正文分页与叙事档案均以 AES-256-GCM 加密落盘，主密钥与 API Key 存入系统 Keychain；兼容 JSON 存档与常见编码 `.txt` 文件的导入导出。

---

## 4. 模型服务商

可配置多个服务商实例，并为「世界更新」单独指定轻量模型。思考档位结合协议特征与远端 `/models` 元数据自动匹配；后台结构化抽取任务固定关闭思考：

| 服务商 | 接口协议 | 说明 |
|---|---|---|
| DeepSeek | Chat Completions | 思维链分流与缓存命中统计 |
| Claude | Anthropic Messages (`/v1/messages`) | Adaptive Thinking（`output_config.effort`）与双缓存断点 |
| Gemini | Gemini REST (`/v1beta`) | `thinkingConfig.thinkingLevel` 与隐式缓存统计 |
| OpenRouter | Chat Completions | 统一 `reasoning` 路由与 `/models` 推理档位识别 |
| 自定义服务商 | Chat Completions / Responses / Anthropic Messages | 内置主流端点预设（OpenAI、Kimi、智谱 Z.ai、通义千问、MiniMax、腾讯混元、Ollama Cloud、OpenCode Go、Command Code、OpenDesign），兼容本地免 Key 服务 |

---

## 5. 项目结构

- **核心包**：`Packages/TramaCore` 提供 6 个纯 Swift 6 模块：CoreTextKit、CoreModelKit、CoreContextKit、CoreLLMKit、CoreRecallKit、CoreNarrativeKit。
- 零 UIKit/SwiftUI 依赖，含 177 项 Swift Testing 单元测试。
- **应用层**：`App` 负责入口、根导航与平台适配器注册。`Shared` 是两款应用共用的平台壳层与通用界面，涵盖加密存储、纸感设计系统、书架、阅读器、提示词管理与写作组件。
- `Features` 承载 Trama 专属界面：Corpus、PromptManager、Settings、Universe、World、Writer。`SelfCheck` 提供 47 项 iOS 宿主集成自检（仅 Debug）。
- **Core**：`Archive` 负责 JSON 存档编解码与恢复，`Design` 提供 Trama 专属 Markdown 排版视图，`Models` 定义项目、对话与设置模型。
- `Narrative` 是依赖平台 IO 与任务调度的叙事适配层，含 Ledger、Context、Sync、Tools。`Store` 承载应用标识、全局状态、FileStore 扩展与单书会话协调器。
- **姊妹应用**：`Muse/` 是独立短篇写作应用，详见 [Muse/README.md](Muse/README.md)。
- **工程与工具**：`assets/` 存放架构图 SVG；`script/` 提供架构守卫、设计检查、表述检查与 Linux/WSL Swift 6 校验脚本；`Taskfile.yml` 为本地校验与测试入口；`.github/workflows/` 负责 CI 与未签名 IPA 打包。

---

## 6. 构建、测试与安装

**环境要求**：iOS 18.0 及以上（iOS 26 启用 Liquid Glass）、Xcode 16.0 及以上，无第三方依赖。

### 本地校验（WSL2 Ubuntu + Swift 6）

| 命令 | 说明 |
|---|---|
| `task test` | 运行 `Packages/TramaCore` 单元测试（启用 `-warnings-as-errors`） |
| `task lint` | 运行 Trama 架构、设计、表述严格检查与 Swift 6 语法解析 |
| `task typecheck` | 运行核心包单测与 Trama 非 UI 代码类型检查 |
| `task check:all` | 运行 Trama 全套 lint + typecheck |
| `task check:both` | 运行 Trama 与 Muse 联合 lint + typecheck |

### 模拟器编译（macOS）

| 命令 | 说明 |
|---|---|
| `git clone https://github.com/Reylumina/Trama.git` | 获取源码 |
| `cd Trama` | 进入仓库 |
| `xcodebuild -project Trama.xcodeproj -scheme Trama -destination 'generic/platform=iOS Simulator' build` | 编译 Trama |
| `xcodebuild -project Muse/Muse.xcodeproj -scheme Muse -destination 'generic/platform=iOS Simulator' build` | 编译 Muse |

**未签名安装包**：`.github/workflows/release-ipa.yml` 按 `target`（`all` / `trama` / `muse`）产出 `Trama-unsigned.ipa` 与 `Muse-unsigned.ipa`，可通过 AltStore、SideStore、Sideloadly 或 TrollStore 安装。

---
## 6. 构建、测试与安装

- **环境要求**：iOS 18.0 及以上（iOS 26 启用 Liquid Glass）、Xcode 16.0 及以上，无第三方依赖。
- **本地校验（WSL2 Ubuntu + Swift 6）**：
  ```bash
  task test        # 运行 Packages/TramaCore 单元测试（-warnings-as-errors）
  task lint        # 运行 Trama 架构、设计、表述严格检查与 Swift 6 语法解析
  task typecheck   # 运行核心包单测与 Trama 非 UI 代码类型检查
  task check:all   # 运行 Trama 全套 lint + typecheck
  task check:both  # 运行 Trama 与 Muse 联合 lint + typecheck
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
- **未签名安装包**：`.github/workflows/release-ipa.yml` 按 `target`（`all` / `trama` / `muse`）产出 `Trama-unsigned.ipa` 与 `Muse-unsigned.ipa`，可通过 AltStore、SideStore、Sideloadly 或 TrollStore 安装。

---

## 署名与许可证

- 早期原型参考 Android 版 **Frthink v0.8.236**（原作者 **Fr33**）。
- 本仓库原创 iOS 代码与文档采用 [MIT License](LICENSE) 许可。
