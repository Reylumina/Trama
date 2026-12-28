# Muse

Muse 是中文短篇写作 iOS 应用，与 Trama 共用纸感视觉、加密存储与多协议 LLM 底层。界面精简为灵感对话、正文召回与纯正文阅读三部分，不设世界档案与语料库。

## 主要功能

- **灵感**：流式输出、思考折叠、多版本切换、全屏读写、章节跳转、选区改写、撤销重做、提示词回看、模型切换与续写锚点。
- **正文发送范围**：可选「发全文 / 4K / 8K / 16K / 32K / 64K / 128K / 256K / 512K / 1M」，默认 4,000 字。超出上限时仅发尾段，同时开启正文召回。
- **场景级正文召回**：
  - 按章内场景分隔符切分索引，以 BM25F 加短语共现排序；命中区间限于同场景内连续桥接，同章断续片段间插入省略标记。
  - 预算先留正文尾段：工具模式首轮预检上限 `3,200` tokens，无工具模式段落召回上限 `12,000` tokens。
  - 内置 `search_manuscript`、`read_manuscript` 与 `restore_turn` 三个只读工具，最多 6 轮，单次精读上限 8,000 字，已读段落跨轮折叠。
- **ReFold 历史折叠**：历史超预算时按 4 条步长折至 65% 低水位，需要时可逆展开，历史改动后自动失效。
- **阅读**：正文分页按需解密，带全文搜索高亮、章节目录、上下章跳转、书签与导出。
- **书架与设置**：书架可新建、重命名、编辑简介与封面、建平行分支及进回收站；设置分连接与模型、提示词与召回、存档与备份、存储与用量、外观与交互、关于六项。
- **导入导出**：读写 `.txt`、`.text`、`.md`、`.markdown` 文本，JSON 存档采用独立 Muse 格式。

## 目录结构

```text
../Packages/TramaCore/  共享纯 Swift 6 核心包（CoreTextKit / CoreModelKit / CoreContextKit / CoreLLMKit / CoreRecallKit；CoreRecallKit 含 Muse 提示词装配、场景级正文召回、索引缓存与只读工具）
../Shared/              与 Trama 共用的 iOS 平台适配、加密存储、设计系统与通用组件
App/                    应用入口、平台适配器注册、三个一级 Tab（灵感 / 阅读 / 设置）与署名
Core/
  Archive/              Muse 存档编解码与恢复
  Models/               书稿、对话与设置模型
  Store/                全局状态与 Session/（单书会话、正文与对话）
Features/
  Library/              书架与回收站
  Reader/               纯正文阅读、目录与搜索
  Settings/             设置页（连接与归档导入复用 ../Shared/）
  Writer/               灵感页、正文编辑、改写与流式渲染
SelfCheck/              5 项 iOS 宿主集成自检（仅 Debug，-runSelfCheck 启动）
Muse.xcodeproj/         Xcode 工程与共享 Scheme
```

## 构建与验证

要求 macOS、Xcode 16 及以上、iOS 18 及以上。

```bash
xcodebuild -project Muse.xcodeproj -scheme Muse \
  -destination 'generic/platform=iOS Simulator' build
```

Debug 构建传入 `-runSelfCheck` 可运行 5 项 iOS 宿主集成自检。静态检查与 Swift 6 类型检查复用根仓库 `../script/` 与 `../Taskfile.yml`：

```bash
task check:muse      # Muse 架构、设计、表述检查与 Swift 6 语法解析
task test            # 共享核心包 Packages/TramaCore 单元测试
task typecheck:muse  # 核心包单测 + Muse 非 UI 代码类型检查
task check:both      # 双应用全量 lint + typecheck
# 单项运行：
uv run python ../script/swift_check.py .
uv run python ../script/design_check.py .
uv run python ../script/prose_check.py --strict .
```

## 数据隔离

- 本地数据目录：`Application Support/Muse/`
- Keychain service：`com.muse.app.apikey`、`com.muse.app.payload`
- 存档格式前缀：`muse-project-backup`、`muse-full-backup`
