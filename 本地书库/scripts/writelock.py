# -*- coding: utf-8 -*-
"""跨进程写锁（书库侧唯一入口）。

与 serve.py 的 _CrossProcessWriteLock 指向同一个文件 `data/locks/write.lock`，
POSIX 用 fcntl.flock、Windows 用 msvcrt.locking，两侧都是独占锁。
采集脚本（crawl.py / daily_update.py）与 HTTP 服务（serve.py）共用这把锁，
避免「全量重建索引」覆盖「serve 侧并发写入」导致丢用户数据（B4-103）。

锁等待超时会写 stderr 日志并抛出 LockTimeout，绝不静默跳过。
"""
import os
import sys
import threading
import time
from contextlib import contextmanager
from pathlib import Path

DEFAULT_TIMEOUT = float(os.environ.get("LIB_WRITE_LOCK_TIMEOUT", "30"))


class LockTimeout(RuntimeError):
    pass


class CrossProcessWriteLock(object):
    def __init__(self, lock_file):
        self._rlock = threading.RLock()
        self._file = Path(lock_file)
        self._fd = None

    def _acquire_file(self):
        self._file.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(self._file), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except Exception:
            os.close(fd)
            raise
        self._fd = fd

    def _release_file(self):
        if self._fd is None:
            return
        try:
            if os.name == "nt":
                import msvcrt
                msvcrt.locking(self._fd, msvcrt.LK_UNLCK, 1)
            else:
                import fcntl
                fcntl.flock(self._fd, fcntl.LOCK_UN)
        finally:
            os.close(self._fd)
            self._fd = None

    def acquire(self, timeout=None):
        timeout = DEFAULT_TIMEOUT if timeout is None else float(timeout)
        self._rlock.acquire()
        end = time.time() + timeout
        delay = 0.05
        while True:
            try:
                self._acquire_file()
                return
            except Exception as exc:
                if time.time() >= end:
                    self._rlock.release()
                    msg = ("[writelock] 等待写锁超时 %.1fs: %s (%s)"
                           % (timeout, self._file, type(exc).__name__))
                    try:
                        sys.stderr.write(msg + "\n")
                        sys.stderr.flush()
                    except Exception:
                        pass
                    raise LockTimeout(msg)
                time.sleep(delay)
                delay = min(delay * 2, 0.5)

    def release(self):
        try:
            self._release_file()
        finally:
            self._rlock.release()

    def __enter__(self):
        self.acquire()
        return self

    def __exit__(self, *exc):
        self.release()


_LOCKS = {}
_LOCKS_GUARD = threading.Lock()


def lock_for(data_dir):
    """同一进程内同一 data 目录复用同一把锁对象（线程可重入）。"""
    key = str(Path(data_dir).resolve()).lower()
    with _LOCKS_GUARD:
        obj = _LOCKS.get(key)
        if obj is None:
            obj = CrossProcessWriteLock(Path(data_dir) / "locks" / "write.lock")
            _LOCKS[key] = obj
        return obj


@contextmanager
def index_write_lock(data_dir, timeout=None):
    lk = lock_for(data_dir)
    lk.acquire(timeout)
    try:
        yield lk
    finally:
        lk.release()