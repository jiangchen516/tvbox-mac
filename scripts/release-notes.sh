#!/usr/bin/env bash
# 发布页的说明：安装方法 + CHANGELOG 里这一版的内容。推送 v* tag 时由 GitHub 运行。
# 用法: bash scripts/release-notes.sh 0.5.0
set -euo pipefail
cd "$(dirname "$0")/.."

# 标题里还写着「未发布」的不算：日期没填就不发布
changes=$(awk -v heading="## $1 — 20" 'index($0, heading) == 1 { found = 1; next } /^## / { found = 0 } found' CHANGELOG.md)
[ -n "$changes" ] || { echo "error: CHANGELOG.md 里没有写好日期的 $1" >&2; exit 1; }

cat <<'NOTES'
## 安装

- **推荐**：按 [README](https://github.com/jiangchen516/tvbox-mac#安装) 用 `bash scripts/setup.sh` 安装，会一起装好 jar 源（`csp_`）需要的安卓运行时。
- **只要应用**：下载下面的 `TVBoxMac.app.zip`。适用于 Apple 芯片、macOS 13 及以上；不含安卓部分，用不了 jar 源。
  应用没有经过苹果公证，解压后先在终端运行 `xattr -dr com.apple.quarantine TVBoxMac.app`，才能打开。

应用不含任何影视源，配置由使用者自行导入。

## 更新内容
NOTES
printf '%s\n' "$changes"
