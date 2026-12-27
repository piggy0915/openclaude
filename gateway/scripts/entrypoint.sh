#!/bin/bash
set -e

echo "=== Running custom entrypoint script ==="
echo "=== Running as user: $(whoami) (UID: $(id -u)) ==="

# 如果以 root 运行，修复权限
if [ "$(id -u)" = "0" ]; then
    echo "=== Fixing permissions (running as root) ==="
    
    # 修复 /home/agent 目录权限
    if [ -d "/home/agent" ]; then
        # 修复所有权
        chown -R 10000:10000 /home/agent 2>/dev/null || true

        # ⚠️ 例外：HERMES_HOME 顶层必须属于 gateway 用户（root）。
        # hermes_cli/gateway_runtime_discovery.py 的 _private_node() 用 expected_uid = os.getuid()
        # 校验目录与 gateway.sock 的 owner，gateway 以 root 运行时若目录属 10000，
        # `hermes -z` 会报 unsafe_control_path 而无法连网关。只改目录本身，不递归。
        chown 0:0 /home/agent/.hermes 2>/dev/null || true
        
        # 设置目录权限
        chmod -R 775 /home/agent 2>/dev/null || true
        chmod -R 775 /home/agent/.hermes 2>/dev/null || true
        
        # 2026-11-28 修：把 .hermes 顶层收紧回 755。
        # 上面 `chmod -R 775 /home/agent/.hermes` 会把顶层也设成 group-writable，
        # _private_node() 的 home_mode_unsafe 校验要求 group/other 不可写，
        # 775 → unsafe_control_path → gateway bootstrap 的 control listener unavailable。
        # 子项仍保持 775 供 agent 读写，只收紧顶层目录本身（不带 -R）。
        chmod 755 /home/agent/.hermes 2>/dev/null || true

        # 日志和会话目录需要写权限
        find /home/agent -type d \( -name "logs" -o -name "sessions" \) -exec chmod 775 {} \; 2>/dev/null || true
        find /home/agent -path "*/.hermes/logs" -type d -exec chmod 775 {} \; 2>/dev/null || true

        # 清理锁文件
        find /home/agent -name "*.lock" -type f -delete 2>/dev/null || true
        find /home/agent -name "*.db-wal" -type f -delete 2>/dev/null || true

        # 2026-11-28 修：清理 stale gateway control socket。
        # 上次实例非正常退出会留下 gateway.sock，新实例 bootstrap 连死 socket →
        # "control listener unavailable"。仅在没有活 gateway 时删，避免误删活连接。
        if ! pgrep -f 'hermes gateway run' >/dev/null 2>&1; then
            find /home/agent/.hermes -maxdepth 2 -type s -name '*.sock' -delete 2>/dev/null || true
        fi
        
        # SSH 密钥特殊权限
        if [ -f /home/agent/.ssh/id_rsa_hermes ]; then
            chmod 600 /home/agent/.ssh/id_rsa_hermes
        fi

        echo "✓ Permissions fixed"
    fi
fi

# SSH 密钥配置（如果从 root 复制）
if [ -f /root/.ssh/id_rsa_hermes ] && [ ! -f /home/agent/.ssh/id_rsa_hermes ]; then
    echo "Setting up SSH key for hermes user..."
    mkdir -p /home/agent/.ssh
    cp /root/.ssh/id_rsa_hermes* /home/agent/.ssh/ 2>/dev/null
    cp /root/.ssh/known_hosts /home/agent/.ssh/ 2>/dev/null
    chown -R 10000:10000 /home/agent/.ssh 2>/dev/null
    chmod 700 /home/agent/.ssh
    chmod 600 /home/agent/.ssh/id_rsa_hermes 2>/dev/null
    echo "✓ SSH key configured"
fi

# 确保全局 npm 命令可用（2026-09-14 修正）
#   npm -g 的包实际落在 /usr/local/lib/node_modules，命令软链在 /usr/local/bin（PATH 已含）
#   旧代码写死 /usr/lib/node_modules（Debian 老布局）→ 一直误报 "not found at expected path"
for _c in openclaude reasonix; do
    if command -v "$_c" >/dev/null 2>&1; then
        echo "✓ $_c available: $(command -v "$_c")"
    else
        echo "⚠ $_c not found in PATH —— 检查 Dockerfile.base 的 npm install -g 是否成功"
    fi
done

