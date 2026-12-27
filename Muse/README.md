# Muse

Muse 是面向中文短篇创作的独立 iOS SwiftUI 应用，与 Trama 共用纸感视觉、加密存储和多协议 LLM 底层。它只保留「灵感」对话、正文召回与纯正文阅读，不设世界档案和语料库。

## 主要功能

- **灵感**：流式生成、思考过程折叠、多版本切换、正文全屏阅读与编辑、章节跳转、选区改写、撤销重做、提示词回看、模型切换与续写锚点。
- **正文发送范围**：可选「发全文 / 4K / 8K / 16K / 32K / 64K / 128K / 256K / 512K / 1M」，默认 4,000 字；超出范围时仅发尾段并自动启用正文召回。
- **场景级正文召回**：
  - 按章内场景分隔符切分索引，并用 BM25F 加短语共现打分；命中区间只在同场景内连续桥接，避免跨场景泄露，同章不连续片段之间插入省略标记。
  - 优先留给正文尾段预算：工具模式首轮预检上限 `3,200` tokens，无工具模式段落召回上限 `12,000` tokens。
  - 支持 `search_manuscript`、`read_manuscript` 与 `restore_turn` 三个只读查阅工具，最多 6 轮，单次精读上限 8,000 字，已读段落跨轮自动折叠。
- **ReFold 历史折叠**：历史超出预算时按 4 条固定步长折到 65% 低水位，支持可逆展开以保护前缀缓存；历史改动后自动失效。
- **阅读**：正文分页按需解密，支持全文搜索高亮、章节目录、上下章跳转、书签与正文导出。
- **书架与设置**：书架可新建、重命名、编辑简介和封面、创建平行分支及使用回收站；设置页分连接与模型、提示词与召回、存档与备份、存储与用量、外观与交互、关于六项。
- **导入导出**：支持 `.txt`、`.text`、`.md`、`.markdown` 导入导出，JSON 存档使用独立 Muse 格式。

## 目录结构

```text
../Packages/TramaCore/  共享纯 Swift 6 后端包（CoreTextKit / CoreModelKit / CoreContextKit / CoreLLMKit / CoreRecallKit）
../Shared/              与 Trama 共用的 iOS 平台适配、加密底座、设计系统与通用组件
App/                    应用入口、平台适配器注册、三个一级 Tab（灵感 / 阅读 / 设置）与署名
Core/
  Archive/              Muse 存档编解码与恢复
  Models/               书稿、对话与设置模型
  Prompts/              提示词模板与历史消息转换
  Recall/               Muse 提示词装配与格式化
  Store/                全局状态与 Session/（单书会话、正文与对话）
Features/
  Library/              书架与回收站
  Reader/               纯正文阅读、目录与搜索
  Settings/             设置页（连接与归档导入复用 ../Shared/）
  Writer/               灵感页、正文编辑、改写与流式渲染
SelfCheck/              Debug 运行时自检
Muse.xcodeproj/         Xcode 工程与共享 Scheme
```

## 构建与验证

要求 macOS、Xcode 16 及以上与 iOS 18 及以上。

```bash
xcodebuild -project Muse.xcodeproj -scheme Muse \
  -destination 'generic/platform=iOS Simulator' build
```

Debug 构建可用启动参数 `-runSelfCheck` 运行纯逻辑自检。静态检查与 WSL Swift 6 类型检查复用根仓库 `../script/` 与 `../Taskfile.yml`：

```bash
task lint       # 架构守卫、设计规范、表述严格检查与 WSL swiftc -parse
task test       # 共享核心包 Packages/TramaCore 单元测试
task typecheck  # 核心包单测 + Muse 全部非 UI 代码真 swiftc -typecheck
# 或单项运行：
uv run python ../script/swift_check.py .
uv run python ../script/design_check.py .
uv run python ../script/prose_check.py --strict .
```

## 数据隔离

- 本地数据根目录：`Application Support/Muse/`
- Keychain service：`com.muse.app.apikey`、`com.muse.app.payload`
- 存档格式前缀：`muse-project-backup`、`muse-full-backup`
