#!/usr/bin/env bash
# 从冷启动重放一遍真实使用：启动 → 搜首页海报 → 打开几个源 → 播放，报告哪一步有问题。
# 用的是 App 自己的代码和界面，但模拟器、端口、数据都另有一套：不影响正在使用的 App，不弹窗也不出声。
#
# 用法:
#   bash scripts/replay-check.sh          # 搜首页热门剧集的第一部
#   bash scripts/replay-check.sh 片名     # 搜指定的片名
#
# 约 2 分钟，代码改动过时另加编译。会联网访问你配置里的源；个别源失效不算问题，看最后的结论。
# 返回 0 通过，1 有问题，2 没跑起来。详细日志在 .build/replay/player.log。
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "❌ $1" >&2; exit 2; }
case "${1:-}" in -h|--help) sed -n '2,10p' "$0"; exit 0 ;; esac

WORK="$PWD/.build/replay"
OUT="$WORK/bin"
SDK="$HOME/Library/Android/sdk"
APK="$PWD/.build/AndroidDexBridge-release.apk"
SUPPORT="$HOME/Library/Application Support/TVBoxMac"
AVD=TVBoxMac_Light   # 和 App 一样：有精简版就用精简版，没有才用以前的完整版
[ -d "$SUPPORT/managed-android-runtime/avd/$AVD.avd" ] || AVD=TVBoxMac_Runtime
AVD_SOURCE="$SUPPORT/managed-android-runtime/avd/$AVD.avd"
DATA="$WORK/home/Library/Application Support/TVBoxMac"

[ -x "$SDK/emulator/emulator" ] && [ -d "$AVD_SOURCE" ] && [ -f "$APK" ] \
  || fail "缺少 Android 运行时，先运行 bash scripts/setup.sh"
[ -f "$SUPPORT/configs.json" ] || fail "还没有配置，先在 App 里导入"

# 占用某个 console 端口的模拟器进程（App 用 5556，这里用 5560）
emulator_pid() { pgrep -f "^$SDK/emulator/qemu.* -port $1( |\$)" | head -1 || true; }
[ -z "$(emulator_pid 5560)" ] || fail "另一次重放还在运行"

# 1. 独立的模拟器：复制 App 的那一份（APFS 克隆，不占额外空间），只有第一次需要
mkdir -p "$OUT" "$DATA" "$WORK/avd/$AVD.avd"
if [ ! -f "$WORK/avd/$AVD.ini" ]; then
  [ -z "$(emulator_pid 5556)" ] || fail "第一次运行要复制模拟器，请先退出 TVBoxMac 再试（以后不用退出）"
  echo "▶ 复制一份独立的模拟器…"
  for f in "$AVD_SOURCE"/*; do
    case "$f" in *.lock|*/saved-state.txt) ;; *) cp -cR "$f" "$WORK/avd/$AVD.avd/" ;; esac
  done
  printf 'avd.ini.encoding=UTF-8\npath=%s\ntarget=android\n' "$WORK/avd/$AVD.avd" \
    > "$WORK/avd/$AVD.ini"
fi

# 2. 独立的数据：只带上配置
cp "$SUPPORT/configs.json" "$DATA/"

# 3. 编译：App 源码 + scripts/replay/main.swift，没改动就跳过
stale() { [ ! -e "$1" ] || [ -n "$(find "${@:2}" -newer "$1" -name '*.swift' | head -1)" ]; }
compile() {
  swiftc -Onone -j 8 -I "$OUT" "$@" > "$OUT/compile.log" 2>&1 \
    || { grep "error:" "$OUT/compile.log" | head -5 >&2; fail "编译失败，见 $OUT/compile.log"; }
}
if stale "$OUT/tvboxmac-replay" TVBoxMacCore/Sources TVBoxMac/Sources scripts/replay; then
  echo "▶ 编译…"
  # shellcheck disable=SC2046  # 源码路径里没有空格
  {
    compile -parse-as-library -module-name TVBoxMacCore -emit-module -emit-module-path "$OUT/TVBoxMacCore.swiftmodule" \
      -emit-library -static -o "$OUT/libTVBoxMacCore.a" $(find TVBoxMacCore/Sources -name '*.swift')
    # App 自带 @main，改掉入口函数名才能和 main.swift 链接到一起
    compile -parse-as-library -enable-testing -module-name TVBoxMac -emit-module -emit-module-path "$OUT/TVBoxMac.swiftmodule" \
      -Xfrontend -entry-point-function-name -Xfrontend TVBoxMac_main \
      -emit-library -static -o "$OUT/libTVBoxMac.a" $(find TVBoxMac/Sources -name '*.swift')
    compile scripts/replay/main.swift "$OUT/libTVBoxMac.a" "$OUT/libTVBoxMacCore.a" -o "$OUT/tvboxmac-replay"
  }
fi

# 4. 运行。中途退出或崩溃时也要关掉自己的模拟器和 ADB
export ANDROID_ADB_SERVER_PORT=5039
export ADB_LOCAL_TRANSPORT_MAX_PORT=5553   # 不去扫描、连接 App 的模拟器
cleanup() {
  local pid; pid=$(emulator_pid 5560)
  [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  "$SDK/platform-tools/adb" kill-server >/dev/null 2>&1 || true
}
trap cleanup EXIT

status=0
CFFIXED_USER_HOME="$WORK/home" REPLAY_DIR="$WORK" REPLAY_SDK="$SDK" REPLAY_APK="$APK" \
  "$OUT/tvboxmac-replay" "$@" 2> "$WORK/stderr.log" || status=$?
if [ "$status" -gt 2 ]; then
  echo "❌ 有问题：程序崩溃（状态 ${status}），见 .build/replay/stderr.log 和 ~/Library/Logs/DiagnosticReports" >&2
  status=1
fi
[ "$status" -eq 0 ] || echo "   详细日志：.build/replay/player.log" >&2
exit "$status"