# ── AgentChat skills 链接（运行时建链，进卷生效）──
# 2026-08-20 修正：Dockerfile 构建时建链会被 hermes_data_volume 遮蔽（卷覆盖镜像层），
# 链接永远进不了卷。改在 entrypoint 每次启动时建链，Hermes 才能加载 AgentChat skills。
if [ -d /opt/agentchat/skills ]; then
    echo "=== Linking AgentChat skills into ~/.hermes/skills ==="
    mkdir -p /home/agent/.hermes/skills
    for s in AgentChat-OneWeb AgentChat-IndependentTasks AgentChat-WebSubAgent; do
        if [ -d "/opt/agentchat/skills/$s" ] && [ ! -e "/home/agent/.hermes/skills/$s" ]; then
            ln -sfn "/opt/agentchat/skills/$s" "/home/agent/.hermes/skills/$s"
            echo "✓ linked $s"
        elif [ -e "/home/agent/.hermes/skills/$s" ]; then
            echo "✓ $s already present (skip)"
        fi
    done
else
    echo "⚠ /opt/agentchat/skills not found — AgentChat skills skipped"
fi

# ── CDP Chrome（替代 s6 chrome-cdp：本镜像 PID1=entrypoint.sh，s6-overlay 不生效）──
# 2026-08-18 修复：原 Dockerfile 的 s6 chrome-cdp 服务永远不会被拉起，
# 因为容器入口是 entrypoint.sh（exec hermes gateway run），没有 s6-svscan。
# 这里按 AGENTCHAT_CHROME_CDP 开关启动 Xvfb + CDP Chrome，登录态在 /opt/data/chrome-profile。
if [ -n "${AGENTCHAT_CHROME_CDP:-}" ] && [ "${AGENTCHAT_CHROME_CDP}" != "0" ]; then
    echo "=== Starting CDP Chrome (AGENTCHAT_CHROME_CDP=${AGENTCHAT_CHROME_CDP}) ==="
    export DISPLAY=:99
    pgrep -x Xvfb >/dev/null 2>&1 || { Xvfb :99 -screen 0 1280x800x24 -ac >/dev/null 2>&1 & sleep 2; }
    # 2026-09-20：dev-browser 会往同一目录装自己的 chromium-1208 → head -1 会选到它（旧版）；
      # 改为取版本最高者，保证 CDP Chrome 用镜像内那套（Chrome 151）。
      CHROME="$(ls -d /opt/hermes/.playwright/chromium-*/chrome-linux64/chrome 2>/dev/null | sort -V | tail -1)"
    if [ -n "$CHROME" ] && ! curl -s -m 2 http://127.0.0.1:9222/json/version >/dev/null 2>&1; then
        # 2026-09-20 自愈：容器重建/重启后 /opt/data/chrome-profile 会残留上一实例的 Singleton 锁，
        # 新 Chrome 会报 process_singleton_posix: "The profile appears to be in use …" 并直接退出。
        # 仅在确认没有 chrome 存活时清锁（避免误删活锁）。
        if ! pgrep -f "chrome-linux64/chrome" >/dev/null 2>&1; then
            rm -f /opt/data/chrome-profile/Singleton* 2>/dev/null || true
        fi
        mkdir -p /opt/data/chrome-profile
        nohup "$CHROME" \
            --remote-debugging-port=9222 --remote-debugging-address=127.0.0.1 \
            --no-sandbox --disable-gpu --disable-dev-shm-usage \
            --disable-blink-features=AutomationControlled --disable-background-networking \
            --disable-field-trial-config --no-first-run --no-default-browser-check \
            --user-data-dir=/opt/data/chrome-profile --window-size=1280,800 \
            "https://www.kimi.com/" >/tmp/chrome-cdp.log 2>&1 &
        echo "✓ CDP Chrome started (PID $!) → http://127.0.0.1:9222"
    else
        echo "⚠ CDP Chrome skip (CHROME='$CHROME' or 9222 already up)"
    fi
else
    echo "⚠ AGENTCHAT_CHROME_CDP not set — CDP Chrome disabled"
fi

