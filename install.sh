#!/bin/sh
# gemini-app-cli macOS (Apple Silicon) 一键安装、升级与卸载脚本
#
# 用法：
#   curl -fsSL https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.sh | sh
#
# 常用选项（可通过 `sh -s -- <选项>` 或环境变量传入）：
#   --version <vX.Y.Z>              安装指定版本（也可用 GEMINI_APP_VERSION）
#   --uninstall                     卸载 gemini-app-cli（先运行 gemini-app-cli uninstall）
#   --force                         升级/卸载时强制停止正在运行的后台任务
#   --yes, -y                       非交互模式，自动采用默认选项
#   --no-setup                      安装完成后跳过 gemini-app-cli setup
#   --no-modify-path                不自动修改 shell 配置文件添加 PATH
#   --gemini-app=<auto|install|skip|downgrade>
#                                   控制原生 Gemini App 版本处理策略（默认 auto）
#   --archive <path>                从本地 .tar.gz 压缩包安装（用于离线或本地验证）
#   --repo <owner/repo>             指定 GitHub 分发仓库（默认 lzhshen/gemini-app-releases）
#
# 可选环境变量：
#   GITHUB_TOKEN / GH_TOKEN         私有仓库鉴权 Token（未设置时自动尝试本机 gh CLI）
#   GEMINI_APP_INSTALL_DIR          安装目录（默认 ~/.local/share/gemini-app）
#   GEMINI_APP_BIN_DIR              命令入口目录（默认 ~/.local/bin）
#   GEMINI_APP_INSTALLER_URL        覆盖原生 Gemini App 安装包来源（https:// URL 或本地 .dmg 路径）
#   GEMINI_APP_INSTALLER_SHA256     覆盖原生 Gemini App 安装包 SHA256 校验值

set -eu

REPO="${GEMINI_APP_REPO:-lzhshen/gemini-app-releases}"
REQUESTED_VERSION="${GEMINI_APP_VERSION:-}"
INSTALL_DIR="${GEMINI_APP_INSTALL_DIR:-$HOME/.local/share/gemini-app}"
BIN_DIR="${GEMINI_APP_BIN_DIR:-$HOME/.local/bin}"
# 命令名（规则 24）：gemini-app-cli 是主命令，gemini-app 是一直保留、行为相同的旧名字（待确认问题 LQ12）。
CLI_NAME="gemini-app-cli"
LEGACY_CLI_NAME="gemini-app"
APPLICATIONS_DIR="${GEMINI_APP_APPLICATIONS_DIR:-/Applications}"
ARCHIVE_PATH="${GEMINI_APP_ARCHIVE:-}"
ACTION="install"
FORCE=0
ASSUME_YES=0
NO_SETUP=0
SETUP_SUCCEEDED=0
NO_MODIFY_PATH=0
GEMINI_APP_MODE="${GEMINI_APP_GEMINI_ACTION:-auto}"
MIN_NODE_VERSION="22.19.0"
MIN_MACOS_MAJOR=15

# ---- 终端输出与交互辅助 ----

if [ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ]; then
  C_RESET=$(printf '\033[0m')
  C_BOLD=$(printf '\033[1m')
  C_DIM=$(printf '\033[2m')
  C_GREEN=$(printf '\033[32m')
  C_YELLOW=$(printf '\033[33m')
  C_RED=$(printf '\033[31m')
  C_CYAN=$(printf '\033[36m')
else
  C_RESET=""
  C_BOLD=""
  C_DIM=""
  C_GREEN=""
  C_YELLOW=""
  C_RED=""
  C_CYAN=""
fi

