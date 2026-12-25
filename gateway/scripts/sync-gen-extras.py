#!/usr/bin/env python3
"""把镜像 /opt/hermes/.venv 里的包补进当前 PM generation venv（版本感知）。

为什么需要（2026-12-25 查明）：
  - 上游镜像 Dockerfile 用 `pm.build_env --all-extras` 建 /opt/hermes/.venv；
  - 我们的 Dockerfile.base **重造** 了那个 venv（`python3 -m venv` + pip/uv pip install），
    并额外装了 uv.lock 里没有的包：qdrant-client / crawl4ai / pandas / openpyxl /
    python-docx / python-pptx / pymupdf / edge-tts / yt-dlp / faster-whisper /
    lark-oapi / dingtalk-stream / qrcode / websocket-client / psycopg 等；
  - 运行时一旦卷上的 PM generation 被选中（启用带 python 依赖的插件如 harness2 就必须
    建 generation），uv sync 只按 uv.lock+pyproject 的 extras（记录里 12 个）装 →
    镜像 venv 多出来的 154 个包全缺 → qdrant 记忆 provider 等不可用；
  - 上游的自动补齐（pm.recovery.refresh_dependencies→_baseline_gaps）在当前 stack 上
    会因镜像 shipped extras 含 neutts（py<3.14 marker）被 _feature_policy 拒而失败，
    所以 generation 到不了镜像的 55 extras 集合。

做法：以镜像 site-packages 的 dist-info 为准，对「generation 缺这个 dist-info」或
  「同名 dist-info 版本不同」的包，按该 dist-info 的 RECORD 顶层条目复制/覆盖进
  generation（同解释器同架构）。幂等；异常不阻断启动；SYNC_GEN_EXTRAS=0 可关。
"""
from __future__ import annotations

import os
import re
import shutil
import sys
import zipfile
from pathlib import Path


def _norm(name: str) -> str:
    return re.sub(r"[-_.]+", "-", name).lower()


def _dist_infos(site: Path) -> dict[str, Path]:
    out: dict[str, Path] = {}
    for p in site.iterdir():
        if p.is_dir() and p.name.endswith(".dist-info"):
            out[_norm(p.name[: -len(".dist-info")])] = p
    return out


def _version(dist: Path) -> str:
    try:
        with zipfile.ZipFile(dist, "r") as z:
            for n in z.namelist():
                if n.lower().endswith("/metadata"):
                    for line in z.read(n).decode("utf-8", "replace").splitlines():
                        if line.lower().startswith("version:"):
                            return line.split(":", 1)[1].strip()
    except Exception:  # noqa: BLE001
        pass
    try:
        for line in (dist / "METADATA").read_text("utf-8", "replace").splitlines():
            if line.lower().startswith("version:"):
                return line.split(":", 1)[1].strip()
    except Exception:  # noqa: BLE001
        pass
    return ""


def _record_tops(dist: Path) -> set[str]:
    """顶层条目（site-packages 下第一段）——从 RECORD 推。"""
    rec = dist / "RECORD"
    tops: set[str] = set()
    try:
        lines = rec.read_text("utf-8", "replace").splitlines()
    except Exception:  # noqa: BLE001
        return tops
    for line in lines:
        rel = line.split(",", 1)[0].strip()
        if not rel or rel.startswith("../") or rel.startswith("/"):
            continue
        top = rel.split("/", 1)[0]
        if top in ("__pycache__",):
            continue
        tops.add(top)
    return tops


def _copy_entry(src: Path, dst: Path) -> None:
    if os.path.islink(src):
        if dst.exists() or dst.is_symlink():
            dst.unlink()
        os.symlink(os.readlink(src), dst)
    elif src.is_dir():
        if dst.exists():
            shutil.rmtree(dst, ignore_errors=True)
        shutil.copytree(src, dst, symlinks=True)
    else:
        shutil.copy2(src, dst)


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

    img_d, gen_d = _dist_infos(img_site), _dist_infos(gen_site)
    todo: list[str] = []
    for key, dist in img_d.items():
        other = gen_d.get(key)
        if other is None or _version(dist) != _version(other):
            todo.append(key)
    # 无 dist-info 的散件（.pth/单文件模块）也补
    have = set(os.listdir(gen_site))
    loose = [x for x in sorted(os.listdir(img_site))
             if x not in have and not x.endswith(".dist-info") and x != "__pycache__"]
    loose = [x for x in loose if not x.endswith(".pth")]  # .pth 会改 sys.path，不搬

    copied = 0
    for key in sorted(todo):
        dist = img_d[key]
        other = gen_d.get(key)
        tops = _record_tops(dist) | {dist.name}
        if other is not None:
            # 换版本：旧 dist-info 删掉（文件由复制覆盖）
            shutil.rmtree(other, ignore_errors=True)
        for top in sorted(tops):
            src = img_site / top
            if not src.exists() and not src.is_symlink():
                continue
            try:
                _copy_entry(src, gen_site / top)
                copied += 1
            except Exception as exc:  # noqa: BLE001
                print(f"warn: copy {top} failed: {exc}")
    for x in loose:
        try:
            _copy_entry(img_site / x, gen_site / x)
            copied += 1
        except Exception as exc:  # noqa: BLE001
            print(f"warn: copy {x} failed: {exc}")

    # venv/bin 入口脚本（yt-dlp 等）：只补缺失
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

    print(f"image->generation package sync: dists updated {len(todo)}, loose {len(loose)}, entries copied {copied}; "
          f"gen dists {len(gen_d)} vs image {len(img_d)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
