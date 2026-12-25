#!/usr/bin/env python3
"""把镜像 /opt/hermes/.venv 里「Dockerfile.base 额外 pip 安装」的包补进 PM generation venv。

背景（2026-12-25 发现）：
  Dockerfile.base 用 pip/uv pip 往 /opt/hermes/.venv 装了一批不在 uv.lock 里的包
  （qdrant-client / crawl4ai / faster-whisper / yt-dlp / pandas / openpyxl / python-docx /
   pymupdf / edge-tts / lark-oapi / dingtalk-stream / firecrawl 等）。
  PM generation 的 venv 是 uv sync 按 uv.lock+pyproject 建的 → 不含这些包。
  一旦 vol 上的 generation 取代镜像 venv（pm install / 自动 rebuild 后就如此），
  qdrant 记忆 provider 等直接不可用（实测 import qdrant_client 失败）。

做法：复制 site-packages 里「镜像有、generation 没有」的条目（同解释器同架构，版本与镜像一致）。
  幂等；异常不阻断启动。env SYNC_GEN_EXTRAS=0 可关。
"""
from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path


def main() -> int:
    if os.environ.get("SYNC_GEN_EXTRAS", "1").strip() in ("0", "false", "no", "off"):
        print("disabled by SYNC_GEN_EXTRAS")
        return 0
    repo = Path("/opt/hermes")
    cands = sorted((repo / ".venv" / "lib").glob("python3*/site-packages"))
    img_site = cands[-1] if cands else None
    if not img_site or not img_site.is_dir():
        print("skip: image site-packages not found")
        return 0

    try:
        from pm.environments import selected_venv
        from pm.paths import repo_root
        gen_venv = Path(selected_venv(repo_root()))
    except Exception as exc:  # noqa: BLE001
        print("skip: cannot resolve selected venv:", exc)
        return 0
    if not gen_venv.is_dir() or gen_venv.resolve() == (repo / ".venv").resolve():
        print("skip: selected venv is the image venv")
        return 0
    gen_site = next((gen_venv / "lib").glob("python3*/site-packages"), None)
    if not gen_site or not gen_site.is_dir():
        print("skip: generation site-packages not found")
        return 0

    have = set(os.listdir(gen_site))
    missing = [x for x in sorted(os.listdir(img_site)) if x not in have and x != "__pycache__"]
    copied = 0
    for name in missing:
        src = img_site / name
        dst = gen_site / name
        try:
            if os.path.islink(src):
                os.symlink(os.readlink(src), dst)
            elif os.path.isdir(src):
                shutil.copytree(src, dst, symlinks=True)
            else:
                shutil.copy2(src, dst)
            copied += 1
        except Exception as exc:  # noqa: BLE001
            print(f"warn: copy {name} failed: {exc}")
    img_bin, gen_bin = repo / ".venv" / "bin", gen_venv / "bin"
    if img_bin.is_dir() and gen_bin.is_dir():
        for name in sorted(os.listdir(img_bin)):
            s, d = img_bin / name, gen_bin / name
            if d.exists() or os.path.islink(d) or not s.is_file():
                continue
            try:
                shutil.copy2(s, d)
                copied += 1
            except Exception:  # noqa: BLE001
                pass
    print(f"image-extra packages synced into generation: copied {copied}, gen_total={len(os.listdir(gen_site))}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
