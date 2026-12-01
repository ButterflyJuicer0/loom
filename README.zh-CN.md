<div align="center">

# Loom

**自己部署、手机优先的编程 agent 工作台。**
Claude Code、Codex、Kiro 跑在你自己的服务器上，电脑和手机浏览器都能用，
你自己的设备一条命令就能接进来。

[![Version](https://img.shields.io/badge/version-0.6.0-black)](CHANGELOG.zh-CN.md)
[![License: MIT](https://img.shields.io/badge/license-MIT-black)](LICENSE)
[![Elixir](https://img.shields.io/badge/Elixir-Phoenix-4B275F)](mix.exs)
[![React](https://img.shields.io/badge/React-Vite-149ECA)](frontend/)
[![Agents](https://img.shields.io/badge/agents-Claude%20Code%20%7C%20Codex%20%7C%20Kiro-D97757)](docs/backends.md)

[English](README.md) · **简体中文**

[上游项目](https://github.com/EthanLLL/loom) ·
[功能](#功能) ·
[和上游的区别](#和上游相比新增了什么) ·
[更新日志](CHANGELOG.zh-CN.md) ·
[快速开始](#快速开始) ·
[文档](#文档)

</div>

---

Loom 是一个单用户使用的编程 agent 网页端。agent 跑在你的服务器上，Loom 把它们同步到你的每一台设备：合上电脑、拿起手机，那一轮还在接着跑。Loom 自己不调用任何模型，干活的是 `claude`、`codex`、`kiro-cli` 这几个命令行工具，用的是你已有的登录（Anthropic、Bedrock、OpenAI、Kiro）。

本仓库 fork 自 Loom 项目 [EthanLLL/loom](https://github.com/EthanLLL/loom)，分叉点是 `cf1facd`（2026-10-28），至今比分叉点多了 280 多个提交。其中大部分经由 Loom 的另一个 fork [quanquan1996/loom](https://github.com/quanquan1996/loom) 而来，其余是本仓库自己加的：中文界面、八套完整设计的主题、顺便问（BTW）、把跑得太久的工具调用转到后台。上游的改动仍会不定期移植过来（比如回收站），但不是全部：上游有而本仓库没有的，见对比表最后一行。

## 亮点

- **三个 agent，一个界面。** Claude Code、Codex、Kiro CLI（ACP 协议）按会话选。模型也按会话选，每一轮都标出是哪个模型答的。
- **为手机设计。** ChatGPT 风格的界面，尺寸照它的 iOS 版量的：Working 卡片可以左右滑，建议回复点一下就能答，点一下就能复制，草稿跟着你换设备。
- **中文或英文，外观自己挑。** 所有菜单和弹窗都有中文和 English；除了 Loom 默认外观，还有八套完整设计的主题，每套都有浅色和深色。
- **重启不断。** 一轮跑到一半时升级或重启 Loom，Claude Code 和 Kiro 会继续干活，Loom 起来后接着收。
- **agent 能自己干活。** 一句话建定时任务；虚拟员工有预算和 KPI；夜里 Sleep 自动整理记忆；需要你拍板的事推到铃铛里。
- **你的设备就是工具。** macOS、Linux、WSL、原生 Windows 一行命令接入，Android 装一个 APK；在 Loom 里移除设备，它会自己卸载。
- **有条理，而不只是一串列表。** 项目共用工作区，会话可以置顶；还有无痕会话、在新会话里接着做（Continue），以及自动改标题、归档。

## 和上游相比新增了什么

“Loom（上游）”一列指 2026-11-27 的 [EthanLLL/loom](https://github.com/EthanLLL/loom)（`66144f4`）。

| 方面 | Loom（上游） | 本仓库 |
| --- | --- | --- |
| 选模型 | 按会话；可配置多个模型供应商（profile） | 按会话，在顶栏切换；每一轮标出答题的模型；主模型过载时换备用模型 |
| 重启 | 等所有会话空闲后才重启 | **跑到一半的回合不会断**，重启或崩溃后自动接回来 |
| 界面 | 浅色、深色、Cool Night | ChatGPT 风格，手机主题照 ChatGPT iOS 量的；玻璃质感的顶栏和输入框；浅色和深色；字号按区域调 |
| 语言和主题 | 英文 | **中文或 English**（设置 → 语言）；默认外观之外有**八套完整设计的主题**，每套都有浅色和深色，图画都是为 Loom 画的像素画 |
| 一轮进行中 | 中途发的消息并入正在跑的这一轮 | **消息排队**（作为下一轮发出，或点 Send now 立即插入）；**BTW**：把问题交给对话的一份副本，不打断这一轮；跑得太久的工具调用可以在它自己那一行上**转后台**或停止 |
| 登录 | Passkey 或密码；验证器动态码和恢复码；每台设备一条登录记录 | Passkey，或密码加**已登录设备点“允许”**；每台设备一条登录记录 |
| 会话列表 | 一个列表，可分组；搜索；回收站 | Recents、**置顶**、**Working**（最近一小时，可滑动的卡片，带进展摘要），侧边栏可以拖宽；搜索；回收站 30 天后自动清空 |
| 项目 | 侧边栏里的分组 | 会话围绕**共用的工作区和说明**分组；项目页带 Files 和 Sessions 两个标签 |
| 会话类型 | 普通 | **无痕会话**（在沙箱里跑，30 天后自动删除）；**Continue**（fork 或读旧会话后续写）；被安全分类器拦下的会话会被放到一边 |
| 输入框 | 文字 + 附件，每个会话一份草稿 | **建议回复**（能一次问多个问题）；草稿跨设备同步；发送失败的消息保留并可重发；可以引用一个最近的会话 |
| 定时 | `/cron`，由 agent 创建 | **Tasks 页面**、按实际钟点、用一句话描述任务 |
| 自主工作 | — | **虚拟员工**（预算、KPI、限定在一台设备上的工位、共用的老板画像）；**Sleep / Dream** 整理记忆 |
| 通知 | 一轮结束时推送 | **铃铛**：agent 推送的通知按 0–10 排优先级，每条通知自带一个 session，里面是完整说明，在里面问清楚、做决定；可以稍后或标记完成；旁边是你的待办。只有铃铛会让手机响；0–1 级静音也能响（Bark） |
| 会议 | — | **会议模式**：浏览器里实时转写（麦克风 + 共享屏幕），约 30 秒出一次提示，结束出纪要，热词由 agent 自己学 |
| 家居 | — | **loom-home**：`loom-node` 内置 MQTT broker，配一个语音服务，让小智协议的机器人用说话控制家里的设备 |
| 整理 | — | `loom-tidy` / `loom-retitle`：定时改标题、归档、合并会话 |
| 设备（`loom-node`） | macOS、Linux、WSL | **加了原生 Windows 和 Android**（一个 APK，能控制屏幕）；设备图标；移除即自动卸载；安装码防暴力尝试；设备上原有的 Claude Code、Codex、Kiro 会话能列出来，并在 Loom 里接着做 |
| 浏览器 | 桌面尺寸窗口 | 加了**手机尺寸**的窗口和画面流 |
| 部署 | `rel/deploy.sh` | **`rel/ship.sh`**：只发布已提交的代码，不会比线上版本旧；先列出要上线的提交，加 `--yes` 才发布 |
| 只有上游有 | **Apps**（把重复的工作做成定时运行的程序）、**Connect**（在设备对话框里看 Mac 的屏幕）、登录时的验证器动态码、模型供应商 profile、会话分组、Cool Night 外观 | — |

每个版本加了什么，见[更新日志](CHANGELOG.zh-CN.md)。

## 功能

### agent 会话

- **Claude Code、Codex、Kiro** 按会话选。Claude Code 每个会话常驻一个预热好的 `claude -p`，回复大约 2 秒就开始出，不用等 10 秒。Kiro 走 Agent Client Protocol，能用 Claude Code 配好的 MCP 和 skills。
- **模型和思考深度按会话设**，在顶栏切换，每一轮标出是哪个模型答的。常用模型过载时，由 `LOOM_CLAUDE_FALLBACK_MODEL` 设的模型接手。
- **每台设备看到的是同一个会话。** 在电脑上开一轮，在手机上看它跑完。重连的页面只补发漏掉的部分，手机锁屏回来会自动重连。
- **它干活时消息会排队。** 一轮跑到一半发的消息排在输入框上方，这一轮结束后作为下一轮发出，几条一起发，和 Claude Code 一样。点 **Send now** 立即插入正在跑的这一轮，✕ 删掉某一条。
- **工具调用花太久？转到后台。** Claude Code 会话里，这一轮在等的子会话或长命令，在它自己那一行上有“转后台”和停止：点一下它自己接着跑，这一轮继续往下走。
- **它干活时顺便问一句（BTW）。** 输入框里带问号的气泡按钮，或输入 `/btw 问题`，把问题交给当前对话的一份副本——"它现在在做什么？""为什么改那个文件？"——回答显示在面板里。当前这一轮不会被打断或改道，问答也不进入对话。支持 Claude Code 和 Codex。
- **重启不断。** Loom 停着的时候（哪怕是崩溃），Claude Code 和 Kiro 的回合继续跑，Loom 起来后从原处接上。只有 Codex 的回合会等跑完再重启。
- **斜杠命令**：`/compact`、`/reload`、`/cron`、`/btw`，输入框里有菜单。

### 在手机上聊天

- **建议回复。** agent 在回复最后列出它预料到的几种回答，显示成按钮，点一下填进输入框。一次问多个问题时，每个问题一页，选完以编号行的形式填回来。
- **不丢东西。** 每个会话的草稿同时存在本机和服务器，换设备也在。没发出去的消息带红色 !，点一下重发。附件点发送时一次性上传，要么整条消息发出去，要么都不发。
- **一键复制**：点行内代码，或点任意消息下面的复制按钮。
- 外观：ChatGPT 风格，玻璃质感的顶栏和输入框，浅色和深色，字号按区域调，有未读标记；iOS 主屏应用会避开 iOS 顶部的模糊区。

### 语言和主题

- **中文或 English。** 设置 → 语言 切换所有菜单、弹窗、提示和说明，按设备保存，默认中文。agent 写的内容和发给 agent 的内容不受影响。
- **主题。** 设置 → 主题 提供 Loom 默认外观和八套完整设计的主题：山山兔、蔚蓝、以撒、星露谷物语、小丑牌、我的世界、死亡细胞、泰拉瑞亚，每套都有浅色和深色。所有图画都是为 Loom 画的像素画，没有使用任何游戏文件。一套主题就是它自己的一组文件（[frontend/tools/themes/README.md](frontend/tools/themes/README.md)），选中时才加载。

### 组织会话

- **项目**：共用工作区和说明的一组会话。项目页有 Files 和 Sessions 两个标签。会话可以移进移出，移进来的会话下一条消息前会被告知它属于哪个项目。Files 里的文件（Markdown、图片、视频、PDF、网页、表格、文本）可以直接在项目页打开；移动会话到项目时也可以当场新建项目。
- **置顶、Working、Recents。** 最近一小时用过的会话放在 Working，直到标记为 Done。手机上是可以左右滑的卡片，每张有进展摘要和最后一条回复的开头。每一行都标出会话跑在哪个 agent 上。
- **搜索**：铃铛旁边的放大镜，或 ⌘K / Ctrl+K，按标题和聊过的内容找会话，已归档的也能找到。
- **无痕会话**：在沙箱里跑（`bwrap`：什么都能读，只能写自己的工作区）；不进 Recents、记忆和项目；最后一条消息 30 天后自动删除，除非你保留或置顶了。
- **Continue**：会话太长时在新会话里接着做，可以 fork，也可以让新会话读一遍旧的；可以沿用原来的后端，也可以换一个。
- **引用会话**：输入框的 + 可以带上一个最近的会话，agent 只在需要时才去读。
- **往另一个会话发消息**：会话 `…` 菜单里的 **发送消息…** 不用打开那个会话就能往里写；经你同意后 agent 也可以这样做。消息会等那个会话的当前一轮结束后再送达。
- **分享长图**：挑出要展示的问答（不含工具调用），生成一张长图，可以分享、保存或复制。
- **标题跟着话题走**：会话标题会从第一句话自动改成说清是什么事，话题变了就写成「旧话题 · 新话题」。
- **整理**：`loom-tidy` 和 `loom-retitle` 两个 skill 一次性完成改标题、归档、合并，也可以设成每天自动跑。归档的会话在设置里。
- **回收站**：删除的会话在回收站里保留 30 天，可以放回来。
- **Handoff**：agent 发现某件事该单独开一个会话处理时，经你同意，带着交接说明在 Recents 里新开一个。

### 自己干活的 agent

- **定时任务。** 比如"每个工作日 10:00 看一下……"：按实际钟点定时发提示。你说一句，agent 帮你建；Tasks 页面里能看到全部；也有 HTTP API（`Loom.Cron`）。
- **虚拟员工。** 有岗位、KPI 和每日预算的 agent，在分给它的项目上持续工作，可以跑在 Claude Code、Kiro 或 Codex 上。工位功能可以把它限定在一台设备上，由 hook 强制。可以填表招聘，也可以在对话里说清楚需求让 AI 建好。还可以给员工加硬权限（只能用指定的工具和命令，由 Claude Code 自己拦截），适合读邮件这类内容不可信的工作。所有员工共用一份老板画像，从你说过的话里学，你可以自己改。
- **Sleep / Dream。** 夜里有一个隐藏会话逐个回顾每个项目的会话，整理 Claude Code 的记忆，写一份报告。记忆目录以外的改动只提建议、不动手。记忆目录本身是一个 git 仓库，哪一晚整理得不好可以撤销。
- **铃铛。** agent 发通知，带 0–10 的优先级和一段说明。每条通知自带一个 session：在里面问清楚、做决定，它的 agent 会按你的决定去办，并告诉发通知的员工或任务办了什么。"稍后"可以先放一放，"完成"就收起。你的待办在旁边。
- **安全分类器拦截**也有处理：被拦的会话会被放到一边，可以在新会话里接着做。

### 终端

- 聊天旁边可以开真正的 PTY shell，同时开多个。关掉页面也不会断，两台设备可以共用一个 shell。OSC 52 剪贴板写入（tmux、nvim）能传到浏览器的剪贴板。

### Canvas 和幻灯片

- agent 写到会话 `output/` 目录里的东西，都会显示在聊天旁边的面板里：网页、图表、仪表盘、图库。图片、音频、视频、Markdown、CSV、文本都能直接看，还有一个列出会话全部文件的文件树。
- 页面跑在一个不透明来源的沙箱里，拿不到 Loom 的 token 和 API。
- 想要幻灯片，agent 会写一个 reveal.js 页面，支持代码高亮、KaTeX 公式，离线也能打开，还有导出 PDF 的按钮。

### 你自己的设备（`loom-node`）

在 Mac、Linux、WSL、Windows 电脑或 Android 手机上装好 `loom-node`，任何会话里的 agent 都能以你的身份在那台机器上干活。

- **跑命令**：在你的登录 shell 里跑（Windows 上是 PowerShell），输出实时传回，退出码也是真实的。**读写文件**：二进制也没问题。
- **Android**：装一个 APK；开启无障碍权限后，agent 能看屏幕，也能点击、滑动、输入（`loom-node control`）。
- **一行命令安装**：在设备对话框里拿到 `curl … | sh`（Windows 上是 `irm … | iex`）。装成当前用户的服务，休眠和重启后自动重连，不需要管理员权限。
- **只往外连**：由设备主动连 Loom，所以在 NAT 后面也能用。
- **设备上的会话**：侧边栏的**设备会话**（或设备对话框）里能看到 Mac 或 Linux 设备上、以及服务器本机上 Claude Code、Codex 和 Kiro 的会话（运行中的在最前）和最近的对话；描述任务就能自动挑出对应的会话，并在新的 Loom 会话里接着做，这个会话直接在那台设备上干活。没在运行的会话可以从这里移进那台机器的回收站。
- **默认就安全**：每台设备有自己的 token，服务器上只存哈希值。安装码 24 小时有效，2 分钟内输错 20 次，所有安装码都会作废。在 Loom 里移除设备，`loom-node` 会自己卸载，并删掉临时目录和日志。设备上跑过的所有命令都会在那台设备上记日志。

### 会议

- 对话顶栏里的**会议模式**（手机上在 `…` 菜单里）：同时听麦克风和共享屏幕的声音，在浏览器里转写（sherpa-onnx，中英文，按音色分人），大约每 30 秒把一批转写交给这个会话的 agent 出实时提示。点 End、连续 10 分钟没声音或关掉页面，都会出会议纪要。需要听准的名字放进热词表，由 agent 自己维护（`loom-meeting`）。

### 家居（`home/`）

- **loom-home**：设备通过 `loom-node` 里的 MQTT broker 通信（[PROTOCOL](home/PROTOCOL.md)）；语音服务让小智协议的机器人用说话控制它们，设备列表运行时自动发现。见 [home/README.md](home/README.md)。

### 浏览器

可选：一个常驻在主机上的 Chromium，跑在虚拟显示器上（`rel/browser/`），窗口可以是桌面尺寸，也可以是手机尺寸。agent 通过 CDP 操作它。需要你登录一次网站或者过验证码时，从侧边栏的 **Browser** 接管（noVNC，在 Loom 的登录后面）。

### 自带的 skill

| Skill | 用途 |
| --- | --- |
| `browser` | 使用共享的、已登录的 Chromium |
| `slides` | 在 canvas 里做 reveal.js 幻灯片 |
| `cron` | 创建、查看、删除定时任务 |
| `sessions` | 把任务分给多个新会话并行跑，在侧边栏里能看到 |
| `loom-cli` | 用 `loomctl` 配置主机、接入设备 |
| `loom-nodes`（`node/SKILL.md`） | 通过 `loom-node` 在你自己的设备上干活 |
| `loom-guide` | 根据 Loom 自己的文档回答关于 Loom 的问题 |
| `loom-notify` | 往铃铛和待办里发东西 |
| `loom-sessions` | 找到并读之前的某个会话 |
| `loom-handoff` | 把一件事转给一个新会话 |
| `loom-meeting` | 会议模式里的实时提示、纪要和热词 |
| `loom-tidy`、`loom-retitle` | 改标题、归档、合并会话 |

### 应用

- 能装成 PWA。铃铛里重要的通知会**推送**到手机，锁屏上也能收到，不需要你自己的账号或推送密钥。
- **登录**：用 passkey（Face ID、Touch ID、Windows Hello、安卓锁屏），或者输入密码后在一台已登录的设备上点“允许”。每台设备各有一条登录记录，在 设置 → 登录 里能看到。
- 桌面上有 **Vim 风格快捷键**：`i` 输入，`j`/`k` 滚动，空格是前导键，`?` 看全部快捷键（[docs/keys.md](docs/keys.md)）。

## 快速开始

需要：

- Elixir / Erlang（版本见 `mix.exs`）、Node.js + pnpm、Go（编译 `loom-node` 用）
- 至少一个已登录、在 `PATH` 里的 agent 命令行工具：`claude`、`codex` 或 `kiro-cli`

```sh
git clone https://github.com/ButterflyJuicer0/loom && cd loom
mix setup && (cd frontend && pnpm install)

mix phx.server             # 后端，端口 4000
cd frontend && pnpm dev    # 前端，端口 5173，/api 和 /socket 代理到后端
```

打开 <http://localhost:5173>，密码是 `LOOM_PASSWORD`（开发环境默认是 `loom`）。已有一台设备登录后，下一台需要 passkey，或由已登录的设备点“允许”（见 [docs/deploy.md 第 7 节](docs/deploy.md#7-signing-in-and-getting-back-in)）。

部署到服务器见 [docs/deploy.md](docs/deploy.md)：一台机器，Loom 只监听本机，前面套 Cloudflare Tunnel，用 systemd 管理。之后用这几条命令发布：

```sh
rel/ship.sh                    # 列出比线上新的提交
rel/ship.sh --yes              # 构建并重启；正在跑的回合不受影响
rel/ship.sh --frontend --yes   # 只热替换前端，不重启
```

## 开发

| 命令 | 说明 |
| --- | --- |
| `mix test` | 后端测试 |
| `mix precommit` | 编译（警告即报错）、格式化、测试 |
| `cd frontend && pnpm build` | 类型检查并构建 |
| `cd frontend && pnpm md:check` | Markdown 渲染用例 |
| `cd frontend && pnpm transcript …` | 录制 / 回放一段真实的 agent 输出流（[详情](docs/architecture.md#81-debugging-record-and-replay)） |

## 文档

以下文档为英文（更新日志另有中文版）：

- [docs/architecture.md](docs/architecture.md)：Loom 怎么搭的（会话、项目、Sleep、员工、铃铛、无痕会话、设备）
- [docs/backends.md](docs/backends.md)：Claude Code、Codex、Kiro 的协议，按实测记录
- [docs/deploy.md](docs/deploy.md)：单机部署
- [docs/keys.md](docs/keys.md)：快捷键
- [frontend/tools/themes/README.md](frontend/tools/themes/README.md)：一套主题是怎么组成的
- [home/README.md](home/README.md)：loom-home，MQTT 家居设备和语音服务
- [CHANGELOG.md](CHANGELOG.zh-CN.md)：各版本及新增内容

## 致谢

本项目 fork 自 Loom 项目 [EthanLLL/loom](https://github.com/EthanLLL/loom)，后来加的很多功能最早出自 [quanquan1996/loom](https://github.com/quanquan1996/loom)。

## 许可证

[MIT](LICENSE)
