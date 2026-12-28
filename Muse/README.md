# Muse

Muse 是一款面向中文短篇创作的独立 iOS SwiftUI 应用，与 Trama 共用纸感视觉、加密存储与多协议 LLM 底层。它舍弃世界档案与语料库，将创作重心留给灵感对话、正文召回与纯正文阅读。

## 主要功能

- **灵感工作台**：流式续写、思考过程折叠、多版本切换、全屏读写、章节跳转、选区改写、撤销重做、提示词回看、模型切换与续写锚点。
- **正文发送范围**：可选「发全文 / 4K / 8K / 16K / 32K / 64K / 128K / 256K / 512K / 1M」，默认 4,000 字。超出上限时仅送尾段，并自动启用正文召回。
- **场景级正文召回**：
  - 按章内场景分隔符切分索引，以 BM25F 叠加短语共现排序；命中区间严守场景边界连续桥接，同章断续片段间插入省略标记。
  - 预算优先留给正文尾段：工具模式首轮预检上限 `3,200` tokens，无工具模式段落召回上限 `12,000` tokens。
  - 内置 `search_manuscript`、`read_manuscript` 与 `restore_turn` 三个只读工具，单轮至多调用 6 次，单次精读上限 8,000 字，已读段落跨轮自动折叠。
- **ReFold 历史折叠**：对话超出预算时按 4 轮固定步长折至 65% 低水位，按需可逆展开以稳定前缀缓存；历史改动后自动失效。
- **纯粹阅读**：正文分页按需解密，配合全文搜索高亮、章节目录、上下章跳转、书签与正文导出。
- **书架与设置**：书架支持新建、重命名、编辑简介与封面、创建平行分支及回收站管理；设置分连接与模型、提示词与召回、存档与备份、存储与用量、外观与交互、关于六大入口。
- **导入导出**：读写 `.txt`、`.text`、`.md`、`.markdown` 文本，JSON 存档采用独立 Muse 格式。

## 目录结构

```text
../Packages/TramaCore/  共享纯 Swift 6 核心包（CoreTextKit / CoreModelKit / CoreContextKit / CoreLLMKit / CoreRecallKit；CoreRecallKit 封装 Muse 提示词装配、场景级正文召回、索引缓存与只读工具）
../Shared/              与 Trama 共用的 iOS 平台适配、加密存储、纸感设计系统、书架、阅读器与通用组件
App/                    应用入口、平台适配器注册、三个一级 Tab（灵感 / 阅读 / 设置）与署名
Core/
  Archive/              Muse 存档编解码、摘要与恢复
  Models/               书稿、对话与设置模型
  Store/                应用标识、全局状态、FileStore 扩展与 Session/（单书会话、正文与对话）
Features/
  PromptManager/        提示词管理入口
  Settings/             Muse 专属设置页（连接与归档导入复用 ../Shared/）
  Writer/               灵感页、正文编辑、改写与流式渲染
SelfCheck/              5 项 iOS 宿主集成自检（仅 Debug，-runSelfCheck 启动）
Muse.xcodeproj/         Xcode 工程与共享 Scheme
```

## 构建与验证

环境要求：macOS、Xcode 16 及以上、iOS 18 及以上。

```bash
xcodebuild -project Muse.xcodeproj -scheme Muse \
  -destination 'generic/platform=iOS Simulator' build
```

Debug 构建传入 `-runSelfCheck` 即可运行 5 项 iOS 宿主集成自检。在 `Muse/` 目录内可直接运行本地校验（底层复用根仓库 `../script/` 与 `../Taskfile.yml`）：

```bash
task lint       # Muse 架构、设计、表述严格检查与 Swift 6 语法解析
task test       # 共享核心包 Packages/TramaCore 单元测试
task typecheck  # 核心包单测 + Muse 非 UI 代码类型检查
# 或在仓库根目录单项运行：
uv run python script/swift_check.py Muse
uv run python script/design_check.py Muse
uv run python script/prose_check.py --strict Muse
```

## 数据隔离

- 本地数据目录：`Application Support/Muse/`
- Keychain service：`com.muse.app.apikey`、`com.muse.app.payload`
- 存档格式前缀：`muse-project-backup`、`muse-full-backup`