info()  { printf '%s==>%s %s\n' "$C_CYAN" "$C_RESET" "$*"; }
# 与 install.ps1 同一套前缀：==> / [OK] 写标准输出，[!] / [X] 写标准错误，不缩进。
ok()    { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()   { printf '%s[X]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()   { err "$*"; exit 1; }

is_interactive() {
  [ "$ASSUME_YES" -eq 0 ] && [ -t 1 ] && [ -r /dev/tty ]
}

prompt_line() {
  prompt_text="$1"
  default_val="${2:-}"
  # 只看能不能和终端对话，不看标准输出：调用方用 $(prompt_line …) 取回答，这时标准输出是管道，
  # 用 is_interactive 判断会把每个提问都悄悄当成非交互、直接取默认值。
  if [ "$ASSUME_YES" -ne 0 ] || [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; then
    printf '%s' "$default_val"
    return 0
  fi
  printf '%s' "$prompt_text" >/dev/tty
  IFS= read -r reply </dev/tty || reply=""
  if [ -z "$reply" ]; then
    printf '%s' "$default_val"
  else
    printf '%s' "$reply"
  fi
}

prompt_yes_no() {
  question="$1"
  default_yn="${2:-y}"
  if ! is_interactive; then
    [ "$default_yn" = "y" ]
    return $?
  fi
  if [ "$default_yn" = "y" ]; then
    suffix="[Y/n]"
  else
    suffix="[y/N]"
  fi
  ans=$(prompt_line "$question $suffix: " "$default_yn")
  case "$ans" in
    y|Y|yes|YES|Yes) return 0 ;;
    *) return 1 ;;
  esac
}

# ---- 参数解析 ----

usage() {
  cat <<EOF
${CLI_NAME} macOS 安装脚本

用法：
  curl -fsSL https://raw.githubusercontent.com/lzhshen/gemini-app-releases/main/install.sh | sh
  sh install.sh [选项]

选项：
  --version <vX.Y.Z>              安装指定版本（默认最新 Release）
  --uninstall                     卸载 ${CLI_NAME}
  --force                         强制停止活跃任务并覆盖/卸载
  --yes, -y                       非交互模式，采用默认选项
  --no-setup                      安装后跳过 ${CLI_NAME} setup
  --no-modify-path                不自动写入 shell PATH 配置
  --gemini-app=<auto|install|skip|downgrade>
                                  原生 Gemini App 版本策略（默认 auto）
  --archive <path>                从本地 Release .tar.gz 安装
  --repo <owner/repo>             指定 GitHub 分发仓库（默认 lzhshen/gemini-app-releases）
  -h, --help                      显示帮助
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --version)
        [ $# -ge 2 ] || die "--version 缺少参数值"
        REQUESTED_VERSION="$2"
        shift 2
        ;;
      --version=*)
        REQUESTED_VERSION="${1#--version=}"
        shift
        ;;
      --repo)
        [ $# -ge 2 ] || die "--repo 缺少参数值"
        REPO="$2"
        shift 2
        ;;
      --repo=*)
        REPO="${1#--repo=}"
        shift
        ;;
      --archive)
        [ $# -ge 2 ] || die "--archive 缺少参数值"
        ARCHIVE_PATH="$2"
        shift 2
        ;;
      --archive=*)
        ARCHIVE_PATH="${1#--archive=}"
        shift
        ;;
      --uninstall)
        ACTION="uninstall"
        shift
        ;;
      --force)
        FORCE=1
        shift
        ;;
      --yes|-y)
        ASSUME_YES=1
        shift
        ;;
      --no-setup)
        NO_SETUP=1
        shift
        ;;
      --no-modify-path)
        NO_MODIFY_PATH=1
        shift
        ;;
      --gemini-app=*)
        GEMINI_APP_MODE="${1#--gemini-app=}"
        shift
        ;;
      --gemini-app)
        [ $# -ge 2 ] || die "--gemini-app 缺少参数值"
        GEMINI_APP_MODE="$2"
        shift 2
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "不认识的参数：$1（用 --help 查看用法）"
        ;;
    esac
  done

  case "$GEMINI_APP_MODE" in
    auto|install|skip|downgrade) ;;
    *) die "--gemini-app 只能是 auto|install|skip|downgrade，收到：$GEMINI_APP_MODE" ;;
  esac
}

# ---- 平台与版本比较 ----

check_platform() {
  os_name=$(uname -s)
  arch_name=$(uname -m)
  if [ "$os_name" != "Darwin" ]; then
    die "此脚本用于 macOS。${CLI_NAME} 仅支持 macOS (Apple Silicon) 和 Windows (x64)；Windows 请使用 install.ps1。"
  fi
  if [ "$arch_name" != "arm64" ]; then
    die "检测到架构 $arch_name：官方 macOS 版 Gemini App 仅支持 Apple Silicon (arm64)，暂不支持 Intel Mac。"
  fi
  mac_ver=$(sw_vers -productVersion 2>/dev/null || echo "0.0")
  mac_major=$(printf '%s' "$mac_ver" | awk -F. '{print $1+0}')
  if [ "$mac_major" -lt "$MIN_MACOS_MAJOR" ]; then
    die "当前 macOS 版本为 $mac_ver，${CLI_NAME} 与官方 Gemini App 需要 macOS ${MIN_MACOS_MAJOR} 及以上。"
  fi
  ok "系统环境：macOS $mac_ver (arm64)"
}

# 比较两个点分数字版本：a < b 输出 -1，相等输出 0，a > b 输出 1
compare_versions() {
  awk -v a="$1" -v b="$2" '
    BEGIN {
      na = split(a, pa, ".");
      nb = split(b, pb, ".");
      n = (na > nb ? na : nb);
      for (i = 1; i <= n; i++) {
        va = (i <= na ? pa[i] + 0 : 0);
        vb = (i <= nb ? pb[i] + 0 : 0);
        if (va < vb) { print -1; exit 0; }
        if (va > vb) { print 1; exit 0; }
      }
      print 0;
    }
  '
}

# ---- Node.js 检测与安装 ----

NODE_BIN=""

check_node_candidate() {
  cand="$1"
  [ -x "$cand" ] || return 1
  ver=$("$cand" -p 'process.versions.node' 2>/dev/null || true)
  [ -n "$ver" ] || return 1
  cmp=$(compare_versions "$ver" "$MIN_NODE_VERSION")
  [ "$cmp" -ge 0 ]
}

find_node() {
  for cand in \
    "$(command -v node 2>/dev/null || true)" \
    "/opt/homebrew/opt/node@22/bin/node" \
    "/opt/homebrew/bin/node" \
    "/usr/local/bin/node" \
    "$INSTALL_DIR/node/bin/node"
  do
    [ -n "$cand" ] || continue
    if check_node_candidate "$cand"; then
      NODE_BIN="$cand"
      return 0
    fi
  done
  return 1
}