# —— Ekko MCP 回连转发（2026-09-11）——
# 共享 config.yaml 中 Ekko MCP 的 HERMES_WEB_UI_URL 固定 http://127.0.0.1:6060，
# 而 6060 只在 hermes-webui 容器内监听；本容器用 socat 建本地回环转发，使 Ekko 工具同样可用。
if command -v socat >/dev/null 2>&1 && ! grep -qi ':17AC' /proc/net/tcp 2>/dev/null; then
    socat TCP-LISTEN:6060,bind=127.0.0.1,fork,reuseaddr TCP:hermes-webui:6060 >/tmp/socat-6060.log 2>&1 &
    echo "✓ Ekko MCP 回连转发 127.0.0.1:6060 -> hermes-webui:6060 (PID $!)"
else
    echo "⚠ socat 转发跳过（socat 缺失或 6060 已监听）"
fi

# —— 官方 Web Dashboard（2026-09-26 启用）——
# 镜像内 s6 服务 `dashboard`（docker/s6-rc.d/dashboard/run）在本栈**不生效**：
# 容器入口是 entrypoint.sh（exec hermes gateway run），没有 s6-svscan —— 与上面 CDP Chrome 同一原因。
# 因此这里按同一套开关手动后台拉起。开关/参数与镜像 s6 run 脚本保持一致
# （HERMES_DASHBOARD 为真值且非 0/false；--host 0.0.0.0 --port 9119 --no-open），宿主端口映射 9119。
# 鉴权：0.0.0.0 绑定会强制鉴权门，没有已注册 provider 会 fail closed；
#       凭据在 config.yaml 的 dashboard.basic_auth（scrypt 哈希 + 固定 secret，无明文）。
if [ -n "${HERMES_DASHBOARD:-}" ] && [ "${HERMES_DASHBOARD}" != "0" ] && [ "${HERMES_DASHBOARD}" != "false" ]; then
    if curl -s -m 2 "http://127.0.0.1:${HERMES_DASHBOARD_PORT:-9119}/api/status" >/dev/null 2>&1; then
        echo "✓ Web Dashboard 已在运行（端口 ${HERMES_DASHBOARD_PORT:-9119}）"
    else
        nohup /opt/hermes/.venv/bin/hermes dashboard \
            --host "${HERMES_DASHBOARD_HOST:-0.0.0.0}" \
            --port "${HERMES_DASHBOARD_PORT:-9119}" --no-open \
            >/tmp/dashboard.log 2>&1 &
        echo "✓ Web Dashboard started (PID $!) → http://${HERMES_DASHBOARD_HOST:-0.0.0.0}:${HERMES_DASHBOARD_PORT:-9119}（日志 /tmp/dashboard.log）"
    fi
else
    echo "⚠ HERMES_DASHBOARD not set — Web Dashboard disabled"
fi

export PATH="/home/agent/.local/bin:$PATH"
# ── 最终启动 ──
# 2026-09-11：/app 已从 hermes 容器移除（改由镜像提供，Ekko MCP 固化在 /opt/ekko/bin），
# 本容器固定走 gateway。
# 2026-09-11 uid 统一：gateway 以 root 运行。
#   原 `su hermes(10000)` 与 webui 容器（Ekko Studio，以 root 运行并写共享 HERMES_HOME）
#   产生 uid 冲突：auth.json / .skills_prompt_snapshot.json / shared/nous_auth.json 由 webui
#   以 0600 root 写入，10000 读不到 → nous-auth-keepalive 线程反复崩溃；
#   且 10000 无法进入 /root(0700) → 该容器的 SSH 终端后端不可用。
#   两容器统一为 root 后冲突消失（agent 本就在 webui 容器以 root 执行，无新增暴露面）。
#   compose 已设 HERMES_ALLOW_ROOT_GATEWAY=1。

# —— 编码工具链引导（2026-09-19；v4 镜像薄壳优先）——
# 首选镜像内薄壳 /opt/hermes/coding-agents/run-bootstrap.sh（自包含：卷没挂也能跑），
# 它内部再优先 exec 卷内 /opt/data/coding-agents/bootstrap.sh（改行为不必重建镜像）；
# 镜像内缺失时（未重建的旧镜像）回退卷内薄壳。幂等、无密钥、失败不阻断启动（if 块规避 set -e）。
CA_BS=/opt/hermes/coding-agents/run-bootstrap.sh
[ -x "$CA_BS" ] || CA_BS=/opt/data/coding-agents/run-bootstrap.sh
if [ -x "$CA_BS" ]; then
    "$CA_BS" || echo "⚠ coding-agents bootstrap 失败（不阻断启动）"
else
    echo "ℹ coding-agents bootstrap 未安装（跳过引导）"
fi

