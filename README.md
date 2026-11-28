# dsh-coop-guide

给「正在替你操作电脑」的 DeepSeek Harness 会话加一支**看得见的手**：AI 用一支虚拟箭头光标 + 红圈指出「点这里」，右上角一张**不抢焦点**的小卡片分步说明。你亲手做完后点「我做好了」，结果立刻回到会话，AI 再继续。

> 只做指示，不替你动手：指针不移动真实鼠标、不点击、不抢焦点；卡片不打断你正在打的字。

![交接演示：右上角引导卡 + 指向「文件」菜单的虚拟指针](assets/screenshot-guide.png)

## 它解决什么问题

`computer-use` 能点按钮、能打字，但有些事它做不了，也不该做：

- **UAC 提权窗口**在安全桌面上，普通程序注入不进去；
- **密码、验证码、短信码**必须你亲自输入；
- **物理动作**（插 U 盘、扫码、解锁手机）它碰不到；
- 你正在别的窗口干活，**不知道它卡在哪一步、该点哪里**。

这个插件负责「交接」：它把要你做的事写成卡片上的步骤，把目标位置用箭头和红圈指出来；你点完卡片，`coop_guide` 工具直接返回 `done`，会话继续。

## 工具

| 工具 | 作用 | 主要参数 | 返回 |
| --- | --- | --- | --- |
| `coop_point` | 显示/移动虚拟指针，**不等待** | `x`+`y`（物理像素）或 `nx`+`ny`（0–1，相对主屏）、`label`、`radius` | `{shown, x, y, radius, label, at}` |
| `coop_guide` | 右上角卡片分步引导并**阻塞等待**你回应 | `title`、`steps[{text, x?, y?, label?}]`（≤12 步）、`timeoutMs` | `{status, step, total, elapsedMs}`；`status` 为 `done` / `skipped` / `timeout` / `cancelled` |
| `coop_status` | 查看助手进程、卡片停在第几步、指针状态、屏幕与配置、最近记录 | — | `{enabled, config, running, helper, guide, pointer, screen, auditFile, recent}` |
| `coop_clear` | 收起卡片、隐藏指针（兜底） | — | `{cleared, guideWasActive}` |

`coop_guide` 的等待由 helper 自己按截止时间兜底：到点自动收卡并返回 `timeout`，即使会话被中断也不会留一张永远不走的卡片。默认 10 分钟（配置项 `timeoutMs`），验收时可用 15–30 秒短超时测试。

## 典型工作流（互斥交接）

**引导和电脑控制不要同时进行**，避免「AI 一边拖鼠标、一边让用户点」的混乱：

1. 模型先停手：不再调用 `computer_*`；
2. 调用 `coop_guide`，写好步骤；需要指位置的那一步带上 `x`/`y`；
3. 用户按卡片操作；卡片显示「第 N/M 步」和剩余时间，指针滑到目标，红圈脉冲；
4. 用户点「我做好了」进入下一步 / 点「做不了」立即结束；
5. 工具返回后，模型再继续 `computer_*`。

`coop_guide` 阻塞期间，**同一会话发不出别的工具调用**（所有工具串行执行，`isConcurrencySafe` 均为 `false`），所以交接天然是排他的，不需要额外加锁。工具描述里也写死了这条规则。

### UAC 和锁屏

Windows 的 UAC 安全桌面、锁屏界面会盖住一切普通置顶窗口，卡片和指针在那几秒内**不可见**。正确用法是：

1. 触发 UAC 之前先弹卡：「接下来会弹 UAC，请点『是』，点完回来点『我做好了』」；
2. 你点完 UAC 后回到卡片确认；
3. 不要把 UAC 本身写进 `steps` 的定位步骤，指针指不进安全桌面。

密码、验证码同理：卡片只负责告诉你「现在去输密码」，不要指望插件看到或代填密码框里的内容。

## 安装

本地目录安装（开发时）：

```text
plugin_manager install_bundle target="C:\Users\huawei\OneDrive\文档\deepseek-harness\default-workspace\dsh-coop-guide"
```

或从 npm / GitHub 安装（发布后可用）：

