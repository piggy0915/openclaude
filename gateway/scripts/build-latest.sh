#!/usr/bin/env bash
# 打包最新镜像：base(main) → hermes → webui。失败即停，全程打时间戳。
set -euo pipefail
cd /home/user/gateway
ts() { date '+%F %T'; }
UPSTREAM=${UPSTREAM:-nousresearch/hermes-agent:main}
TAG_BASE=hermes-base:main
TAG_HERMES=hermes-agent:main
TAG_WEBUI=${WEBUI_IMAGE:-hermes-web-ui:0.8.15}
STAMP=$(date +%Y%m%d-%H%M%S)

echo "[$(ts)] == 0/4 pull upstream $UPSTREAM"
docker pull "$UPSTREAM"

echo "[$(ts)] == 1/4 backup old tags -> .bak-$STAMP"
for t in "$TAG_BASE" "$TAG_HERMES" "$TAG_WEBUI"; do
  docker tag "$t" "$t.bak-$STAMP" 2>/dev/null || true
done

echo "[$(ts)] == 2/4 build base  <- $UPSTREAM"
docker build -f Dockerfile.base --build-arg BASE_IMAGE="$UPSTREAM" -t "$TAG_BASE" .

echo "[$(ts)] == 3/4 build hermes <- $TAG_BASE"
docker build -f Dockerfile --build-arg BASE_IMAGE="$TAG_BASE" -t "$TAG_HERMES" .

echo "[$(ts)] == 4/4 build webui <- $TAG_BASE"
docker build -f app/Dockerfile --build-arg BASE_IMAGE="$TAG_BASE" -t "$TAG_WEBUI" app

echo "[$(ts)] == 完成"
docker images --format '{{.Repository}}:{{.Tag}}\t{{.ID}}\t{{.CreatedSince}}' | grep -E "hermes-base:main|hermes-agent:main|hermes-web-ui" | head -8