install_node_interactive() {
  warn "未找到满足要求的 Node.js（需要 >= $MIN_NODE_VERSION）。"
  if ! is_interactive; then
    if [ "$ASSUME_YES" -eq 0 ]; then
      die "请先安装 Node.js >= $MIN_NODE_VERSION（例如：brew install node@22），然后重新运行安装脚本。"
    fi
  else
    if ! prompt_yes_no "是否现在自动安装 Node.js 22 LTS？" "y"; then
      die "已取消安装。请先安装 Node.js >= $MIN_NODE_VERSION 后重试。"
    fi
  fi

  if command -v brew >/dev/null 2>&1; then
    info "通过 Homebrew 安装 node@22..."
    brew install node@22
    if find_node; then
      ok "已安装 Node.js：$("$NODE_BIN" -v) ($NODE_BIN)"
      return 0
    fi
  fi

  info "从 nodejs.org 下载 Node.js 22 LTS (darwin-arm64)..."
  node_idx=$(curl -fsSL "https://nodejs.org/dist/index.json") || die "无法获取 Node.js 版本索引"
  node_ver=$(printf '%s' "$node_idx" | awk -F'"' '/"version":"v22\./ { print $4; exit }')
  [ -n "$node_ver" ] || die "无法解析最新的 Node.js 22 版本号"

  node_tmp="$WORK_DIR/node.tar.gz"
  curl -fL --progress-bar "https://nodejs.org/dist/${node_ver}/node-${node_ver}-darwin-arm64.tar.gz" -o "$node_tmp"
  mkdir -p "$INSTALL_DIR/node"
  rm -rf "$INSTALL_DIR/node"
  mkdir -p "$INSTALL_DIR/node"
  tar -xzf "$node_tmp" -C "$INSTALL_DIR/node" --strip-components=1
  if find_node; then
    ok "已安装内置 Node.js：$("$NODE_BIN" -v) ($NODE_BIN)"
    return 0
  fi
  die "Node.js 安装后仍无法满足 >= $MIN_NODE_VERSION。"
}

ensure_node() {
  if find_node; then
    ok "Node.js：$("$NODE_BIN" -v) ($NODE_BIN)"
  else
    install_node_interactive
  fi
}

# ---- GitHub Release 下载（支持公开直连 + 私有仓库 Token / gh 自动回退） ----

GH_AUTH_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"

has_gh_auth() {
  command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1
}

resolve_latest_tag() {
  api_url="https://api.github.com/repos/${REPO}/releases/latest"
  json=""

  if [ -n "$GH_AUTH_TOKEN" ]; then
    json=$(curl -fsSL -H "Authorization: Bearer ${GH_AUTH_TOKEN}" -H "Accept: application/vnd.github+json" "$api_url" 2>/dev/null || true)
  else
    json=$(curl -fsSL -H "Accept: application/vnd.github+json" "$api_url" 2>/dev/null || true)
  fi

  if [ -z "$json" ] && has_gh_auth; then
    json=$(gh api "repos/${REPO}/releases/latest" 2>/dev/null || true)
  fi

  [ -n "$json" ] || die "无法获取 ${REPO} 的最新 Release（若仓库为私有，请先执行 gh auth login 或设置 GITHUB_TOKEN）。"
  tag=$("$NODE_BIN" -e 'const d = JSON.parse(process.argv[1]); console.log(d.tag_name || "");' "$json")
  [ -n "$tag" ] || die "无法从 GitHub API 响应中解析 tag_name。"
  printf '%s' "$tag"
}

