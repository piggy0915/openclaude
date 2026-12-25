#!/usr/bin/env bash
# 单向同步：webui 侧设置 -> 脑侧（合并语义见同目录 sync-webui-to-brain.py 头部）

# B_unified 2026-12-24 方案 B：webui 与 hermes 共用 HERMES_HOME=/home/agent/.hermes，
# compose 已无 .hermes-rt 挂载（webui→brain 单向同步/监听已失去对象）→ 本脚本废弃，直接退出。
if ! grep -qE "^[[:space:]]*-[[:space:]]*\$\{PWD\}/data/\.hermes-rt:" /home/user/gateway/docker-compose.yml 2>/dev/null; then
  echo "sync-webui-to-brain.sh 已废弃（方案 B：单一 HERMES_HOME），跳过" >&2
  exit 0
fi
exec python3 /home/user/gateway/scripts/sync-webui-to-brain.py "$@"
