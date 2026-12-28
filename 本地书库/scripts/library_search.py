# -*- coding: utf-8 -*-
"""本地书库 SQLite 派生检索层。

当前第一阶段只承接角色卡/应用列表（serve.apps_page）的过滤、排序、分页和
标签相关推荐。数据库是可重建的派生索引：原始 JSON、详情文件和封面仍是事实
来源，本模块不负责写入业务源文件。

设计边界：
- 所有 SQL 参数均使用占位符，不拼接用户输入；
- 列表 payload 保存经过 apps_all() 合并后的完整列表记录，查询返回值与旧
  Python 过滤路径使用同一批 dict；
- 随机排序需要保持固定 seed 的翻页顺序，因此只对命中的 uid 列表做内存
  shuffle，再按页取 payload；
- 关键词第一阶段使用 search_text 精确包含匹配，避免 FTS 分词改变旧产品
  “连续子串匹配”的语义；后续可在不改变结果集的前提下增加 FTS 候选加速。
"""
from __future__ import annotations

import json
import math
import random
import re
import sqlite3
import time
from typing import Any, Dict, Iterable, List, Mapping, Optional, Sequence

_TERM_RE = re.compile(r"[,，、;；\s]+")
_FTS_SAFE_RE = re.compile(r"^[\w\u4e00-\u9fff]+$", re.UNICODE)


def _terms(value: Any) -> List[str]:
    """与 serve._terms 保持一致的标签/词项拆分规则。"""
    if isinstance(value, list):
        return [str(x).strip() for x in value if str(x).strip()]
    if value is None:
        return []
    return [x.strip() for x in _TERM_RE.split(str(value)) if x.strip()]


def _sort_num(value: Any, default: float = 0.0) -> float:
    """与 serve._sort_num 相同的脏数值容错。"""
    try:
        return float(str(value if value is not None else "").replace(",", "").strip())
    except (TypeError, ValueError):
        return default


def _now() -> int:
    return int(time.time())


def _app_search_text(item: Mapping[str, Any]) -> str:
    """复刻 serve._app_search_text 的可搜索字段和小写化口径。"""
    return (
        str(item.get("name") or "") + " " + str(item.get("author") or "") + " " +
        " ".join(_terms(item.get("tags"))) + " " + str(item.get("category") or "") + " " +
        str(item.get("summary") or "") + " " + str(item.get("searchTerms") or "")
    ).lower()


def _book_search_text(item: Mapping[str, Any]) -> str:
    """复刻 serve._book_search_text，不把 tags 纳入书籍旧关键词口径。"""
    return (
        str(item.get("title") or "") + " " + str(item.get("author") or "") + " " +
        str(item.get("category") or "") + " " + str(item.get("slogan") or "") + " " +
        str(item.get("description") or "") + " " + str(item.get("searchTerms") or "")
    ).lower()


def _media_search_text(item: Mapping[str, Any]) -> str:
    """复刻 serve._media_page 的影视/短视频关键词字段。"""
    return " ".join(
        str(item.get(key) or "")
        for key in ("title", "category", "region", "actors", "director", "description")
    ).lower()


def _fts_candidate_query(q: str) -> Optional[str]:
    """返回安全的 trigram FTS 短语候选；不适合加速时返回 None。

    FTS 只负责缩小候选集，外层仍用 instr 做旧版连续子串精确判定，因此分词或
    标点差异不会改变最终结果集。两字词和含空白/标点的查询第一阶段走窄列扫描。
    """
    q = str(q or "").strip().lower()
    if len(q) < 3 or not _FTS_SAFE_RE.match(q):
        return None
    return '"' + q.replace('"', '""') + '"'