download_release_asset() {
  dl_tag="$1"
  dl_asset_name="$2"
  dl_dest_path="$3"

  public_url="https://github.com/${REPO}/releases/download/${dl_tag}/${dl_asset_name}"
  if [ -z "$GH_AUTH_TOKEN" ]; then
    if curl -fsSL "$public_url" -o "$dl_dest_path" 2>/dev/null; then
      return 0
    fi
  fi

  # 私有仓库或带 Token：走 GitHub Release Asset API
  if [ -n "$GH_AUTH_TOKEN" ]; then
    rel_json=$(curl -fsSL -H "Authorization: Bearer ${GH_AUTH_TOKEN}" -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/${REPO}/releases/tags/${dl_tag}" 2>/dev/null || true)
    if [ -n "$rel_json" ]; then
      asset_api=$("$NODE_BIN" -e '
        const rel = JSON.parse(process.argv[1]);
        const name = process.argv[2];
        const a = (rel.assets || []).find((x) => x.name === name);
        console.log(a ? a.url : "");
      ' "$rel_json" "$dl_asset_name")
      if [ -n "$asset_api" ]; then
        if curl -fsSL -H "Authorization: Bearer ${GH_AUTH_TOKEN}" -H "Accept: application/octet-stream" "$asset_api" -o "$dl_dest_path"; then
          return 0
        fi
      fi
    fi
  fi

  # 自动回退到本机已登录的 gh CLI
  if has_gh_auth; then
    rm -f "$dl_dest_path"
    if gh release download "$dl_tag" -R "$REPO" -p "$dl_asset_name" -O "$dl_dest_path" >/dev/null 2>&1; then
      return 0
    fi
  fi

  return 1
}

verify_sha256() {
  file_path="$1"
  expected="$2"
  actual=$(shasum -a 256 "$file_path" | awk '{print tolower($1)}')
  expected_lc=$(printf '%s' "$expected" | tr 'A-Z' 'a-z')
  if [ "$actual" != "$expected_lc" ]; then
    die "SHA256 校验失败：$(basename "$file_path")（期望 ${expected_lc}，实际 ${actual}）"
  fi
}

# ---- 停止已有服务 & 卸载 ----

# 已装好的命令入口：先找新名字，升级前的旧安装只有旧名字。
existing_cli() {
  for name in "$CLI_NAME" "$LEGACY_CLI_NAME"; do
    if [ -x "$BIN_DIR/$name" ]; then
      printf '%s\n' "$BIN_DIR/$name"
      return 0
    fi
  done
  return 1
}

stop_existing_service() {
  existing_bin=$(existing_cli) || return 0
  info "检查并停止已运行的 $CLI_NAME 后台托管..."
  stop_args="service stop"
  if [ "$FORCE" -eq 1 ]; then
    stop_args="service stop --force"
  fi
  # shellcheck disable=SC2086
  if "$existing_bin" $stop_args >/dev/null 2>&1; then
    ok "后台托管已停止"
  else
    # 再次检测是否有活跃任务阻塞
    err_out=$("$existing_bin" $stop_args 2>&1 || true)
    if printf '%s' "$err_out" | grep -q "运行在进行"; then
      die "当前有活跃任务正在执行，已中止操作。请等待任务完成，或加 --force 强制停止：$err_out"
    fi
  fi
}

do_uninstall() {
  info "开始卸载 $CLI_NAME..."
  if existing_bin=$(existing_cli); then
    if [ "$FORCE" -eq 1 ]; then
      "$existing_bin" uninstall --force || die "${CLI_NAME} uninstall 执行失败，未删除程序文件。"
    else
      "$existing_bin" uninstall || die "${CLI_NAME} uninstall 执行失败（若有运行在进行可加 --force），未删除程序文件。"
    fi
  else
    warn "未在 $BIN_DIR 找到 $CLI_NAME，跳过 CLI 清理步骤。"
  fi

  if [ -d "$INSTALL_DIR" ]; then
    rm -rf "$INSTALL_DIR"
    ok "已删除安装目录：$INSTALL_DIR"
  fi
  for name in "$CLI_NAME" "$LEGACY_CLI_NAME"; do
    if [ -e "$BIN_DIR/$name" ] || [ -L "$BIN_DIR/$name" ]; then
      rm -f "$BIN_DIR/$name"
      ok "已删除命令入口：$BIN_DIR/$name"
    fi
  done
  ok "$CLI_NAME 卸载完成（原生 Gemini App 与对话数据未受影响）。"
}

# ---- 安装 CLI + 原生驱动 + PATH ----

write_launcher() {
  mkdir -p "$BIN_DIR"
  # 新旧两个名字各一个启动器，都指向同一个入口脚本。
  for name in "$CLI_NAME" "$LEGACY_CLI_NAME"; do
    launcher_path="$BIN_DIR/$name"
    cat > "$launcher_path" <<EOF
#!/bin/sh
# ${CLI_NAME} managed launcher (generated by install.sh)
GA_HOME="$INSTALL_DIR"
if [ -x "$NODE_BIN" ]; then
  exec "$NODE_BIN" "\$GA_HOME/app/bin/gemini-app.js" "\$@"
fi
exec node "\$GA_HOME/app/bin/gemini-app.js" "\$@"
EOF
    chmod 0755 "$launcher_path"
  done
}

ensure_path_configured() {
  case ":$PATH:" in
    *":$BIN_DIR:"*)
      ok "PATH 已包含 $BIN_DIR"
      return 0
      ;;
  esac
  if [ "$NO_MODIFY_PATH" -eq 1 ]; then
    warn "$BIN_DIR 不在 PATH 中（已指定 --no-modify-path），请手动加入 PATH。"
    return 0
  fi

  shell_name=$(basename "${SHELL:-zsh}")
  case "$shell_name" in
    zsh)  rc_file="$HOME/.zshrc" ;;
    bash) rc_file="$HOME/.bashrc" ;;
    *)    rc_file="$HOME/.profile" ;;
  esac

  marker="# Added by gemini-app installer"
  if [ -f "$rc_file" ] && grep -qF "$marker" "$rc_file"; then
    ok "PATH 配置已存在于 $rc_file"
    return 0
  fi

  printf '\n%s\nexport PATH="%s:$PATH"\n' "$marker" "$BIN_DIR" >> "$rc_file"
  ok "已将 $BIN_DIR 写入 $rc_file（新开终端或执行 source $rc_file 后生效）"
}

