#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
#163 干跑抽取脚本（离线工具，不进前端首屏，不回写原始 apps/<shard>/<id>.json）。

遍历本地 apps/<shard>/<id>.json，调用 card_extract.extract_card 生成派生层
data/card-extract.json：按 appId 键，含 prePrompt/worldBook 候选、来源区块标题、
字数、状态 ok|empty|unknown|noise。

用法：
  python extract_card.py                 # 全量干跑，写 data/card-extract.json
  python extract_card.py --limit 500     # 抽样前 N 张
  python extract_card.py --shard 01       # 只跑某个分片
  python extract_card.py --out <path>     # 指定输出路径
  python extract_card.py --jsonl          # 额外输出 jsonl 明细（复核用）
"""
import argparse
import json
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import card_extract as ce  # noqa: E402
import libroot  # noqa: E402

ROOT, _ROOT_SRC = libroot.get_root(__file__)
APPS = ROOT / "apps"
DATA = ROOT / "data"
DEFAULT_OUT = DATA / "card-extract.json"


def iter_detail_files(shard: str = ""):
    base = APPS / shard if shard else APPS
    if not base.exists():
        return
    for p in sorted(base.rglob("*.json")):
        yield p


def load_detail(p: Path):
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--shard", default="")
    ap.add_argument("--out", default=str(DEFAULT_OUT))
    ap.add_argument("--jsonl", default="")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    files = list(iter_detail_files(args.shard))
    if args.limit:
        files = files[: args.limit]

    cards = {}
    stats = {"total": 0, "ok": 0, "empty": 0, "unknown": 0, "noise": 0,
             "html": 0, "existing_pre": 0, "existing_wb": 0}
    len_buckets = {"pre": [0, 0, 0, 0], "wb": [0, 0, 0, 0]}  # 0 / <100 / 100-500 / >500
    hard = []
    t0 = time.time()

    def bucket(kind, n):
        if n == 0:
            len_buckets[kind][0] += 1
        elif n < 100:
            len_buckets[kind][1] += 1
        elif n <= 500:
            len_buckets[kind][2] += 1
        else:
            len_buckets[kind][3] += 1

    jf = open(args.jsonl, "w", encoding="utf-8") if args.jsonl else None
    try:
        for p in files:
            obj = load_detail(p)
            if not isinstance(obj, dict):
                continue
            rec = ce.extract_card(obj)
            app_id = rec["appId"] or p.stem
            cards[app_id] = rec
            stats["total"] += 1
            stats[rec["status"]] = stats.get(rec["status"], 0) + 1
            if rec["htmlLen"] > 0 and ce.looks_html(ce.pick_html(ce.detail_parts(obj)[0])):
                stats["html"] += 1
            if "existing" in rec["preSource"]:
                stats["existing_pre"] += 1
            if "existing" in rec["worldSource"]:
                stats["existing_wb"] += 1
            bucket("pre", rec["preLen"])
            bucket("wb", rec["worldLen"])
            if rec["status"] in ("unknown", "noise"):
                hard.append({"appId": app_id, "name": rec["cardName"],
                             "status": rec["status"], "htmlLen": rec["htmlLen"],
                             "note": rec["note"]})
            if jf:
                jf.write(json.dumps(rec, ensure_ascii=False) + "\n")
            if not args.quiet and stats["total"] % 5000 == 0:
                print(f"  …{stats['total']} 张，用时 {time.time()-t0:.0f}s")
    finally:
        if jf:
            jf.close()

    meta = {
        "generatedAt": int(time.time()),
        "source": "apps/<shard>/<id>.json",
        "note": "派生提取层；prePrompt/worldBook 为空值候选，不覆盖既有结构化字段；opening 走既有清洗链。",
        "thresholds": {"maxPre": ce.MAX_PRE, "maxWb": ce.MAX_WB, "minHitChars": ce.MIN_HIT_CHARS},
        "stats": stats,
        "lenBuckets": len_buckets,
        "hardCount": len(hard),
    }
    out = {"meta": meta, "cards": cards}
    DATA.mkdir(parents=True, exist_ok=True)
    # R2-B-26：派生卡清单走临时文件 + rename 原子写，中断不留半截 JSON；失败清理残留 tmp。
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_path.with_name(out_path.name + ".%d.tmp" % os.getpid())
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(out, f, ensure_ascii=False, separators=(",", ":"))
        os.replace(tmp, out_path)
    except Exception:
        try:
            if tmp.exists():
                tmp.unlink()
        except OSError:
            pass
        raise

    print("== 干跑统计 ==")
    print(f"total={stats['total']} html={stats['html']}")
    for k in ("ok", "empty", "unknown", "noise"):
        print(f"  {k}: {stats[k]}")
    print(f"  existing_pre={stats['existing_pre']} existing_wb={stats['existing_wb']}")
    print(f"  pre 字数桶 0/<100/100-500/>500: {len_buckets['pre']}")
    print(f"  wb   字数桶 0/<100/100-500/>500: {len_buckets['wb']}")
    print(f"  难例(unknown/noise): {len(hard)}")
    print(f"输出: {args.out}  用时 {time.time()-t0:.1f}s")


if __name__ == "__main__":
    main()
