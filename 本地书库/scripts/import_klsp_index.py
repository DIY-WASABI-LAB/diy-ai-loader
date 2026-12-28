# -*- coding: utf-8 -*-
"""把 klsp_videos 的 CSV 索引导入本地书库（movies / shorts）。

口径（已与需求确认）：
- 影视 movies：全站视频索引中「长视频 / 动漫 / 旧站长视频」，排除 99 条短视频。
- 短视频 shorts：视频索引里的短视频 99 条 + 分集索引聚合的 372 部短剧（短剧索引补封面/简介/作者）。
- 重复条目按归一化标题去重；现有 movies 条目不被覆盖，标题已存在则跳过。

用法：
    python scripts/import_klsp_index.py --dry-run   # 只统计，不写盘
    python scripts/import_klsp_index.py            # 备份原索引后写回
"""
from __future__ import annotations

import argparse
import csv
import html
import io
import json
import os
import re
import shutil
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import libroot  # noqa: E402

ROOT, _ROOT_SRC = libroot.get_root(__file__)
DATA = ROOT / "data"

# B3-123：外部视频库路径不再写死 F:\klsp_videos。优先级：--klsp-root > KLSP_VIDEO_ROOT
# 环境变量 > ini（klsp_videos / video_root / klsp_root）；未配置时启动即明确报错，
# 不再把反斜杠路径当相对 cwd 静默解析。
KLSP_INI_KEYS = ("klsp_videos", "video_root", "klsp_root")


def _resolve_klsp_root(cli_root: str | None) -> Path:
    if cli_root:
        return Path(cli_root).expanduser().resolve()
    env_root = os.environ.get("KLSP_VIDEO_ROOT", "").strip()
    if env_root:
        return Path(env_root).expanduser().resolve()
    ini = ROOT / libroot.INI_NAME
    try:
        for line in ini.read_text(encoding="utf-8-sig").splitlines():
            s = line.strip()
            if not s or s[0] in "#;" or "=" not in s:
                continue
            k, v = s.split("=", 1)
            if k.strip().lower() in KLSP_INI_KEYS and v.strip():
                rel = Path(v.strip())
                if not rel.is_absolute():
                    rel = ini.parent / rel
                return rel.resolve()
    except OSError:
        pass
    raise SystemExit(
        "未配置 klsp 视频库目录：请传 --klsp-root，或设置环境变量 KLSP_VIDEO_ROOT，"
        "或在 ini 配置 klsp_videos=..."
    )

MOVIES_INDEX = DATA / "movies-index.json"
SHORTS_INDEX = DATA / "shorts-index.json"

BACKUP_DIR = DATA / "_backup_import"