```text
plugin_manager install_bundle target="dsh-coop-guide"
plugin_manager install_bundle target="github:9j6m6h2v7j-ctrl/dsh-coop-guide"
```

安装后 4 个 `coop_*` 工具进入工具表；重启 Harness 后仍然生效。

## 配置

`cordis.patch.yml` 里的插件行配置（也会随 `plugin_manager` 写入 profile）：

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `enabled` | `true` | 关掉后所有工具直接返回 `disabled`，不启动助手 |
| `timeoutMs` | `600000` | `coop_guide` 默认等待上限，5 秒–30 分钟 |
| `radius` | `34` | 红圈半径（物理像素），12–160 |
| `audit` | `true` | 把指示/引导记录写进 `%LOCALAPPDATA%\dsh-coop-guide\audit.log` |

## 坐标与 DPI

- `x`/`y` 用**物理像素**，与 `computer_screenshot` 截图坐标一致（左上角 0,0）。
- 不想算 DPI 就用 `nx`/`ny`（0–1，相对主屏宽高），例如屏幕右下角是 `0.98, 0.98`。
- 插件按「物理像素进、DIP 画」处理：覆盖层铺满整个虚拟桌面，按 `GetDpiForWindow/96` 换算；在 2880×1920 / 200% 缩放的机器上实测落点误差约 1 物理像素。
- 多显示器时指针可以指到副屏（覆盖层按虚拟桌面定位），但卡片固定贴主屏右上角。

## 工作原理

```
会话 ──coop_* 工具──> index.js ──NDJSON──> helper/guide.ps1
                                              │
                     WPF 透明覆盖层（箭头+红圈，点击穿透）
                     WPF 卡片（右上角，不抢焦点，按钮回传）
```

- 零原生 npm 依赖；助手是 PowerShell 5.1 + WPF（内联 C# P/Invoke），单线程 STA，用 `DispatcherFrame` 泵消息。
- 覆盖层带 `WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`，**永不挡你点击**；卡片 `ShowActivated=false`，点按钮前后前台窗口不变。
- 助手进程首次调用工具时惰性启动，空闲时保留；Node 侧退出会连同助手一起清理。

## 限制

- 仅 Windows（WPF + user32）。
- UAC 安全桌面 / 锁屏期间卡片和指针不可见（见上文用法）。
- 一次只能有一个进行中的引导；`coop_guide` 最多 12 步。
- 卡片固定贴主屏右上角，不跟随窗口。
- 密码、验证码等敏感输入仍由你亲手完成，插件不读取、不代填。

## 验收记录

2026-11-28，本机 Windows，2880×1920 @ 200% 缩放：

- `plugin_manager` 本地安装 `applied`，4 个工具进工具表；重启后仍可用。
- 指针指 (1440, 960)：截图量到红圈 bbox 中心 (1439.5, 959.5)，误差约 1 物理像素；真实光标未移动，前台窗口仍是 DeepSeek Harness。
- 卡片「我做好了」→ `done`、「做不了」→ `skipped`、15 秒超时 → `timeout`（实测 15.2 秒自动收卡）。
- 两步引导：第一步完成后指针移到第二步目标，卡片更新「第 2/2 步」，最终返回 `done`。
- 旧插件零改动：`dsh-desktop-popup`、`dsh-computer-use` 目录未修改，`desktop_ask` / `desktop_notify` 仍正常工作。
- 真实演示：记事本「文件」菜单交接。卡片 + 指针截图 `assets/screenshot-guide.png`；交接后打开「文件」菜单截图 `assets/screenshot-menu.png`。

## 开发

```text
.dev/plugin-smoke.mjs   注册与参数校验（fake ctx）
.dev/guide-smoke.mjs    直接驱动 helper：status / point / guide / timeout
.dev/measure-pointer.py 从截图量红圈落点
```

注意：`helper/guide.ps1` 必须保存为 **UTF-8 with BOM + CRLF**，否则 Windows PowerShell 5.1 会按 ANSI 解码，中文乱码甚至报假语法错误。改完用 `Parser.ParseFile` 做一次语法检查。

## License

MIT