# ── 依赖环境刷新（2026-12-24 补；2026-12-24 20:xx 修）──────────────────────
# 上游 docker/stage2-hook.sh 在每次 boot 调 pm.recovery.refresh_dependencies；本栈用自研
# entrypoint（无 s6 stage2）→ 这里补。
# ⚠ 不要直接调 refresh_dependencies：它把「镜像 shipped 的 extras」全集并入 recorded，
#   而镜像 shipped 含 neutts（py<3.14 专属）→ 在 py3.14 上被 _feature_policy 硬拒
#   （extras ['neutts'] are not supported by this Python/platform），并把 facts 写成
#   stamp=stale / environment=None → 全栈退回镜像 venv + 每次 CLI 打 out-of-sync 告警
#   （2026-12-24 20:11 boot 实测踩中）。
# 正确做法：先问 venv_is_current()；只有真的不 current（镜像 uv.lock 真的变了）才走
#   pm sync（explicit，extras=None → 沿用 recorded 子集，不做 shipped 并集/平台校验）。
if [ -z "${HERMES_SKIP_DEP_REFRESH:-}" ] && [ -f /opt/hermes/pm/install.py ]; then
    echo "=== dependency refresh (conditional) ==="
    /opt/hermes/.venv/bin/python3 - <<'PY' 2>&1 | sed 's/^/[dep-refresh] /' || echo "⚠ dep-refresh 失败（不阻断启动）"
from pathlib import Path
import pm
from pm.environments import selected_venv, install_state_dir
from pm.paths import repo_root
from hermes_cli.runtime_state import collect_generations
root = repo_root()
try:
    cur = pm.venv_is_current()
except Exception as exc:
    print("venv_is_current raised:", exc); cur = False
# 2026-12-26 补：facts.resolved_lock 指向已不存在的 generation workspace/uv.lock 时，
# 任何 pm 写操作（插件更新的 dependency-sync、pm install）都会 FileNotFoundError 失败
# （实测 feishu 自动更新 12:03 失败：.../workspace/uv.lock No such file）。
# 这里先探测并自愈：摘掉悬空 resolved_lock + stamp，强制走一次显式 sync 重建 generation。
try:
    import json as _json
    from pm.environments import runtime_facts_path
    _fp = runtime_facts_path(root)
    _d = _json.loads(_fp.read_text(encoding="utf-8"))
    _v = (_d.get("packages") or {}).get("venv") or {}
    _rl = _v.get("resolved_lock")
    if _rl and not Path(_rl).is_file():
        print("stale resolved_lock (missing on disk):", _rl, "-> heal")
        _v.pop("resolved_lock", None)
        _v.pop("stamp", None)
        _fp.write_text(_json.dumps(_d, indent=1), encoding="utf-8")
        cur = False
except Exception as exc:
    print("resolved_lock check skipped:", exc)
print("venv current:", cur)
if not cur:
    pm.sync_venv(explicit=True)
    print("after sync venv current:", pm.venv_is_current())
try:
    removed = collect_generations(root, min_age_seconds=0)
    print("collected", len(removed), "unused dependency generations")
except Exception as exc:
    print("collect generations skipped:", exc)
PY
fi

# ── 镜像额外 pip 包 → generation venv（2026-12-25 补）──────────────────────
# Dockerfile.base 用 pip 往 /opt/hermes/.venv 装的包（qdrant-client/crawl4ai/
# faster-whisper/yt-dlp/pandas/openpyxl/pymupdf/dingtalk 等）不在 uv.lock 里，
# PM generation venv（uv sync）默认没有 → 一旦 vol generation 取代镜像 venv，
# qdrant 记忆 provider 等就不可用。这里在起 gateway 前把镜像有、generation 缺的
# site-packages 条目补进去（幂等；SYNC_GEN_EXTRAS=0 可关）。
if [ -f /home/agent/scripts/sync-gen-extras.py ] && [ -z "${SYNC_GEN_EXTRAS_SKIP:-}" ]; then
    echo "=== sync image extras into generation venv ==="
    ( cd /opt/hermes && /opt/hermes/.venv/bin/python3 /home/agent/scripts/sync-gen-extras.py ) 2>&1 \
        | sed 's/^/[gen-extras] /' || echo "⚠ gen-extras 同步失败（不阻断启动）"
fi

