"""公共数据根解析（契约 §7 / B3-101~105、B3-122）。

解析顺序（唯一仲裁口径，禁止各入口再抄一份实现）：

    命令行 ``--root``  >  环境变量 ``LIB_ROOT``  >  环境变量 ``OFFLINE_LIB_ROOT``
    >  ini（相对路径基于 ini 所在目录解析）  >  脚本上级目录。

ini 默认取脚本上级目录下的 ``离线库设置.ini``；ini 缺失/编码错/权限不足时
记 WARN 后显式回落脚本上级目录，不再静默 pass。
"""
from __future__ import annotations

import logging
import os
import sys
from pathlib import Path
from typing import Optional, Tuple

INI_NAME = "离线库设置.ini"
INI_KEYS = ("离线库目录", "root", "libroot")

logger = logging.getLogger("libroot")


def _parse_argv_root(argv: list[str]) -> Optional[Path]:
    for i, a in enumerate(argv):
        s = str(a)
        if s == "--root" and i + 1 < len(argv):
            return Path(argv[i + 1]).resolve()
        if s.startswith("--root="):
            return Path(s.split("=", 1)[1]).resolve()
    return None


def resolve_root(
    script_file: str,
    argv: Optional[list[str]] = None,
    ini_path: Optional[Path] = None,
) -> Tuple[Path, str]:
    """按契约 §7 顺序解析数据根，返回 ``(根路径, 来源标签)``。"""
    args = list(sys.argv[1:] if argv is None else argv)
    cli = _parse_argv_root(args)
    if cli is not None:
        return cli, "命令行 --root"

    lib_root = os.environ.get("LIB_ROOT", "").strip()
    if lib_root:
        return Path(lib_root).resolve(), "环境变量 LIB_ROOT"
    offline_root = os.environ.get("OFFLINE_LIB_ROOT", "").strip()
    if offline_root:
        return Path(offline_root).resolve(), "环境变量 OFFLINE_LIB_ROOT"

    base = Path(script_file).resolve().parent
    ini = ini_path or (base.parent / INI_NAME)
    try:
        for line in ini.read_text(encoding="utf-8-sig").splitlines():
            s = line.strip()
            if not s or s[0] in "#;" or "=" not in s:
                continue
            k, v = s.split("=", 1)
            if k.strip().lower() in INI_KEYS and v.strip():
                rel = Path(v.strip())
                if not rel.is_absolute():
                    rel = ini.parent / rel
                return rel.resolve(), f"ini {ini.name} 的 {k.strip()}"
    except Exception as exc:  # noqa: BLE001 - 回落默认根前统一记 WARN
        logger.warning("ini 读取失败 %s: %s", ini, exc)

    return base.parent, "脚本上级目录"


_cache: dict[str, Tuple[Path, str]] = {}


def warn(tag: str, exc: BaseException) -> None:
    """统一告警出口：记 WARNING 日志（异常类型 + 消息，截断），不再静默 pass。"""
    logger = logging.getLogger("libroot")
    if not logger.handlers:
        handler = logging.StreamHandler()
        handler.setFormatter(logging.Formatter("[%(name)s] %(levelname)s %(message)s"))
        logger.addHandler(handler)
    logger.warning("%s: %s: %s", tag, type(exc).__name__, str(exc)[:300])


def get_root(
    script_file: str,
    *,
    ini_path: Optional[Path] = None,
    refresh: bool = False,
) -> Tuple[Path, str]:
    """惰性解析并缓存：首次访问时解析；``refresh=True`` 强制重算（测试/换根用）。"""
    key = f"{Path(script_file).resolve()}|{ini_path}"
    if refresh or key not in _cache:
        _cache[key] = resolve_root(script_file, ini_path=ini_path)
    return _cache[key]
