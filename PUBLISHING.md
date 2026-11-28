# 发布清单

本仓库已在本机用 `plugin_manager` 本地目录安装验证过。下面是把 `dsh-coop-guide` 发布到 GitHub 和 npm 的步骤。

> 当前机器状态：`git` 已安装（2.55.0），但 **gh / npm CLI 不在 PATH**，`git` 全局 `user.name` / `user.email` 未配置，也没有远端凭据。因此这次交付的是「可发布的仓库 + 命令清单」，尚未实际推送。

## 1. GitHub 仓库

```powershell
cd C:\Users\huawei\OneDrive\文档\deepseek-harness\default-workspace\dsh-coop-guide

# 仓库已初始化并提交（本地提交使用本仓库内的临时身份）
git log --oneline -1

# 在 GitHub 上新建空仓库 9j6m6h2v7j-ctrl/dsh-coop-guide（不要勾选 README）
git remote add origin https://github.com/9j6m6h2v7j-ctrl/dsh-coop-guide.git
git branch -M main
git push -u origin main
```

如果装了 `gh` 并登录过，可以一步完成：

```powershell
gh repo create 9j6m6h2v7j-ctrl/dsh-coop-guide --public --source=. --remote=origin --push
```

## 2. npm 包

```powershell
npm login
npm publish --access public
```

包内容由 `package.json` 的 `files` 控制（`index.js`、`lib`、`helper`、`locale`、`icon.svg`、`assets`、`cordis.patch.yml`、`README.md`、`LICENSE`）。发布前可先检查：

```powershell
npm pack --dry-run
```

发布后，用户可以这样安装：

```powershell
plugin_manager install_bundle target="dsh-coop-guide"
plugin_manager install_bundle target="github:9j6m6h2v7j-ctrl/dsh-coop-guide"
```

## 3. 发布前检查

- `node --check index.js` 与 `node --check lib/bridge.js` 通过。
- `node .dev/plugin-smoke.mjs` 全过。
- `helper/guide.ps1` 保存为 **UTF-8 with BOM + CRLF**。
- 版本号：`package.json` 的 `version` 每次发布递增。
- 图标：`icon.svg` 36×36 viewBox、透明底、无文字、≤256 KiB。

## 4. 已知限制（写进 Release Notes）

- 仅 Windows 10/11。
- UAC 安全桌面 / 锁屏期间卡片和指针不可见（只能先提示、后确认）。
- 卡片固定贴主屏右上角；多屏时指针可指到副屏。
