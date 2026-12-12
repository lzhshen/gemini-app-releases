# gemini-app

把本机已登录的 Gemini 桌面应用包装成命令行工具，支持 macOS（Apple Silicon）和 Windows（x64；ARM64 经系统的 x64 仿真运行）。所有请求都交由本机 Gemini App 执行，使用应用自身订阅与额度，不提取凭据，也不调用私有接口。

> 本仓库为 `gemini-app` 的官方公开分发仓库，提供预编译 Release 产物与一键安装脚本。

## 一键安装与配置

### macOS（Apple Silicon，macOS 15+）

```bash
curl -fsSL https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.sh | sh
```

### Windows（x64 / ARM64，Windows 10/11）

```powershell
powershell -c "irm https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.ps1 | iex"
```

安装脚本会自动完成：
1. 检查并按需引导安装 Node.js（`>= 22.19.0`）；
2. 从 [GitHub Releases](https://github.com/lzhshen/gemini-app-releases/releases) 下载对应平台压缩包并校验 `SHA256SUMS`，安装到用户目录（macOS：`~/.local/share/gemini-app` + `~/.local/bin/gemini-app`；Windows：`%LOCALAPPDATA%\gemini-app`）并配置 `PATH`；
3. 按 [`compat.json`](compat.json) 核验本机原生 Gemini App 版本：
   - **未安装 / 版本偏低**：交互默认从 Google 官方版本锁定直链一键安装/升级到已验证版本（校验 SHA256）；
   - **版本高于已验证版本**：给出风险提示，默认保留当前版本先用 `gemini-app doctor` 实测，也可在交互菜单选择备份并降级到已验证版本；
   - 如需离线或自定义安装包，可通过环境变量 `GEMINI_APP_INSTALLER_URL`（支持 `https://` 或本地 `.dmg`/`.exe` 路径）覆盖。
4. 交互引导运行 `gemini-app setup`（辅助功能授权、后台托管、关闭自动更新、MCP 接入与体检；加 `--no-setup` 可跳过）。

## 指定版本、升级与卸载

- **升级 / 重新安装**：直接重新运行上方一键命令（升级前会自动优雅停止后台托管服务）。
- **安装指定版本**：
  - macOS：`curl -fsSL https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.sh | sh -s -- --version v0.6.1`
  - Windows：`$env:GEMINI_APP_VERSION="v0.6.1"; irm https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.ps1 | iex`
- **卸载**：
  - macOS：`curl -fsSL https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.sh | sh -s -- --uninstall`
  - Windows：`$env:GEMINI_APP_UNINSTALL="1"; irm https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.ps1 | iex`

## 常用命令

```bash
gemini-app                                   # 交互界面
gemini-app -p "解释一下这个报错"               # 一次性提问
gemini-app --add-dir ./my-project -p "总结项目结构"   # task 模式，挂本地目录
gemini-app submit -p "..." && gemini-app wait <id>   # 并行提交与等待
gemini-app setup                             # 一条命令完成准备与环境配置
gemini-app doctor                            # 只读环境体检（含原生 Gemini App 版本核验）
```

## 前置要求

- Node.js 22.19 或更高。
- macOS 15 及以上（Apple Silicon），运行 `gemini-app` 的终端需要辅助功能权限（`gemini-app setup` 会检测并引导）。
- Windows 10/11（x64；ARM64 经 x64 仿真运行）；`--add-dir` 本地目录和 task 模式需要 Windows 11 24H2（Build 26100）及以上。
- 当前已验证的原生 Gemini App 版本见 [`compat.json`](compat.json)。