install_release_bundle() {
  archive_file="$1"
  resolved_tag="$2"

  extract_dir="$WORK_DIR/extracted"
  mkdir -p "$extract_dir"
  tar -xzf "$archive_file" -C "$extract_dir"

  bundle_dir="$extract_dir/gemini-app"
  [ -f "$bundle_dir/app/bin/gemini-app.js" ] || die "压缩包结构无效：缺少 gemini-app/app/bin/gemini-app.js"
  [ -f "$bundle_dir/driver/gemini-app-driver" ] || die "压缩包结构无效：缺少 gemini-app/driver/gemini-app-driver"

  chmod 0755 "$bundle_dir/app/bin/gemini-app.js" "$bundle_dir/driver/gemini-app-driver"
  # 清理可能存在的 macOS quarantine 属性
  xattr -dr com.apple.quarantine "$bundle_dir" >/dev/null 2>&1 || true

  # 若安装了内置 Node，保留在目标目录内
  had_bundled_node=0
  if [ -d "$INSTALL_DIR/node" ]; then
    had_bundled_node=1
  fi

  parent_dir=$(dirname "$INSTALL_DIR")
  mkdir -p "$parent_dir"
  staging_dir="${INSTALL_DIR}.staging.$$"
  backup_dir="${INSTALL_DIR}.prev.$$"
  rm -rf "$staging_dir" "$backup_dir"
  mv "$bundle_dir" "$staging_dir"

  if [ "$had_bundled_node" -eq 1 ]; then
    cp -R "$INSTALL_DIR/node" "$staging_dir/node"
  fi

  installed_ver=$(cat "$staging_dir/VERSION" 2>/dev/null | tr -d '[:space:]')
  "$NODE_BIN" -e '
    const fs = require("node:fs");
    const meta = {
      version: process.argv[1],
      tag: process.argv[2],
      repo: process.argv[3],
      nodePath: process.argv[4],
      installedAt: new Date().toISOString(),
    };
    fs.writeFileSync(process.argv[5], JSON.stringify(meta, null, 2) + "\n", "utf8");
  ' "$installed_ver" "$resolved_tag" "$REPO" "$NODE_BIN" "$staging_dir/install-meta.json"

  if [ -d "$INSTALL_DIR" ]; then
    mv "$INSTALL_DIR" "$backup_dir"
  fi
  if ! mv "$staging_dir" "$INSTALL_DIR"; then
    if [ -d "$backup_dir" ]; then
      mv "$backup_dir" "$INSTALL_DIR" || true
    fi
    die "切换安装目录失败，已回滚原版本。"
  fi
  rm -rf "$backup_dir"

  write_launcher
  ensure_path_configured
  ok "已安装 $CLI_NAME v${installed_ver} 到 $INSTALL_DIR"
}

# ---- 原生 Gemini App 版本核验与四态处理 ----

read_installed_gemini_app_version() {
  plist="$APPLICATIONS_DIR/Gemini.app/Contents/Info.plist"
  [ -f "$plist" ] || return 1
  ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$plist" 2>/dev/null || true)
  if [ -z "$ver" ]; then
    ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$plist" 2>/dev/null || true)
  fi
  [ -n "$ver" ] || return 1
  printf '%s' "$ver"
}