class LibrarySearchIndex:
    """书库检索索引。一个进程内建议按数据库路径复用一个实例。"""

    SCHEMA_VERSION = 3

    def __init__(self, path: str = ":memory:"):
        self.path = str(path)
        self.conn = sqlite3.connect(self.path, timeout=5.0, check_same_thread=False)
        self.conn.row_factory = sqlite3.Row
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.execute("PRAGMA synchronous=NORMAL")
        self.conn.execute("PRAGMA foreign_keys=ON")
        self.conn.execute("PRAGMA busy_timeout=5000")
        self.conn.execute("PRAGMA temp_store=MEMORY")
        self._init_schema()

    def close(self) -> None:
        try:
            self.conn.close()
        except sqlite3.Error:
            pass

    def __enter__(self) -> "LibrarySearchIndex":
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()

    def _init_schema(self) -> None:
        self.conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS schema_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            ) WITHOUT ROWID;

            CREATE TABLE IF NOT EXISTS item (
                uid TEXT PRIMARY KEY,
                kind TEXT NOT NULL,
                item_id TEXT NOT NULL,
                seq INTEGER NOT NULL,

                hidden INTEGER NOT NULL DEFAULT 0,
                custom INTEGER NOT NULL DEFAULT 0,
                has_raw_false INTEGER NOT NULL DEFAULT 0,

                typ TEXT NOT NULL DEFAULT '',
                category TEXT NOT NULL DEFAULT '',
                author TEXT NOT NULL DEFAULT '',
                name TEXT NOT NULL DEFAULT '',
                search_text TEXT NOT NULL DEFAULT '',
                source TEXT NOT NULL DEFAULT '',
                year_text TEXT NOT NULL DEFAULT '',

                sort_score REAL NOT NULL DEFAULT 0,
                sort_players REAL NOT NULL DEFAULT 0,
                sort_pre REAL NOT NULL DEFAULT 0,
                sort_created REAL NOT NULL DEFAULT 0,

                payload TEXT NOT NULL,
                indexed_at INTEGER NOT NULL DEFAULT 0
            ) WITHOUT ROWID;

            CREATE INDEX IF NOT EXISTS idx_item_item_id
                ON item(kind, item_id);

            CREATE INDEX IF NOT EXISTS idx_item_kind_category_created
                ON item(kind, hidden, has_raw_false, category, sort_created DESC, seq ASC);
            CREATE INDEX IF NOT EXISTS idx_item_kind_score
                ON item(kind, hidden, has_raw_false, sort_score DESC, seq ASC);
            CREATE INDEX IF NOT EXISTS idx_item_kind_players
                ON item(kind, hidden, has_raw_false, sort_players DESC, seq ASC);
            CREATE INDEX IF NOT EXISTS idx_item_kind_pre
                ON item(kind, hidden, has_raw_false, sort_pre DESC, seq ASC);
            CREATE INDEX IF NOT EXISTS idx_item_kind_name
                ON item(kind, hidden, has_raw_false, name COLLATE BINARY ASC, seq ASC);
            CREATE INDEX IF NOT EXISTS idx_item_author
                ON item(kind, author);
            CREATE INDEX IF NOT EXISTS idx_item_source
                ON item(kind, hidden, has_raw_false, source);
            CREATE INDEX IF NOT EXISTS idx_item_kind_year
                ON item(kind, hidden, has_raw_false, year_text DESC, seq ASC);
            CREATE INDEX IF NOT EXISTS idx_item_search_text
                ON item(kind, hidden, has_raw_false, search_text);
            CREATE INDEX IF NOT EXISTS idx_item_custom_sort
                ON item(kind, sort_created DESC, seq ASC)
                WHERE hidden=0 AND has_raw_false=0 AND custom=1;
            CREATE INDEX IF NOT EXISTS idx_item_custom_filter
                ON item(kind, hidden, has_raw_false, custom, sort_created DESC, seq ASC);

            CREATE VIRTUAL TABLE IF NOT EXISTS item_fts USING fts5(
                uid UNINDEXED,
                search_text,
                tokenize = 'trigram'
            );

            CREATE TABLE IF NOT EXISTS item_tag (
                kind TEXT NOT NULL,
                tag TEXT NOT NULL,
                uid TEXT NOT NULL,
                PRIMARY KEY (kind, tag, uid)
            ) WITHOUT ROWID;

            CREATE INDEX IF NOT EXISTS idx_item_tag_uid
                ON item_tag(uid);

            CREATE TABLE IF NOT EXISTS item_ranking (
                kind TEXT NOT NULL,
                ranking TEXT NOT NULL,
                uid TEXT NOT NULL,
                PRIMARY KEY (kind, ranking, uid)
            ) WITHOUT ROWID;

            CREATE INDEX IF NOT EXISTS idx_item_ranking_uid
                ON item_ranking(uid);

            CREATE TABLE IF NOT EXISTS tag_stat (
                kind TEXT NOT NULL,
                tag TEXT NOT NULL,
                df INTEGER NOT NULL DEFAULT 0,
                idf REAL NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (kind, tag)
            ) WITHOUT ROWID;
            """
        )
        self.conn.execute(
            "INSERT OR REPLACE INTO schema_meta(key, value) VALUES ('version', ?)",
            (str(self.SCHEMA_VERSION),),
        )
        self.conn.commit()

    @staticmethod
    def _row_uid(kind: str, seq: int) -> str:
        # uid 标识“列表中的一行”，不能用业务 id 当主键：旧 Python 路径保留空 id
        # 和同一索引文件内的重复 id，检索层必须保持相同行数与分页结果。
        return f"{kind}:row:{seq}"

    def replace_apps(self, items: Sequence[Mapping[str, Any]]) -> Dict[str, int]:
        """全量替换 app 类型索引。

        apps_all() 已经完成多来源合并和 override，因此这里不重复实现来源优先级，
        只保证传入集合成为当前可检索集合。
        """
        now = _now()
        rows = []
        tag_rows = []
        ranking_rows = []

        for seq, raw in enumerate(items):
            if not isinstance(raw, Mapping):
                continue
            item_id = str(raw.get("id") or "").strip()
            uid = self._row_uid("app", seq)
            tags = _terms(raw.get("tags"))
            rankings = [str(x).strip() for x in (raw.get("rankings") or []) if str(x).strip()]
            payload = json.dumps(dict(raw), ensure_ascii=False, separators=(",", ":"))

            rows.append((
                uid, "app", item_id, seq,
                1 if raw.get("hidden") else 0,
                1 if raw.get("custom") else 0,
                1 if raw.get("hasRaw") is False else 0,
                str(raw.get("type") if raw.get("type") is not None else ""),
                str(raw.get("category") or ""),
                str(raw.get("author") or ""),
                str(raw.get("name") or ""),
                _app_search_text(raw),
                _sort_num(raw.get("score")),
                _sort_num(raw.get("players")),
                _sort_num(raw.get("preLength")),
                _sort_num(raw.get("created")),
                payload,
                now,
            ))
            for tag in dict.fromkeys(tags):
                tag_rows.append(("app", tag, uid))
            for ranking in dict.fromkeys(rankings):
                ranking_rows.append(("app", ranking, uid))

        fts_rows = [(uid, search_text) for uid, search_text in (
            (row[0], row[11]) for row in rows
        )]
        with self.conn:
            self.conn.execute("DELETE FROM item_fts")
            self.conn.execute("DELETE FROM item_tag WHERE kind='app'")
            self.conn.execute("DELETE FROM item_ranking WHERE kind='app'")
            self.conn.execute("DELETE FROM tag_stat WHERE kind='app'")
            self.conn.execute("DELETE FROM item WHERE kind='app'")
            self.conn.executemany(
                """
                INSERT INTO item(
                    uid, kind, item_id, seq, hidden, custom, has_raw_false,
                    typ, category, author, name, search_text,
                    sort_score, sort_players, sort_pre, sort_created,
                    payload, indexed_at
                ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """,
                rows,
            )
            self.conn.executemany(
                "INSERT OR IGNORE INTO item_tag(kind, tag, uid) VALUES (?,?,?)",
                tag_rows,
            )
            self.conn.executemany(
                "INSERT OR IGNORE INTO item_ranking(kind, ranking, uid) VALUES (?,?,?)",
                ranking_rows,
            )
            self.conn.executemany(
                "INSERT INTO item_fts(uid, search_text) VALUES (?,?)",
                fts_rows,
            )
            self._rebuild_tag_stats("app", len(rows), now)

        return {"indexed": len(rows), "tags": len(tag_rows), "rankings": len(ranking_rows)}

    def replace_books(self, items: Sequence[Mapping[str, Any]]) -> Dict[str, int]:
        """全量替换 book 类型索引；排序字段映射 marks/clicks/words。"""
        return self._replace_simple_kind(
            "book",
            items,
            name_field="title",
            search_builder=_book_search_text,
            score_field="marks",
            players_field="clicks",
            pre_field="words",
            created_field="created",
            integer_sort_fields=("players", "pre", "created"),
            source_field=None,
            year_field=None,
            index_tags=True,
        )

    def replace_media(self, kind: str, items: Sequence[Mapping[str, Any]]) -> Dict[str, int]:
        """全量替换 movie/short 聚合后的索引；updated 映射到 created 排序列。"""
        if kind not in ("movie", "short"):
            raise ValueError(f"unsupported media kind: {kind}")
        return self._replace_simple_kind(
            kind,
            items,
            name_field="title",
            search_builder=_media_search_text,
            score_field=None,
            players_field=None,
            pre_field=None,
            created_field="updated",
            integer_sort_fields=("created",),
            source_field="source",
            year_field="year",
            source_default="本地",
            index_tags=False,
        )

    def _replace_simple_kind(
        self,
        kind: str,
        items: Sequence[Mapping[str, Any]],
        *,
        name_field: str,
        search_builder,
        score_field: Optional[str],
        players_field: Optional[str],
        pre_field: Optional[str],
        created_field: str,
        source_field: Optional[str],
        year_field: Optional[str],
        source_default: str = "",
        index_tags: bool = False,
        integer_sort_fields: Sequence[str] = (),
    ) -> Dict[str, int]:
        now = _now()
        rows = []
        tag_rows = []

        for seq, raw in enumerate(items):
            if not isinstance(raw, Mapping):
                continue
            item_id = str(raw.get("id") or "").strip()
            uid = self._row_uid(kind, seq)
            source = ""
            if source_field:
                source = str(raw.get(source_field) or source_default)
            year_text = ""
            if year_field:
                # 影视旧排序直接按 str(year) 倒序，不能在这里转数值改变字典序边界行为。
                year_text = str(raw.get(year_field) or "")
            payload = json.dumps(dict(raw), ensure_ascii=False, separators=(",", ":"))

            def sort_value(field: Optional[str], slot: str) -> float:
                value = _sort_num(raw.get(field)) if field else 0.0
                # 旧 Python 路径对点击/字数/时间等字段先 int() 截断；SQLite 绑定前保持同口径。
                if slot in integer_sort_fields:
                    try:
                        return int(value)
                    except (TypeError, ValueError, OverflowError):
                        return 0
                return value

            rows.append((
                uid, kind, item_id, seq,
                1 if raw.get("hidden") else 0,
                1 if raw.get("custom") else 0,
                0,
                "",
                str(raw.get("category") or ""),
                str(raw.get("author") or ""),
                str(raw.get(name_field) or ""),
                search_builder(raw),
                source,
                year_text,
                sort_value(score_field, "score"),
                sort_value(players_field, "players"),
                sort_value(pre_field, "pre"),
                sort_value(created_field, "created"),
                payload,
                now,
            ))
            if index_tags:
                for tag in dict.fromkeys(_terms(raw.get("tags"))):
                    tag_rows.append((kind, tag, uid))

        fts_rows = [(row[0], row[11]) for row in rows]
        with self.conn:
            self.conn.execute("DELETE FROM item_fts WHERE uid IN (SELECT uid FROM item WHERE kind=?)", (kind,))
            self.conn.execute("DELETE FROM item_tag WHERE kind=?", (kind,))
            self.conn.execute("DELETE FROM item_ranking WHERE kind=?", (kind,))
            self.conn.execute("DELETE FROM tag_stat WHERE kind=?", (kind,))
            self.conn.execute("DELETE FROM item WHERE kind=?", (kind,))
            self.conn.executemany(
                """
                INSERT INTO item(
                    uid, kind, item_id, seq, hidden, custom, has_raw_false,
                    typ, category, author, name, search_text, source, year_text,
                    sort_score, sort_players, sort_pre, sort_created,
                    payload, indexed_at
                ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """,
                rows,
            )
            if tag_rows:
                self.conn.executemany(
                    "INSERT OR IGNORE INTO item_tag(kind, tag, uid) VALUES (?,?,?)",
                    tag_rows,
                )
            self.conn.executemany(
                "INSERT INTO item_fts(uid, search_text) VALUES (?,?)",
                fts_rows,
            )
            if index_tags:
                self._rebuild_tag_stats(kind, len(rows), now)

        return {"indexed": len(rows), "tags": len(tag_rows), "rankings": 0}

    def search_simple(
        self,
        kind: str,
        *,
        q: str = "",
        categories: Optional[Sequence[str]] = None,
        sources: Optional[Sequence[str]] = None,
        author: str = "",
        edited_only: bool = False,
        edited_ids: Optional[Iterable[str]] = None,
        hidden_mode: str = "visible",
        sort: str = "random",
        seed: str = "shelf",
        page: int = 1,
        limit: int = 48,
    ) -> Dict[str, Any]:
        """书籍/影视/短视频共用的窄筛选检索；不包含 app 专属排行、分区和 raw 门槛。"""
        try:
            page = max(1, int(page))
        except (TypeError, ValueError):
            page = 1
        try:
            limit = max(1, min(120, int(limit)))
        except (TypeError, ValueError):
            limit = 48

        where = ["i.kind=?"]
        params: List[Any] = [kind]

        if hidden_mode == "visible":
            where.append("i.hidden=0")
        elif hidden_mode == "only":
            where.append("i.hidden=1")

        if categories:
            clause, vals = self._in_clause(categories, "i.category")
            where.append(clause.removeprefix(" AND "))
            params.extend(vals)

        if sources:
            clause, vals = self._in_clause(sources, "i.source")
            where.append(clause.removeprefix(" AND "))
            params.extend(vals)

        if author.strip():
            where.append("i.author=?")
            params.append(author.strip())

        if edited_only:
            edited_set = {str(x) for x in (edited_ids or []) if str(x)}
            if not edited_set:
                where.append("0=1")
            else:
                placeholders = ",".join("?" for _ in edited_set)
                where.append(f"i.item_id IN ({placeholders})")
                params.extend(sorted(edited_set))

        normalized_q = str(q or "").strip().lower()
        if normalized_q:
            fts_query = _fts_candidate_query(normalized_q)
            if fts_query is not None:
                where.append(
                    "i.uid IN (SELECT uid FROM item_fts WHERE item_fts MATCH ?)"
                )
                params.append(fts_query)
            where.append("instr(i.search_text, ?) > 0")
            params.append(normalized_q)

        where_sql = " WHERE " + " AND ".join(where)
        total = int(
            self.conn.execute(f"SELECT COUNT(*) FROM item i{where_sql}", params).fetchone()[0]
        )
        pages = (total + limit - 1) // limit if limit else 0
        offset = (page - 1) * limit

        selective = bool(
            normalized_q or categories or sources or author.strip() or edited_only
        )

        if sort == "random":
            uid_rows = self.conn.execute(
                f"""
                WITH candidate AS MATERIALIZED (
                    SELECT i.uid, i.seq FROM item i{where_sql}
                )
                SELECT uid FROM candidate ORDER BY seq ASC
                """,
                params,
            ).fetchall()
            uids = [row["uid"] for row in uid_rows]
            random.Random(str(seed) or "shelf").shuffle(uids)
            items = self._payloads_by_uid_order(uids[offset:offset + limit])
        elif not selective:
            order_sql = self._simple_order_sql(sort, "i")
            rows = self.conn.execute(
                f"SELECT i.payload FROM item i{where_sql} ORDER BY {order_sql} LIMIT ? OFFSET ?",
                [*params, limit, offset],
            ).fetchall()
            items = [json.loads(row["payload"]) for row in rows]
        else:
            order_sql = self._simple_order_sql(sort, "c")
            rows = self.conn.execute(
                f"""
                WITH candidate AS MATERIALIZED (
                    SELECT
                        i.uid, i.seq, i.name, i.year_text,
                        i.sort_score, i.sort_players, i.sort_pre, i.sort_created
                    FROM item i
                    {where_sql}
                )
                SELECT i.payload
                FROM candidate c
                JOIN item i ON i.uid=c.uid
                ORDER BY {order_sql}
                LIMIT ? OFFSET ?
                """,
                [*params, limit, offset],
            ).fetchall()
            items = [json.loads(row["payload"]) for row in rows]

        return {
            "ok": True,
            "total": total,
            "page": page,
            "limit": limit,
            "pages": pages,
            "items": items,
        }

    @staticmethod
    def _simple_order_sql(sort: str, alias: str) -> str:
        a = alias
        mapping = {
            "score": f"{a}.sort_score DESC, {a}.seq ASC",
            "marks": f"{a}.sort_score DESC, {a}.seq ASC",
            "players": f"{a}.sort_players DESC, {a}.seq ASC",
            "clicks": f"{a}.sort_players DESC, {a}.seq ASC",
            "pre": f"{a}.sort_pre DESC, {a}.seq ASC",
            "words": f"{a}.sort_pre DESC, {a}.seq ASC",
            "name": f"{a}.name COLLATE BINARY ASC, {a}.seq ASC",
            "title": f"{a}.name COLLATE BINARY ASC, {a}.seq ASC",
            "year": f"{a}.year_text DESC, {a}.seq ASC",
            "created": f"{a}.sort_created DESC, {a}.seq ASC",
            "updated": f"{a}.sort_created DESC, {a}.seq ASC",
            "new": f"{a}.sort_created DESC, {a}.seq ASC",
        }
        return mapping.get(str(sort or ""), f"{a}.sort_created DESC, {a}.seq ASC")

    def _rebuild_tag_stats(self, kind: str, total: int, now: int) -> None:
        counts = self.conn.execute(
            """
            SELECT tag, COUNT(DISTINCT uid) AS df
            FROM item_tag
            WHERE kind=?
            GROUP BY tag
            """,
            (kind,),
        ).fetchall()
        stat_rows = []
        denominator = max(1, total + 1)
        for row in counts:
            df = int(row["df"])
            # 平滑 IDF：稀有标签权重高，覆盖全库的泛标签权重接近 0。
            idf = math.log(denominator / (df + 1)) + 1.0
            stat_rows.append((kind, row["tag"], df, idf, now))
        self.conn.executemany(
            """
            INSERT INTO tag_stat(kind, tag, df, idf, updated_at)
            VALUES (?,?,?,?,?)
            ON CONFLICT(kind, tag) DO UPDATE SET
                df=excluded.df,
                idf=excluded.idf,
                updated_at=excluded.updated_at
            """,
            stat_rows,
        )

    @staticmethod
    def _in_clause(values: Optional[Iterable[Any]], column: str) -> tuple[str, List[Any]]:
        if values is None:
            return "", []
        clean = [str(x) for x in values if str(x).strip()]
        if not clean:
            return " AND 0=1", []
        placeholders = ",".join("?" for _ in clean)
        return f" AND {column} IN ({placeholders})", clean

    def _build_app_filters(
        self,
        *,
        q: str = "",
        tags: Optional[Sequence[str]] = None,
        categories: Optional[Sequence[str]] = None,
        author: str = "",
        typ: str = "",
        ranking: str = "",
        section_ids: Optional[Iterable[str]] = None,
        hidden_only: bool = False,
        edited_only: bool = False,
        edited_ids: Optional[Iterable[str]] = None,
        hide_no_raw: bool = True,
    ) -> tuple[str, List[Any]]:
        where = ["i.kind='app'"]
        params: List[Any] = []

        if hidden_only:
            where.append("i.hidden=1")
        else:
            where.append("i.hidden=0")

        if hide_no_raw:
            where.append("i.has_raw_false=0")

        if typ:
            where.append("i.typ=?")
            params.append(str(typ))

        if categories:
            clean_categories = [str(x) for x in categories if str(x)]
            if clean_categories:
                clause, vals = self._in_clause(clean_categories, "i.category")
                where.append(clause.removeprefix(" AND "))
                params.extend(vals)

        if author:
            where.append("i.author=?")
            params.append(str(author))

        if ranking:
            where.append(
                """
                EXISTS (
                    SELECT 1 FROM item_ranking r
                    WHERE r.kind=i.kind AND r.uid=i.uid AND r.ranking=?
                )
                """
            )
            params.append(str(ranking))

        if section_ids is not None:
            section_set = {str(x) for x in section_ids if str(x)}
            if not section_set:
                where.append("0=1")
            else:
                clause, vals = self._in_clause(section_set, "i.item_id")
                where.append(clause.removeprefix(" AND "))
                params.extend(vals)

        if edited_only:
            edited_set = {str(x) for x in (edited_ids or []) if str(x)}
            if edited_set:
                placeholders = ",".join("?" for _ in edited_set)
                where.append(f"(i.custom=1 OR i.item_id IN ({placeholders}))")
                params.extend(sorted(edited_set))
            else:
                where.append("i.custom=1")

        if q:
            normalized_q = str(q).strip().lower()
            fts_query = _fts_candidate_query(normalized_q)
            if fts_query is not None:
                where.append(
                    """
                    i.uid IN (
                        SELECT uid FROM item_fts WHERE item_fts MATCH ?
                    )
                    """
                )
                params.append(fts_query)
            where.append("instr(i.search_text, ?) > 0")
            params.append(normalized_q)

        for tag in dict.fromkeys(str(x) for x in (tags or []) if str(x).strip()):
            where.append(
                """
                EXISTS (
                    SELECT 1 FROM item_tag t
                    WHERE t.kind=i.kind AND t.uid=i.uid AND t.tag=?
                )
                """
            )
            params.append(tag)

        return " WHERE " + " AND ".join(where), params

    @staticmethod
    def _order_sql(sort: str, alias: str = "c") -> str:
        a = alias
        mapping = {
            "score": f"{a}.sort_score DESC, {a}.seq ASC",
            "players": f"{a}.sort_players DESC, {a}.seq ASC",
            "pre": f"{a}.sort_pre DESC, {a}.seq ASC",
            "name": f"{a}.name COLLATE BINARY ASC, {a}.seq ASC",
            "created": f"{a}.sort_created DESC, {a}.seq ASC",
            "new": f"{a}.sort_created DESC, {a}.seq ASC",
        }
        return mapping.get(str(sort or ""), f"{a}.sort_created DESC, {a}.seq ASC")

    def search_apps(
        self,
        *,
        q: str = "",
        tags: Optional[Sequence[str]] = None,
        categories: Optional[Sequence[str]] = None,
        author: str = "",
        typ: str = "",
        ranking: str = "",
        section_ids: Optional[Iterable[str]] = None,
        hidden_only: bool = False,
        edited_only: bool = False,
        edited_ids: Optional[Iterable[str]] = None,
        hide_no_raw: bool = True,
        sort: str = "random",
        seed: str = "shelf",
        page: int = 1,
        limit: int = 48,
    ) -> Dict[str, Any]:
        """返回与 apps_page 相同的 total/page/limit/pages/items 外壳。"""
        try:
            page = max(1, int(page))
        except (TypeError, ValueError):
            page = 1
        try:
            limit = max(1, min(120, int(limit)))
        except (TypeError, ValueError):
            limit = 48

        where, params = self._build_app_filters(
            q=q,
            tags=tags,
            categories=categories,
            author=author,
            typ=typ,
            ranking=ranking,
            section_ids=section_ids,
            hidden_only=hidden_only,
            edited_only=edited_only,
            edited_ids=edited_ids,
            hide_no_raw=hide_no_raw,
        )

        total = int(
            self.conn.execute(f"SELECT COUNT(*) FROM item i{where}", params).fetchone()[0]
        )
        pages = (total + limit - 1) // limit if limit else 0
        offset = (page - 1) * limit

        # 浏览型查询只有可见性/hasRaw 条件，可直接沿排序索引取当前页；标签、
        # 关键词、作者、分区、编辑态等选择条件可能低命中，先物化窄候选集，避免
        # 查询规划器沿热度索引扫描大量不匹配行后回表读 payload。
        # 纯编辑态有 custom 复合/部分索引，直接沿索引分页；只有关键词、标签、
        # 作者、分区等需要跨字段召回的条件才物化窄候选集。
        materialize_candidates = bool(
            q.strip()
            or tags
            or categories
            or author.strip()
            or ranking.strip()
            or section_ids is not None
        )

        if sort == "random":
            # 保持与旧 random.Random(seed).shuffle(result) 相同的稳定翻页语义。
            # CTE 只携带 uid/seq，避免随机全量排序时读取 payload 大字段。
            uid_rows = self.conn.execute(
                f"""
                WITH candidate AS MATERIALIZED (
                    SELECT i.uid, i.seq FROM item i{where}
                )
                SELECT uid FROM candidate ORDER BY seq ASC
                """,
                params,
            ).fetchall()
            uids = [row["uid"] for row in uid_rows]
            random.Random(str(seed) or "shelf").shuffle(uids)
            page_uids = uids[offset:offset + limit]
            items = self._payloads_by_uid_order(page_uids)
        elif not materialize_candidates:
            order_sql = self._order_sql(sort, "i")
            rows = self.conn.execute(
                f"""
                SELECT i.payload
                FROM item i
                {where}
                ORDER BY {order_sql}
                LIMIT ? OFFSET ?
                """,
                [*params, limit, offset],
            ).fetchall()
            items = [json.loads(row["payload"]) for row in rows]
        else:
            order_sql = self._order_sql(sort, "c")
            # 先在窄列候选集上完成过滤、排序和分页，最后只对当前页回表取 payload。
            rows = self.conn.execute(
                f"""
                WITH candidate AS MATERIALIZED (
                    SELECT
                        i.uid,
                        i.seq,
                        i.name,
                        i.sort_score,
                        i.sort_players,
                        i.sort_pre,
                        i.sort_created
                    FROM item i
                    {where}
                )
                SELECT i.payload
                FROM candidate c
                JOIN item i ON i.uid = c.uid
                ORDER BY {order_sql}
                LIMIT ? OFFSET ?
                """,
                [*params, limit, offset],
            ).fetchall()
            items = [json.loads(row["payload"]) for row in rows]

        return {
            "ok": True,
            "total": total,
            "page": page,
            "limit": limit,
            "pages": pages,
            "items": items,
        }

    def _payloads_by_uid_order(self, uids: Sequence[str]) -> List[Dict[str, Any]]:
        if not uids:
            return []
        placeholders = ",".join("?" for _ in uids)
        rows = self.conn.execute(
            f"SELECT uid, payload FROM item WHERE uid IN ({placeholders})",
            list(uids),
        ).fetchall()
        by_uid = {row["uid"]: json.loads(row["payload"]) for row in rows}
        return [by_uid[uid] for uid in uids if uid in by_uid]

    def related_apps(
        self,
        item_id: str,
        *,
        limit: int = 24,
        min_shared_tags: int = 1,
        include_hidden: bool = False,
    ) -> Dict[str, Any]:
        """基于 IDF 标签重合的相关推荐。

        只通过标签倒排表召回候选，不计算 20 万条目全量两两相似度。
        """
        limit = max(1, min(120, int(limit)))
        item_id = str(item_id)
        seed_row = self.conn.execute(
            """
            SELECT uid FROM item
            WHERE kind='app' AND item_id=?
            ORDER BY seq ASC LIMIT 1
            """,
            (item_id,),
        ).fetchone()
        if seed_row is None:
            return {"ok": True, "items": [], "total": 0, "mode": "tag_idf"}
        seed_uid = seed_row["uid"]

        hidden_sql = "" if include_hidden else "AND i.hidden=0 AND i.has_raw_false=0"
        min_shared = max(1, int(min_shared_tags))
        rows = self.conn.execute(
            f"""
            WITH seed_tag AS (
                SELECT t.tag, COALESCE(s.idf, 1.0) AS weight
                FROM item_tag t
                LEFT JOIN tag_stat s
                  ON s.kind=t.kind AND s.tag=t.tag
                WHERE t.kind='app' AND t.uid=?
            ),
            candidate AS (
                SELECT
                    t.uid,
                    COUNT(DISTINCT t.tag) AS shared_count,
                    SUM(w.weight) AS tag_score
                FROM item_tag t
                JOIN seed_tag w ON w.tag=t.tag
                JOIN item i ON i.uid=t.uid
                WHERE t.kind='app'
                  AND t.uid <> ?
                  AND i.item_id <> ?
                  {hidden_sql}
                GROUP BY t.uid
                HAVING COUNT(DISTINCT t.tag) >= ?
            )
            SELECT
                c.uid,
                c.shared_count,
                c.tag_score,
                i.item_id,
                i.payload
            FROM candidate c
            JOIN item i ON i.uid=c.uid
            ORDER BY c.tag_score DESC, c.shared_count DESC,
                     i.sort_score DESC, i.seq ASC
            LIMIT ?
            """,
            (seed_uid, seed_uid, item_id, min_shared, limit),
        ).fetchall()

        seed_tags = {
            row["tag"]
            for row in self.conn.execute(
                "SELECT tag FROM item_tag WHERE kind='app' AND uid=?", (seed_uid,)
            ).fetchall()
        }
        result = []
        for row in rows:
            item = json.loads(row["payload"])
            candidate_tags = set(_terms(item.get("tags")))
            shared = sorted(seed_tags & candidate_tags)
            if shared:
                # 复制后附加推荐理由，避免修改调用方可能复用的缓存 dict。
                item = dict(item)
                item["sharedTags"] = shared
                item["relatedScore"] = round(float(row["tag_score"]), 6)
                result.append(item)

        return {"ok": True, "items": result, "total": len(result), "mode": "tag_idf"}
