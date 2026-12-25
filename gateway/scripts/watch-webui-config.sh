#!/usr/bin/env bash
# 监视 webui 侧顶层配置，一旦有变化立即调用单向同步（轮询，默认 3 秒；无额外依赖）
set -u

# B_unified 2026-12-24 方案 B：webui 与 hermes 共用 HERMES_HOME=/home/agent/.hermes，
# compose 已无 .hermes-rt 挂载（webui→brain 单向同步/监听已失去对象）→ 本脚本废弃，直接退出。
if ! grep -qE "^[[:space:]]*-[[:space:]]*\$\{PWD\}/data/\.hermes-rt:" /home/user/gateway/docker-compose.yml 2>/dev/null; then
  echo "watch-webui-config.sh 已废弃（方案 B：单一 HERMES_HOME），跳过" >&2
  exit 0
fi
SRC=/home/user/gateway/data/.hermes-rt
SYNC=/home/user/gateway/scripts/sync-webui-to-brain.sh
INTERVAL=${SYNC_WATCH_INTERVAL:-3}
FILES=(config.yaml .env auth.json SOUL.md)

snapshot() { ( cd "$SRC" && sha256sum "${FILES[@]}" 2>/dev/null ) | sha256sum | cut -c1-16; }

# 启动先对一次：补上服务停机期间遗漏的变化
"$SYNC" --quiet
last=$(snapshot)

while true; do
  sleep "$INTERVAL"
  cur=$(snapshot)
  [ "$cur" = "$last" ] && continue
  last=$cur
  "$SYNC" --quiet
done