install_gemini_app_from_dmg() {
  dmg_url="$1"
  expected_sha="$2"
  expected_ver="$3"
  backup_old_ver="${4:-}"

  dmg_file="$WORK_DIR/Gemini.dmg"
  case "$dmg_url" in
    file://*)
      local_src="${dmg_url#file://}"
      [ -f "$local_src" ] || die "本地 DMG 不存在：$local_src"
      cp "$local_src" "$dmg_file"
      ;;
    /*|./*|../*)
      [ -f "$dmg_url" ] || die "本地 DMG 不存在：$dmg_url"
      cp "$dmg_url" "$dmg_file"
      ;;
    *)
      info "正在下载原生 Gemini App (${expected_ver})..."
      curl -fL --progress-bar "$dmg_url" -o "$dmg_file" || die "下载 Gemini App 安装包失败：$dmg_url"
      ;;
  esac

  if [ -n "$expected_sha" ]; then
    info "校验 Gemini App 安装包 SHA256..."
    verify_sha256 "$dmg_file" "$expected_sha"
    ok "安装包 SHA256 校验通过"
  fi

  mount_dir="$WORK_DIR/dmg-mount"
  mkdir -p "$mount_dir"
  info "挂载 DMG 镜像..."
  hdiutil attach "$dmg_file" -nobrowse -readonly -mountpoint "$mount_dir" >/dev/null || die "无法挂载 $dmg_file"

  dmg_app="$mount_dir/Gemini.app"
  if [ ! -d "$dmg_app" ]; then
    hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || true
    die "DMG 内未找到 Gemini.app"
  fi

  dmg_ver=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$dmg_app/Contents/Info.plist" 2>/dev/null || echo "unknown")
  if [ -n "$expected_ver" ] && [ "$dmg_ver" != "$expected_ver" ]; then
    warn "镜像内 Gemini App 版本为 ${dmg_ver}，与预期已验证版本 ${expected_ver} 不一致。"
    if is_interactive; then
      if ! prompt_yes_no "是否仍继续安装 ${dmg_ver}？" "n"; then
        hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || true
        warn "已取消安装 Gemini App。"
        return 1
      fi
    fi
  fi

  # 替换前先优雅退出正在运行的 Gemini App
  if pgrep -x "Gemini" >/dev/null 2>&1; then
    info "正在退出运行中的 Gemini App..."
    osascript -e 'tell application id "com.google.GeminiMacOS" to quit' >/dev/null 2>&1 || true
    sleep 2
    if pgrep -x "Gemini" >/dev/null 2>&1; then
      pkill -x "Gemini" >/dev/null 2>&1 || true
      sleep 1
    fi
  fi

  mkdir -p "$APPLICATIONS_DIR"
  target_app="$APPLICATIONS_DIR/Gemini.app"
  if [ -d "$target_app" ]; then
    if [ -n "$backup_old_ver" ]; then
      backup_app="$APPLICATIONS_DIR/Gemini.backup-${backup_old_ver}.app"
      rm -rf "$backup_app"
      mv "$target_app" "$backup_app"
      ok "已备份原 Gemini App 到 $backup_app"
    else
      rm -rf "$target_app"
    fi
  fi

  info "正在复制 Gemini.app (${dmg_ver}) 到 $APPLICATIONS_DIR..."
  ditto "$dmg_app" "$target_app"
  xattr -dr com.apple.quarantine "$target_app" >/dev/null 2>&1 || true
  hdiutil detach "$mount_dir" -quiet >/dev/null 2>&1 || true
  ok "已安装原生 Gemini App ${dmg_ver} 到 $target_app"
  return 0
}

handle_native_gemini_app() {
  if [ "$GEMINI_APP_MODE" = "skip" ]; then
    info "已跳过原生 Gemini App 版本检查（--gemini-app=skip）。"
    return 0
  fi

  compat_file="$INSTALL_DIR/compat.json"
  [ -f "$compat_file" ] || return 0

  pinned_ver=$("$NODE_BIN" -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(c.geminiApp?.["darwin-arm64"]?.version || "");' "$compat_file")
  pinned_url=$("$NODE_BIN" -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(c.geminiApp?.["darwin-arm64"]?.installer?.url || "");' "$compat_file")
  pinned_sha=$("$NODE_BIN" -e 'const c = JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(c.geminiApp?.["darwin-arm64"]?.installer?.sha256 || "");' "$compat_file")

  if [ -n "${GEMINI_APP_INSTALLER_URL:-}" ]; then
    pinned_url="$GEMINI_APP_INSTALLER_URL"
    pinned_sha="${GEMINI_APP_INSTALLER_SHA256:-}"
  fi

  [ -n "$pinned_ver" ] || return 0

  installed_app_ver=$(read_installed_gemini_app_version || true)

  # 状态 1：未安装
  if [ -z "$installed_app_ver" ]; then
    warn "未在 $APPLICATIONS_DIR 检测到原生 Gemini App（当前 CLI 已验证版本：${pinned_ver}）。"
    if [ "$GEMINI_APP_MODE" = "install" ] || [ "$GEMINI_APP_MODE" = "downgrade" ]; then
      install_gemini_app_from_dmg "$pinned_url" "$pinned_sha" "$pinned_ver" ""
      return $?
    fi
    if is_interactive; then
      if prompt_yes_no "是否现在从 Google 官方直链一键安装已验证版本 Gemini App ${pinned_ver}？" "y"; then
        install_gemini_app_from_dmg "$pinned_url" "$pinned_sha" "$pinned_ver" ""
      else
        warn "已跳过安装 Gemini App。安装完成后再运行 ${CLI_NAME} setup 即可。"
      fi
    else
      warn "非交互模式下跳过自动安装 Gemini App（可加 --gemini-app=install 自动安装 ${pinned_ver}）。"
    fi
    return 0
  fi

  cmp=$(compare_versions "$installed_app_ver" "$pinned_ver")

  # 状态 2：版本一致
  if [ "$cmp" -eq 0 ]; then
    ok "原生 Gemini App：${installed_app_ver}（已验证版本）"
    return 0
  fi

  # 状态 3：版本偏低
  if [ "$cmp" -lt 0 ]; then
    warn "原生 Gemini App 当前版本 ${installed_app_ver} 低于已验证版本 ${pinned_ver}。"
    if [ "$GEMINI_APP_MODE" = "install" ] || [ "$GEMINI_APP_MODE" = "downgrade" ]; then
      install_gemini_app_from_dmg "$pinned_url" "$pinned_sha" "$pinned_ver" "$installed_app_ver"
      return $?
    fi
    if is_interactive; then
      if prompt_yes_no "是否备份当前版本并升级到已验证版本 ${pinned_ver}？" "y"; then
        install_gemini_app_from_dmg "$pinned_url" "$pinned_sha" "$pinned_ver" "$installed_app_ver"
      else
        warn "保留当前版本 ${installed_app_ver} 继续。"
      fi
    else
      warn "非交互模式下保留当前版本 ${installed_app_ver}（可加 --gemini-app=install 自动升级到 ${pinned_ver}）。"
    fi
    return 0
  fi

  # 状态 4：版本高于已验证版本
  warn "检测到原生 Gemini App ${installed_app_ver}，高于当前 CLI 已验证版本 ${pinned_ver}！"
  warn "不同版本的界面结构可能发生变化，可能导致部分操作异常；建议安装后关闭 Gemini App 自动更新。"
  if [ "$GEMINI_APP_MODE" = "downgrade" ]; then
    install_gemini_app_from_dmg "$pinned_url" "$pinned_sha" "$pinned_ver" "$installed_app_ver"
    warn "降级完成后请启动 Gemini App 确认登录状态，并在 ${CLI_NAME} setup 中保持关闭自动更新。"
    return 0
  fi
  if is_interactive; then
    printf '\n请选择处理方式：\n' >/dev/tty
    printf '  1) 保留当前更高版本 (%s) 继续（默认，推荐先跑 %s doctor 实测）\n' "$installed_app_ver" "$CLI_NAME" >/dev/tty
    printf '  2) 备份原 App 并降级安装已验证版本 (%s)（可能需要重新登录，并须关闭自动更新）\n' "$pinned_ver" >/dev/tty
    printf '  3) 中止安装\n' >/dev/tty
    choice=$(prompt_line "请输入选项 [1/2/3]（默认 1）: " "1")
    case "$choice" in
      1)
        ok "保留当前版本 ${installed_app_ver} 继续。"
        ;;
      2)
        install_gemini_app_from_dmg "$pinned_url" "$pinned_sha" "$pinned_ver" "$installed_app_ver"
        warn "降级完成后请确认 Gemini App 登录状态，并确保后续关闭自动更新。"
        ;;
      3)
        die "已中止安装。"
        ;;
      *)
        ok "保留当前版本 ${installed_app_ver} 继续。"
        ;;
    esac
  else
    warn "非交互模式下不自动降级，保留 ${installed_app_ver}（如需自动降级请显式传入 --gemini-app=downgrade）。"
  fi
}

# ---- 安装后接力运行 gemini-app-cli setup ----

maybe_run_setup() {
  if [ "$NO_SETUP" -eq 1 ]; then
    info "已跳过 ${CLI_NAME} setup（--no-setup）。随时可运行：$BIN_DIR/$CLI_NAME setup"
    return 0
  fi
  if [ ! -d "$APPLICATIONS_DIR/Gemini.app" ]; then
    warn "尚未安装原生 Gemini App，跳过 setup。装好 Gemini App 后请运行：$BIN_DIR/$CLI_NAME setup"
    return 0
  fi

  if ! is_interactive; then
    if [ "$ASSUME_YES" -eq 1 ]; then
      info "运行 ${CLI_NAME} setup --yes..."
      if "$BIN_DIR/$CLI_NAME" setup --yes; then
        SETUP_SUCCEEDED=1
      else
        warn "${CLI_NAME} setup 未完全通过，请按上面提示处理后再运行 ${CLI_NAME} setup。"
      fi
    else
      info "下一步：运行 ${CLI_NAME} setup 完成辅助功能授权、后台托管与 MCP 配置。"
    fi
    return 0
  fi

  printf '\n'
  if prompt_yes_no "是否现在运行 ${CLI_NAME} setup 完成环境配置（辅助功能授权、关闭自动更新、MCP 接入与体检）？" "y"; then
    if "$BIN_DIR/$CLI_NAME" setup; then
      SETUP_SUCCEEDED=1
    else
      warn "${CLI_NAME} setup 未完全通过，请按提示处理后重新运行 ${CLI_NAME} setup。"
    fi
  else
    info "稍后可随时运行：$BIN_DIR/$CLI_NAME setup"
  fi
}

# ---- 装完之后检测 Gemini App 是否已登录 ----

# 拉起后台托管看一眼登录状态，输出 signed-in / signed-out / failed:<原因> / unknown:<原因>。
gemini_login_state() {
  if ! status_out=$("$BIN_DIR/$CLI_NAME" service start 2>&1); then
    printf 'failed:%s' "$(printf '%s' "$status_out" | tail -n 1)"
    return 0
  fi
  case "$status_out" in
    *还没有登录*) printf 'signed-out' ;;
    *已就绪*) printf 'signed-in' ;;
    *) printf 'unknown:%s' "$(printf '%s' "$status_out" | tail -n 1)" ;;
  esac
}

# 完整的 setup 已经成功（它自带登录一步）时不再重复。否则看一眼登录状态：
# 未登录时，交互模式下执行 gemini-app-cli app-login（只在登录期间弹出 Gemini App 窗口，在窗口里完成 Google 登录，登完收回后台），
# 之后安装脚本自己再查一次，并等使用者确认登录成功才往下走；仍未登录时问要不要重新弹出（最多 3 次）。
# 非交互模式下只提示，不阻塞无人值守的安装。
ensure_gemini_login() {
  [ "$SETUP_SUCCEEDED" -eq 1 ] && return 0
  [ -d "$APPLICATIONS_DIR/Gemini.app" ] || return 0
  info "检查 Gemini App 登录状态..."
  state=$(gemini_login_state)
  case "$state" in
    signed-in)
      ok "Gemini App 已登录"
      return 0
      ;;
    failed:*)
      warn "无法检查 Gemini App 登录状态：${state#failed:}"
      warn "请先运行 $BIN_DIR/$CLI_NAME setup 完成辅助功能授权等准备。"
      return 0
      ;;
    unknown:*)
      warn "无法确定 Gemini App 是否已登录：${state#unknown:}"
      return 0
      ;;
  esac
  if ! is_interactive; then
    warn "检测到 Gemini App 尚未登录，请在桌面环境中运行 ${CLI_NAME} app-login 完成登录。"
    return 0
  fi
  attempt=1
  while :; do
    warn "检测到 Gemini App 尚未登录，即将弹出 Gemini App 窗口引导登录（在窗口里完成 Google 登录，登完窗口自动收回）..."
    "$BIN_DIR/$CLI_NAME" app-login || true
    # 不只相信 app-login 的结果：自己再查一次。
    state=$(gemini_login_state)
    if [ "$state" = "signed-in" ]; then
      if prompt_yes_no "Gemini App 显示已登录。请确认你已在弹出的 Gemini App 窗口里登录成功" "y"; then
        ok "Gemini App 登录完成"
      else
        warn "Gemini App 检测为已登录；如果登的不是你要的账号，运行 ${CLI_NAME} app-login --switch 换账号。"
      fi
      return 0
    fi
    warn "Gemini App 仍未登录。"
    if [ "$attempt" -ge 3 ] || ! prompt_yes_no "重新弹出登录窗口？" "y"; then
      warn "登录未完成，稍后可运行 ${CLI_NAME} app-login 重试。"
      return 0
    fi
    attempt=$((attempt + 1))
  done
}

# ---- 主流程 ----

main() {
  parse_args "$@"

  printf '\n%s  %s Installer (macOS)%s\n%s  把本机已登录的 Gemini 桌面应用包装成命令行工具%s\n\n' \
    "$C_BOLD" "$CLI_NAME" "$C_RESET" "$C_DIM" "$C_RESET"

  check_platform

  WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/gemini-app-install.XXXXXX")
  trap 'rm -rf "$WORK_DIR"' EXIT

  if [ "$ACTION" = "uninstall" ]; then
    do_uninstall
    exit 0
  fi

  # 交互模式下如检测到已安装，提供升级/卸载选择菜单
  if [ -z "$ARCHIVE_PATH" ] && [ -z "$REQUESTED_VERSION" ] && [ -d "$INSTALL_DIR" ] && is_interactive; then
    current_ver=$(cat "$INSTALL_DIR/VERSION" 2>/dev/null | tr -d '[:space:]' || echo "unknown")
    info "检测到已安装 ${CLI_NAME} (v${current_ver}) 于 $INSTALL_DIR"
    printf '  1) 升级 / 重新安装（默认）\n' >/dev/tty
    printf '  2) 卸载 %s\n' "$CLI_NAME" >/dev/tty
    printf '  3) 退出\n' >/dev/tty
    menu_choice=$(prompt_line "请选择操作 [1/2/3]（默认 1）: " "1")
    case "$menu_choice" in
      2)
        do_uninstall
        exit 0
        ;;
      3)
        info "已退出。"
        exit 0
        ;;
    esac
  fi

  ensure_node

  if [ -n "$ARCHIVE_PATH" ]; then
    [ -f "$ARCHIVE_PATH" ] || die "找不到指定的本地压缩包：$ARCHIVE_PATH"
    archive_file="$ARCHIVE_PATH"
    resolved_tag="local"
    info "使用本地压缩包：$archive_file"
  else
    if [ -n "$REQUESTED_VERSION" ]; then
      case "$REQUESTED_VERSION" in
        v*) resolved_tag="$REQUESTED_VERSION" ;;
        *)  resolved_tag="v$REQUESTED_VERSION" ;;
      esac
    else
      info "查询 ${REPO} 最新 Release..."
      resolved_tag=$(resolve_latest_tag)
    fi
    ok "目标版本：${resolved_tag}"

    asset_name="gemini-app-darwin-arm64.tar.gz"
    archive_file="$WORK_DIR/$asset_name"
    sums_file="$WORK_DIR/SHA256SUMS"

    info "下载 ${asset_name}..."
    download_release_asset "$resolved_tag" "$asset_name" "$archive_file" \
      || die "下载 ${asset_name} 失败（tag: ${resolved_tag}）。若为私有仓库，请先执行 gh auth login 或设置 GITHUB_TOKEN。"

    if download_release_asset "$resolved_tag" "SHA256SUMS" "$sums_file"; then
      expected_hash=$(awk -v f="$asset_name" '$2 == f || $2 == ("*" f) { print $1; exit }' "$sums_file")
      if [ -n "$expected_hash" ]; then
        verify_sha256 "$archive_file" "$expected_hash"
        ok "SHA256 校验通过"
      else
        warn "SHA256SUMS 中未找到 ${asset_name}，跳过校验。"
      fi
    else
      warn "未找到 SHA256SUMS，跳过校验。"
    fi
  fi

  stop_existing_service
  install_release_bundle "$archive_file" "$resolved_tag"
  handle_native_gemini_app
  maybe_run_setup
  ensure_gemini_login

  printf '\n%s安装完成：%s v%s%s 直接输入 %s%s%s 开始使用（旧名字 %s 仍然可用）。\n' \
    "$C_GREEN$C_BOLD" "$CLI_NAME" "$installed_ver" "$C_RESET" "$C_BOLD" "$CLI_NAME" "$C_RESET" "$LEGACY_CLI_NAME"
}

main "$@"
