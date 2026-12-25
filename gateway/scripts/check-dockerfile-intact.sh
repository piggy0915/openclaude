#!/bin/bash
# 构建文件完整性守卫：检测 Dockerfile.base / Dockerfile 是否被写坏（截断/缺段）。
#
# 背景：2026-11-10 与 2026-12-21 两次发生 Dockerfile.base 被写成 16384 字节（=16KB 整）的残档：
#   文件尾部整段丢失，但恰好断在注释里，于是 docker build 一路成功、镜像却少了
#   /opt/{ekko,agentchat,ai-video-transcriber,archify,book-to-skill,serena-venv,bun}、
#   /usr/local/bin/{codegraph,opencode}、/opt/hermes/.playwright、/opt/hermes/.whisper 约 2.4GB 内容。
#   下游症状：7 个 MCP server 全 parked（Cannot find module '/opt/ekko/bin/ekko-studio-mcp.mjs'）。
#
# 用法：  scripts/check-dockerfile-intact.sh
#         scripts/check-dockerfile-intact.sh Dockerfile.base
# 退出码：0 正常；1 发现截断/缺段/COPY 源缺失
set -u
cd "$(dirname "$0")/.." || exit 2

FILES=("$@")
if [ ${#FILES[@]} -eq 0 ]; then
  FILES=(Dockerfile.base Dockerfile)
fi

SENTINEL='# END-OF-DOCKERFILE —— 本行必须是文件最后一行；不是则说明文件又被截断了'
fail=0
for f in "${FILES[@]}"; do
  [ -f "$f" ] || { echo "[fail] 缺失文件: $f"; fail=1; continue; }
  bytes=$(stat -c %s "$f")
  lines=$(wc -l < "$f")
  last=$(tail -n 1 "$f")

  if [ $((bytes % 16384)) -eq 0 ]; then
    echo "[WARN] $f 恰好 $bytes 字节（16KB 整数倍）—— 高度怀疑被截断"
  fi

  base_like=0
  case "$(basename "$f")" in Dockerfile.base*) base_like=1;; esac
  if [ "$base_like" = "1" ]; then
    [ "$last" = "$SENTINEL" ] || { echo "[fail] $f 末行不是哨兵 -> 尾段丢失"; fail=1; }
    # 段断言按当前（原生安装）Dockerfile.base 的结构校准 2026-12-21：
    for section in '# 4) Python 环境与依赖' '# 5.1) codegraph' \
                   'COPY app/bin/ekko-studio-mcp.mjs' 'COPY agentchat-framework/ /opt/agentchat/' \
                   'COPY book-to-skill/ /opt/book-to-skill/' 'COPY archify-src/archify/ /opt/archify/' \
                   'COPY ai-video-transcriber/ /opt/ai-video-transcriber/' \
                   'COPY whisper-model/ /opt/hermes/.whisper/' \
                   '# 8.2 Serena' '# 9.5) Bun' '# 9.6) OpenCode'; do
      grep -qF "$section" "$f" || { echo "[fail] $f 缺段: $section"; fail=1; }
    done
  fi

  if grep -qE 'SALVAGE_IMAGE|COPY --from=salvage' "$f"; then
    echo "[fail] $f 仍引用旧镜像救援阶段（SALVAGE/salvage）—— 必须原生安装"
    fail=1
  fi

  missing=$(grep -oE '^COPY [^ ]+' "$f" 2>/dev/null | awk '{print $2}' | while read -r src; do
    case "$src" in --*) continue;; esac
    [ -e "$src" ] || echo "COPY源缺失: $src"
  done)
  if [ -n "$missing" ]; then
    echo "[fail] $f 构建上下文缺源:"
    echo "$missing" | sed 's/^/        /'
    fail=1
  fi

  printf '[ok] %-14s %8s 字节 / %4s 行\n' "$f" "$bytes" "$lines"
done

if [ $fail -ne 0 ]; then
  echo
  echo "结论：构建文件不可信，先修复再 build。恢复口径见技能 devops/hermes-plugin-upgrade-breakage"
  echo "      「重建后组件成片消失：先查 Dockerfile 是否被截断」。"
  exit 1
fi
echo "结论：全部通过"