# ── git 走 SSH：写 ~/.gitconfig（2026-12-25 补）──────────────────────────────
# 本机 https://github.com 被按域名阻断（SSH 可用）。镜像在 /etc/gitconfig 写了
# url.<git@github.com>.insteadOf，但 Hermes 的插件 git 操作带 GIT_CONFIG_NOSYSTEM=1
# （_subprocess_compat.py）→ 不读系统配置 → 插件自动更新 clone 走 https 必超时
# （"auto-apply of feishu not applied ... curl 28"）。这里补 global 级 ~/.gitconfig。
for _gh in /root /opt/data /home/agent; do
    [ -d "$_gh" ] || continue
    if [ ! -f "$_gh/.gitconfig" ] && ! grep -q "git@github.com:" "$_gh/.gitconfig" 2>/dev/null; then
        printf '[url "git@github.com:"]\n\tinsteadOf = https://github.com/\n\tinsteadOf = git://github.com/\n' > "$_gh/.gitconfig"
        echo "[gitcfg] wrote $_gh/.gitconfig (github https -> ssh)"
    fi
done

echo "=== Starting Hermes gateway (uid=$(id -u)) ==="
# ── Studio 任务卡三件套提升为 core tools（2026-11-01 补）─────────────────
# 背景：tools/tool_search.py 把 MCP 工具默认归入 deferred 目录（只能经 tool_call 桥调用），
#   而 ekko_studio_{update_plan,list_session_tasks,update_session_tasks} 每轮都要用。
# 做法：幂等补丁把它们写进 /opt/hermes/toolsets.py 的 _HERMES_CORE_TOOLS。
# 位置：/opt/hermes 属镜像层 —— 容器**重建**即丢（实测 11-01 重建后补丁消失），
#   故放在 entrypoint 每次启动重打；补丁脚本本身在持久卷 /opt/data。
# 必须早于 gateway 启动（toolsets 在进程启动时导入）。失败不阻断启动。
if [ -f /opt/data/scripts/apply-studio-core-tools.py ]; then
    /opt/hermes/.venv/bin/python3 /opt/data/scripts/apply-studio-core-tools.py 2>&1         | sed "s/^/[studio-core] /" || echo "⚠ studio-core-tools 补丁失败（不阻断启动）"
fi
# ── Studio MCP 401 提示补强（2026-11-01 补）────────────────────────────
# 背景：/opt/ekko/bin/ekko-studio-mcp.mjs 的 authHint() 只说 "token was not accepted"，
#   而真因多是 profiles/<p>/.model-run-token 这份 1 小时 JWT 过期（只有 Studio run 启动时才重写，
#   纯 CLI 轮次永不刷新）→ 报错把人往配置上带偏。补丁让 401 直接给出 exp/剩余时长与修复动作。
# 位置：/opt/ekko 属镜像层，重建即丢 → 与 studio-core-tools 一样在此重打；脚本在持久卷 /opt/data。
if [ -f /opt/data/scripts/apply-studio-mcp-authhint.py ]; then
    python3 /opt/data/scripts/apply-studio-mcp-authhint.py 2>&1         | sed "s/^/[studio-authhint] /" || echo "⚠ studio-authhint 补丁失败（不阻断启动）"
fi
# ── 上游 config 迁移器（2026-09-26 补）────────────────────────────────
# 上游 docker/stage2-hook.sh 会在每次 boot 执行 docker_config_migrate.py：
#   config 键名/结构迁移 + 自动备份到 backups/config/（幂等、可 HERMES_SKIP_CONFIG_MIGRATION 关闭）。
# 本栈用自研 entrypoint（无 s6 stage2）→ 这里补上，否则上游改 config 结构时我们的配置会静默不生效。
# 2026-11-10 修（连续失败根因）：原以 uid 10000 运行会必然失败
#   Permission denied: '/home/agent/.hermes/.config_xxxx.tmp'
#   —— 写配置时 mkstemp_beside 把临时文件建在 config.yaml 同目录，而该目录
#   必须属 root（见上方 chown 0:0 注释：gateway 以 root 运行，_private_node 要求
#   home 目录属主 == gateway uid，否则 `hermes -z` 报 unsafe_control_path）。
#   两个要求直接冲突 ⇒ 迁移永远做不到，config 版本卡在旧值（实测 52→53 连败）。
# 现改以 root 运行（该目录本就 root 可写），跑完把 config.yaml/.env 属主归一为
#   hermes(10000) —— 与服务侧读写口径一致；目录本身保持 root:root 775 不动。
#   注：组写位不放宽（home_mode_unsafe 会误判），也不动 o+w。
if [ -f /opt/hermes/scripts/docker_config_migrate.py ] && [ -z "${HERMES_SKIP_CONFIG_MIGRATION:-}" ]; then
    echo "=== config migration (docker_config_migrate.py) ==="
    /opt/hermes/.venv/bin/python3 /opt/hermes/scripts/docker_config_migrate.py 2>&1 | sed 's/^/[config-migrate] /'
    for _f in /home/agent/.hermes/config.yaml /home/agent/.hermes/.env; do
        [ -f "$_f" ] && chown 10000:10000 "$_f" 2>/dev/null || true
    done
    echo "[config-migrate] done（失败不阻断；配置有 10 分钟快照可回滚）"