def read_json(path: Path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8-sig"))
    except Exception:
        return default


def write_json(path: Path, obj) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(
        json.dumps(obj, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8",
    )
    tmp.replace(path)


def read_csv(path: Path) -> list[dict]:
    with io.open(path, encoding="utf-8-sig", newline="") as f:
        return list(csv.DictReader(f))


def clean_text(text: str) -> str:
    if not text:
        return ""
    text = re.sub(r"<script[\s\S]*?</script>", " ", text, flags=re.I)
    text = re.sub(r"<style[\s\S]*?</style>", " ", text, flags=re.I)
    text = re.sub(r"<[^>]+>", " ", text)
    text = html.unescape(text)
    return re.sub(r"\s+", " ", text).strip()


def norm_title(title: str) -> str:
    t = (title or "").strip().lower()
    t = re.sub(r"\s+", "", t)
    t = re.sub(r"[^\w\u4e00-\u9fff]", "", t)
    return t


def split_tags(text: str) -> list[str]:
    if not text:
        return []
    parts = re.split(r"[|｜,，、;；/]+", text)
    return [p.strip() for p in parts if p.strip()]


def pick_url(row: dict) -> str:
    for col in ("播放地址", "HLS"):
        v = (row.get(col) or "").strip()
        if v:
            return v
    return ""


def video_episode(row: dict, video_id: str, idx: int) -> dict:
    url = pick_url(row)
    source = (row.get("来源") or "").strip()
    return {
        "id": f"ep-{video_id}-{idx}",
        "title": "第1集",
        "kind": "direct" if url else "web",
        "url": url,
        "site": source,
        "sourceUrl": url,
    }


def build_movie(row: dict, now: int) -> dict:
    vid = (row.get("视频ID") or "").strip()
    title = (row.get("标题") or "").strip()
    source = (row.get("来源") or "").strip()
    url = pick_url(row)
    date = (row.get("日期") or "").strip()
    year = date[:4] if len(date) >= 4 else ""
    episode_info = (row.get("集数/章节") or "").strip() or (row.get("时长") or "").strip()

    raw_cat = (row.get("分类") or "").strip()
    cat_parts = [p.strip() for p in raw_cat.split("|") if p.strip()]
    category = cat_parts[-1] if cat_parts else ""
    tags = split_tags(row.get("标签") or "")
    if len(cat_parts) > 1 and cat_parts[0] not in tags:
        tags.insert(0, cat_parts[0])

    return {
        "id": f"mov-{vid}",
        "shard": f"mov-{vid}"[:2],
        "title": title,
        "year": year,
        "category": category,
        "episodeInfo": episode_info,
        "description": clean_text(row.get("简介") or ""),
        "coverRemote": (row.get("封面") or "").strip(),
        "cover": "",
        "source": source,
        "sourceUrl": (row.get("目录") or "").strip(),
        "sourceType": "html",
        "sources": [],
        "region": "",
        "actors": (row.get("作者") or "").strip(),
        "director": "",
        "score": "",
        "tags": tags,
        "paidType": (row.get("付费类型") or "").strip(),
        "price": (row.get("价格") or "").strip(),
        "episodes": [video_episode(row, vid, 1)] if url else [],
        "updated": now,
    }


def build_drama(episodes: list[dict], meta: dict, now: int) -> dict:
    sid = (episodes[0].get("短剧ID") or "").strip()
    title = (episodes[0].get("剧名") or "").strip()
    source = (episodes[0].get("来源") or "").strip()
    cover = ""
    for ep in episodes:
        cover = (ep.get("封面地址") or "").strip()
        if cover:
            break
    total = (episodes[0].get("总集数") or "").strip()
    eps = []
    for i, ep in enumerate(sorted(episodes, key=lambda e: int(re.sub(r"\D", "", e.get("集号") or "0") or 0))):
        url = (ep.get("播放地址") or "").strip()
        ep_no = (ep.get("集号") or "").strip()
        ep_title = clean_text(ep.get("集标题") or "")
        label = f"第{ep_no}集" + (f" · {ep_title}" if ep_title else "")
        eps.append({
            "id": f"ep-{ep.get('集ID') or (sid + '-' + str(i))}",
            "title": label[:120],
            "kind": "direct" if url else "web",
            "url": url,
            "site": source,
            "sourceUrl": url,
            "paid": (ep.get("是否付费") or "").strip(),
        })
    return {
        "id": f"drama-{sid}",
        "shard": f"drama-{sid}"[:2],
        "title": title,
        "year": "",
        "category": "短剧",
        "episodeInfo": f"全{total}集" if total else "",
        "description": clean_text(meta.get("简介") or ""),
        "coverRemote": cover,
        "cover": "",
        "source": source,
        "sourceUrl": "",
        "sourceType": "html",
        "sources": [],
        "region": "",
        "actors": (meta.get("作者") or "").strip(),
        "director": "",
        "score": "",
        "tags": split_tags(meta.get("标签") or ""),
        "episodes": eps,
        "updated": now,
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true", help="只统计不写盘")
    ap.add_argument("--klsp-root", default="", help="klsp 外部视频库目录（覆盖环境变量/ini）")
    args = ap.parse_args()

    klsp = _resolve_klsp_root(args.klsp_root or None)
    video_csv = klsp / "全站视频索引.csv"
    drama_csv = klsp / "全站短剧索引.csv"
    episode_csv = klsp / "全站短剧分集索引.csv"
    # B3-124：启动即校验目录与三个索引文件存在，缺失给出明确错误，不抛裸 FileNotFoundError。
    missing = [p.name for p in (video_csv, drama_csv, episode_csv) if not p.exists()]
    if missing:
        raise SystemExit("klsp 索引文件缺失（目录 %s）：%s" % (klsp, ", ".join(missing)))

    now = int(time.time())
    videos = read_csv(video_csv)
    dramas = read_csv(drama_csv)
    episodes = read_csv(episode_csv)

    drama_meta = {(d.get("短剧ID") or "").strip(): d for d in dramas}

    # ---- 影视：长视频 / 动漫 / 旧站（内容分类为空），排除短视频 ----
    movie_rows = [
        r for r in videos
        if (r.get("内容分类") or "").strip() != "短视频"
    ]
    # ---- 短视频：视频索引里的短视频 ----
    short_rows = [
        r for r in videos
        if (r.get("内容分类") or "").strip() == "短视频"
    ]

    # 现有 movies 标题去重集合
    existing_movies = read_json(MOVIES_INDEX, [])
    if not isinstance(existing_movies, list):
        existing_movies = []
    seen_movie_titles = {norm_title(m.get("title")) for m in existing_movies if isinstance(m, dict)}

    new_movies = []
    movie_skip_dup = 0
    for row in movie_rows:
        title = (row.get("标题") or "").strip()
        key = norm_title(title)
        if not key or key in seen_movie_titles:
            movie_skip_dup += 1
            continue
        seen_movie_titles.add(key)
        new_movies.append(build_movie(row, now))

    # 短剧按短剧ID聚合
    drama_groups: dict[str, list[dict]] = {}
    for ep in episodes:
        sid = (ep.get("短剧ID") or "").strip()
        drama_groups.setdefault(sid, []).append(ep)

    new_shorts = []
    seen_short_titles: set[str] = set()
    short_skip_dup = 0

    for row in short_rows:
        title = (row.get("标题") or "").strip()
        key = norm_title(title)
        if not key or key in seen_short_titles:
            short_skip_dup += 1
            continue
        seen_short_titles.add(key)
        new_shorts.append(build_movie(row, now))

    for sid, eps in drama_groups.items():
        meta = drama_meta.get(sid, {})
        item = build_drama(eps, meta, now)
        key = norm_title(item["title"])
        if not key or key in seen_short_titles:
            short_skip_dup += 1
            continue
        seen_short_titles.add(key)
        new_shorts.append(item)

    existing_shorts = read_json(SHORTS_INDEX, [])
    if not isinstance(existing_shorts, list):
        existing_shorts = []

    movies_total = len(existing_movies) + len(new_movies)
    shorts_total = len(existing_shorts) + len(new_shorts)

    print(f"视频索引总行数: {len(videos)}")
    print(f"影视候选(长视频/动漫/旧站): {len(movie_rows)}  新增: {len(new_movies)}  标题重复跳过: {movie_skip_dup}")
    print(f"短视频候选(视频索引短视频): {len(short_rows)}  短剧聚合: {len(drama_groups)}  新增 shorts: {len(new_shorts)}  重复跳过: {short_skip_dup}")
    print(f"合并后 movies 条数: {movies_total}  shorts 条数: {shorts_total}")

    with_ep_movie = sum(1 for m in new_movies if m["episodes"])
    with_ep_drama = sum(1 for s in new_shorts if s["episodes"])
    print(f"新影视带播放地址: {with_ep_movie}/{len(new_movies)}  新短视频带选集: {with_ep_drama}/{len(new_shorts)}")

    if args.dry_run:
        print("\n[dry-run] 未写盘。")
        return 0

    # 备份原索引
    BACKUP_DIR.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y%m%d-%H%M%S")
    for src in (MOVIES_INDEX, SHORTS_INDEX):
        if src.exists():
            shutil.copy2(src, BACKUP_DIR / f"{src.name}.{stamp}.bak")

    write_json(MOVIES_INDEX, existing_movies + new_movies)
    write_json(SHORTS_INDEX, existing_shorts + new_shorts)
    print(f"\n已写回: {MOVIES_INDEX.name} ({movies_total}) / {SHORTS_INDEX.name} ({shorts_total})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
