#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""书库第一方 SSRF 公共判定小函数（非第三方）。

口径（与审查报告 06 P2-1/P2-2/P2-3 对应）：
- scheme 仅放行 http/https；
- 回环 / 链路本地 / 未指定 / 组播 / 保留地址一律拦截，不进入允许列表；
- 私网段（10/8、172.16/12、192.168/16、容器内网等 ipaddress.is_private 命中项）
  默认拦截；用户确有局域网媒体/爬虫源时，可通过环境变量
  ``DIYAI_LIB_PRIVATE_ALLOW`` 逗号分隔放行（支持主机名、IP 或 CIDR）；
- 公网地址放行。

DNS 重绑定时机：判定在“出站请求前”执行；重定向逐跳复用各调用点现有的
StrictRedirectHandler / 白名单校验，每跳再次解析目标主机。本模块不做“解析后
固定 IP 连接”，避免改动现有 urllib 链路；如后续要彻底防重绑定，应在连接层
固定解析结果（列入后续批次）。
"""
from __future__ import annotations

import ipaddress
import os
import socket
from urllib.parse import urlparse

_ALLOW_ENV = "DIYAI_LIB_PRIVATE_ALLOW"


def _allow_tokens() -> list:
    raw = os.environ.get(_ALLOW_ENV, "") or ""
    return [x.strip().lower() for x in raw.replace(";", ",").split(",") if x.strip()]


def _as_network(tok: str):
    try:
        return ipaddress.ip_network(tok, strict=False)
    except ValueError:
        return None


def _ip_high_risk(ip: ipaddress._BaseAddress) -> bool:
    return (ip.is_loopback or ip.is_link_local or ip.is_unspecified
            or ip.is_multicast or ip.is_reserved)


def _ip_allowed(ip: ipaddress._BaseAddress, allow: list) -> bool:
    for tok in allow:
        net = _as_network(tok)
        if net is not None:
            if ip in net:
                return True
        elif str(ip) == tok:
            return True
    return False


def resolve_host(host: str) -> list:
    """返回候选地址（含原主机名）；getaddrinfo 失败时仅保留原主机名。"""
    candidates = [host]
    try:
        candidates += [ai[4][0] for ai in socket.getaddrinfo(host, None)]
    except OSError:
        pass
    return candidates


def host_blocked(host: str, resolve: bool = True):
    """判定单个主机。

    返回 ``(blocked, reason)``：``blocked`` 为 True 时 ``reason`` 记录被拦类别，
    便于日志与测试断言。公网放行；允许列表主机名/IP/CIDR 放行。
    """
    host = (host or "").strip().lower().rstrip(".")
    if not host:
        return True, "empty host"
    allow = _allow_tokens()
    if host in allow:
        return False, "allowlist host"

    candidates = resolve_host(host) if resolve else [host]
    blocked = False
    reason = ""
    for addr in candidates:
        try:
            ip = ipaddress.ip_address(addr)
        except ValueError:
            continue
        if _ip_high_risk(ip):
            return True, "high-risk address: %s" % addr
        if ip.is_private and not _ip_allowed(ip, allow):
            blocked = True
            reason = "private address: %s" % addr
    return blocked, reason


def url_blocked(url: str, resolve: bool = True):
    """判定完整 URL：scheme + 主机。返回 ``(blocked, reason)``。"""
    try:
        parsed = urlparse(str(url or ""))
    except Exception:
        return True, "bad url"
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        return True, "bad scheme"
    return host_blocked(parsed.hostname or "", resolve=resolve)