fi

# —— Our Free Model standalone（2026-10-19）——
# 容器 pid1 是 docker-init + 单进程收尾，没有运行时 supervisor，
# 故在此挂自启：源码与数据在持久卷 /opt/data（重建容器不丢）。
# 端口 18900 仅回环，供本容器内的 Hermes 调用；跨机器请用 226(:18901)。
if [ -x /opt/data/scripts/ofm-supervise.sh ]; then
    /opt/data/scripts/ofm-supervise.sh || echo "⚠ ofm-supervise 启动失败（不阻断启动）"
else
    echo "ℹ ofm-supervise 未安装（跳过）"
fi

# —— OpenCode（2026-11-08 改为纯 CLI 形态，对齐 openclaude / reasonix）——
# 二进制由 hermes-base 9.6 节提供（/usr/local/bin/opencode 是 XDG 重定向包装脚本），
# 配置在持久卷 /opt/data/opencode/config/opencode/opencode.jsonc。
#
# 不再常驻 `opencode serve`：openclaude 与 reasonix 都是「用则起、用完退」的纯 CLI，
# opencode 按同一口径使用 —— `oc "<task>"`（opencode-run.sh）已带 --standalone，
# 自带临时 server，无需后台进程。常驻 serve 只会在 `ps` 里多两个 daemon
# （`serve --port 4096` 与 CLI 按需拉起的 `serve --service`），并让 IDEA 侧看到重复入口。
#
# 需要恢复常驻服务时：/opt/data/scripts/opencode-serve.sh start
if [ -x /opt/data/scripts/opencode-serve.sh ]; then
    /opt/data/scripts/opencode-serve.sh stop >/dev/null 2>&1 || true   # 清掉历史遗留实例
fi

# 同步 opencode 配置里的 provider 密钥（配置里是 {env:VAR} 引用，不落盘）
if [ -f /opt/data/scripts/opencode-sync-keys.py ]; then
    /opt/hermes/.venv/bin/python3 /opt/data/scripts/opencode-sync-keys.py 2>&1 | sed "s/^/[opencode-keys] /" || echo "⚠ opencode 密钥同步失败（不阻断启动）"
else
    echo "ℹ opencode-sync-keys 未安装（跳过）"
fi
# 创建 oc 封装软链（/usr/local/bin 属镜像层，容器重建会丢）
if [ -x /opt/data/scripts/opencode-run.sh ] && [ ! -e /usr/local/bin/oc ]; then
    ln -s /opt/data/scripts/opencode-run.sh /usr/local/bin/oc && echo "[opencode] 已建 oc 封装软链"
fi

# ── DeepSeek Harness（dsh）──
# dsh 二进制来自 Studio 的 coding-agent npm（容器与宿主同一份卷），无需镜像层。
# 这里只做两件事：① 确保 hermes profile 存在 ② 重建 dx 封装软链。两者都幂等。
if [ -x /opt/data/scripts/dsh-bootstrap.sh ]; then
    # profile 已存在时该脚本只打印一行并退出，启动开销可忽略
    /opt/data/scripts/dsh-bootstrap.sh 2>&1 | sed 's/^/[dsh] /' || echo "⚠ dsh profile 引导失败（不阻断启动）"
fi
if [ -x /opt/data/scripts/dsh-run.sh ] && [ ! -e /usr/local/bin/dx ]; then
    ln -s /opt/data/scripts/dsh-run.sh /usr/local/bin/dx && echo "[dsh] 已建 dx 封装软链"
fi

exec /opt/hermes/.venv/bin/hermes gateway run
