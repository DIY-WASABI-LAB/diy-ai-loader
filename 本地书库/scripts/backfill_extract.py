#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
#163 存量归档卡一次性回填脚本（离线工具，默认干跑，不写盘）。

口径：
- 复用 card_extract 同一抽取模块；只回填 status=ok 且既有 pre_prompt/world_book 为空的卡。
- 既有结构化字段非空优先保留，绝不覆盖；unknown/noise/empty 留空。
- 机械表/终端外壳等 edge_ok 默认排除自动回填，列入清单待人工复核（--include-edge 可放开）。
- 只写 model_config.pre_prompt / model_config.world_book；HTML 原文与其他字段原样保留。
- 回滚：变更清单记录原始两字段均为空/缺失；rollback 即按清单删除这两个键。

用法：
  python backfill_extract.py                  # 干跑，只出计划与统计，不写盘
  python backfill_extract.py --apply         # 实际回填，写变更清单 manifest
  python backfill_extract.py --include-edge  # 连 edge_ok 一并回填（不推荐先跑）
  python backfill_extract.py --shard 01 --limit 200
"""
import argparse
import json
import os
import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import card_extract as ce  # noqa: E402
import libroot  # noqa: E402

ROOT, _ROOT_SRC = libroot.get_root(__file__)
APPS = ROOT / "apps"
DATA = ROOT / "data"
MANIFEST = DATA / "backfill-163-manifest.json"

# edge_ok 疑似机械表/数值档位/终端外壳/登录验证残留
EDGE_RE = re.compile(
    r"Level\s*\d|称号|说明|五维|总和\s*\d|等级\s*F|终端|TERMINAL|AUTHENTICATION|"
    r"登录|验证|排名第|未元物质|超电磁炮", re.I)


def is_edge(rec: dict) -> bool:
    return bool(EDGE_RE.search((rec.get("prePrompt") or "") + " " + (rec.get("worldBook") or "")))


def load(p: Path):
    try:
        with open(p, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def rollback():
    """B-26：按回填清单回滚——删除被写入的 pre_prompt/world_book（及镜像键），不改动其他字段。"""
    if not MANIFEST.exists():
        print("找不到回填清单，无法回滚：", MANIFEST)
        return 1
    manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
    changed = manifest.get("changed") or []
    n = 0
    for item in changed:
        p = ROOT / item["file"]
        if not p.is_file():
            continue
        obj = load(p)
        if not isinstance(obj, dict):
            continue
        _app, mc = ce.detail_parts(obj)
        if isinstance(mc, dict):
            # R2-B-14：清单只记录 pre_prompt/world_book 两键；opening_statement 是回填前既有字段，回滚不得连带销毁。
            for key in ("pre_prompt", "world_book"):
                mc.pop(key, None)
        app = obj.get("apps") if isinstance(obj.get("apps"), dict) else (
            obj.get("app") if isinstance(obj.get("app"), dict) else obj)
        if isinstance(app, dict):
            for key in ("prePrompt", "worldBook"):
                app.pop(key, None)
        tmp = p.with_name(p.name + ".rollback.tmp")
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, p)
        n += 1
    print(f"回滚完成 {n}/{len(changed)} 张")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--apply", action="store_true", help="实际写盘；默认干跑")
    ap.add_argument("--include-edge", action="store_true", help="放开 edge_ok 排除")
    ap.add_argument("--shard", default="")
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--rollback", action="store_true", help="按回填清单回滚写入的人设/世界书键")
    args = ap.parse_args()

    if args.rollback:
        sys.exit(rollback())

    base = APPS / args.shard if args.shard else APPS
    files = sorted(base.rglob("*.json"))
    if args.limit:
        files = files[: args.limit]

    plan = []
    skipped = {"existing": 0, "unknown": 0, "noise": 0, "empty": 0, "bad": 0, "edge": 0}
    tot_pre = tot_wb = 0
    t0 = time.time()

    for p in files:
        obj = load(p)
        if not isinstance(obj, dict):
            skipped["bad"] += 1
            continue
        rec = ce.extract_card(obj)
        st = rec["status"]
        if st != "ok":
            skipped[st] = skipped.get(st, 0) + 1
            continue
        app, mc = ce.detail_parts(obj)
        has_pre = str(mc.get("pre_prompt") or mc.get("prePrompt") or "").strip()
        has_wb = str(mc.get("world_book") or mc.get("worldBook") or "").strip()
        if has_pre or has_wb:
            skipped["existing"] += 1
            continue
        edge = is_edge(rec)
        if edge and not args.include_edge:
            skipped["edge"] += 1
            continue
        plan.append({
            "file": str(p.relative_to(ROOT)),
            "appId": rec["appId"] or p.stem,
            "shard": p.parent.name,
            "preLen": rec["preLen"],
            "wbLen": rec["worldLen"],
            "edge": edge,
            "preSource": rec["preSource"],
            "worldSource": rec["worldSource"],
        })
        tot_pre += rec["preLen"]
        tot_wb += rec["worldLen"]

    print(f"扫描 {len(files)} 张，用时 {time.time()-t0:.1f}s")
    print(f"待回填 {len(plan)} 张（pre 合计 {tot_pre} 字，wb 合计 {tot_wb} 字）")
    print("跳过:", json.dumps(skipped, ensure_ascii=False))

    if not args.apply:
        print("干跑模式：未写盘。加 --apply 实际回填。")
        # 干跑也落一份计划清单供复核
        DATA.mkdir(parents=True, exist_ok=True)
        plan_path = DATA / "backfill-163-plan.json"
        json.dump({"generatedAt": int(time.time()), "apply": False,
                   "count": len(plan), "totalPreChars": tot_pre,
                   "totalWbChars": tot_wb, "skipped": skipped, "plan": plan},
                  open(plan_path, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
        print(f"计划清单: {plan_path}")
        return

    # 实际回填
    changed = []
    for i, item in enumerate(plan):
        p = ROOT / item["file"]
        obj = load(p)
        if not isinstance(obj, dict):
            continue
        rec = ce.extract_card(obj)
        pre_set, wb_set = ce.apply_to_detail(obj, rec)
        if not (pre_set or wb_set):
            continue
        tmp = p.with_name(p.name + ".tmp")
        tmp.write_text(json.dumps(obj, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp, p)
        changed.append({**item, "preSet": pre_set, "wbSet": wb_set})
        if (i + 1) % 2000 == 0:
            print(f"  …已回填 {i+1}/{len(plan)}")

    manifest = {
        "generatedAt": int(time.time()),
        "rollback": "清单内卡片原始 pre_prompt/world_book 均为空或缺失；回滚即按 appId 删除 model_config 下这两个键。",
        "removedKeys": ["pre_prompt", "world_book"],
        "count": len(changed),
        "totalPreChars": sum(c["preLen"] for c in changed),
        "totalWbChars": sum(c["wbLen"] for c in changed),
        "changed": changed,
    }
    DATA.mkdir(parents=True, exist_ok=True)
    MANIFEST.write_text(json.dumps(manifest, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    print(f"回填完成 {len(changed)} 张；清单: {MANIFEST}；用时 {time.time()-t0:.1f}s")


if __name__ == "__main__":
    main()
