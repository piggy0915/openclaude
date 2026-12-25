#!/usr/bin/env bash
# ============================================================
# Hermes gateway "control listener unavailable" 诊断脚本
# 用法：在 docker-compose.yml 所在目录执行：
#   bash diagnose-gateway.sh 2>&1 | tee gateway-diagnose.txt
# 说明：只读取信息，不修改/删除任何文件。
# ============================================================
set -u

hr() { echo; echo "===== $* ====="; }

hr "[1] 容器状态（关注是否反复重启 / Restarting）"
docker compose ps hermes hermes-webui 2>/dev/null \
  || docker ps -a --filter name=hermes --filter name=hermes-webui

hr "[2] gateway 相关环境变量（确认门控变量是否生效）"
docker exec hermes env 2>/dev/null \
  | grep -Ei 'gateway|hermes_home|allow_root|api_server|dashboard|write_safe' \
  | sort || echo "(容器未运行，跳过)"

hr "[3] HERMES_HOME 里的控制文件 / 残留锁 / stale socket"
# hermes 的 HERMES_HOME=/home/agent/.hermes -> 宿主 ./data/hermes
find data/hermes -maxdepth 5 \
  \( -name '*.sock' -o -iname '*pid*' -o -name '*.lock' \
     -o -iname '*control*' -o -iname '*gateway*' -o -name '*.fifo' \) \
  -printf '%TY-%Tm-%Td %TH:%TM  %u:%g  %m  %s  %p\n' 2>/dev/null \
  | sort || echo "(无匹配或目录不存在)"
# B_unified 2026-12-24 方案 B：webui 与 hermes 共用 HERMES_HOME（data/hermes）→ 原 .hermes-rt 已归档
echo "---- webui（与 hermes 同一 HERMES_HOME，见上 [3]）----"
find data/hermes -maxdepth 4 \
  \( -name '*.sock' -o -iname '*pid*' -o -name '*.lock' \) \
  -printf '%u:%g %m %s %p\n' 2>/dev/null | head -20 || echo "(无匹配)"

hr "[3.5] 确定性检查：HERMES_HOME 顶层权限（根因 #1）"
echo "要求：owner=root(uid=0)，mode 不含组写位（755 合格，775 不合格）"
stat -c 'owner=%U(uid=%u) mode=%a  %n' data/hermes data/hermes/. 2>/dev/null || echo "(目录不存在)"
echo "---- 残留 gateway.sock（根因 #2）----"
find data/hermes -maxdepth 2 -type s -name '*.sock' \
  -printf 'owner=%u mode=%m  %p\n' 2>/dev/null || echo "(无残留 socket)"
echo "---- entrypoint 里的关键四行 ----"
grep -nE 'chown 0:0 /home/agent/.hermes|chmod -R 775 /home/agent|.hermes|name "\*.lock"|gateway.sock|exec .*hermes gateway run' \
  scripts/entrypoint.sh 2>/dev/null || echo "(scripts/entrypoint.sh 未找到，请在容器里执行：docker exec hermes grep -nE 'chown|chmod|gateway.sock|exec' /home/agent/scripts/entrypoint.sh)"

hr "[4] 宿主端口监听（8642 API / 9119 Dashboard / 6060 webui）"
(ss -ltnp 2>/dev/null || netstat -ltnp 2>/dev/null) \
  | grep -E ':(8642|9119|6060|9222)\b' || echo "(无相关监听)"

hr "[5] 容器内进程（是否有多个 gateway / 僵尸）"
docker exec hermes ps -eo pid,ppid,user,stat,cmd 2>/dev/null \
  | grep -Ei 'hermes|gateway|supervis|uvicorn|dashboard|entrypoint' \
  | grep -v grep || echo "(容器未运行)"

hr "[6] 最近日志里 traceback 的上下文（真正的底层 bind/connect 错误通常在前面）"
docker logs hermes --tail 400 2>&1 \
  | grep -n -B12 -A6 -Ei 'listener unavailable|traceback|address already in use|permission denied|errno|gateway' \
  | tail -160 || echo "(无匹配)"

hr "[7] 卷挂载确认（确认 HERMES_HOME 确实落在 ./data/hermes）"
docker inspect hermes \
  --format '{{range .Mounts}}{{.Source}} -> {{.Destination}} ({{.Mode}}){{"\n"}}{{end}}' 2>/dev/null

hr "[8] 权限抽查（对照日志里的 'Fixing permissions'）"
stat -c '%U:%G  %a  %n' data/hermes data/hermes/* 2>/dev/null | head -40

hr "[9] entrypoint 里 gateway 调用点（需要在容器里看）"
docker exec hermes sh -c \
  "grep -nEi 'gateway run|gateway |control|sock|pid|lock|su |runuser' /home/agent/scripts/entrypoint.sh 2>/dev/null" \
  || echo "(无法读取 entrypoint.sh)"

echo
echo "诊断完成。请把 gateway-diagnose.txt 全文发回。"
