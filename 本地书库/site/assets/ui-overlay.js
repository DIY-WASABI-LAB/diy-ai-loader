/* 站点统一弹层/抽屉可达性工具（B5-01/02/03 修复）
 * 职责：refcount 背景滚动锁、打开焦点移入、Tab 焦点陷阱（iframe 内焦点不抢）、
 * Esc / 遮罩点击关闭、关闭后焦点归还触发元素。各页面复用本工具，避免各自重复计数遗漏。
 * 仅做 DOM 可达性处理，不触发任何保存/删除/导入接口。
 */
(function (global) {
  "use strict";

  var stack = [];      // { el, lastFocus, mode, onClose }
  var lockCount = 0;

  function lock() {
    if (lockCount++ === 0) document.body.classList.add("modal-open");
  }
  function unlock() {
    if (lockCount > 0 && --lockCount === 0) document.body.classList.remove("modal-open");
  }

  function focusables(container) {
    if (!container) return [];
    var sel = 'a[href],button:not([disabled]),input:not([disabled]),select,textarea,[tabindex]:not([tabindex="-1"])';
    return Array.prototype.slice.call(container.querySelectorAll(sel)).filter(function (el) {
      return el.offsetParent !== null || el === document.activeElement;
    });
  }

  function visible(rec) {
    if (!rec || !rec.el) return false;
    if (rec.mode === "open") return rec.el.classList.contains("open");
    return !rec.el.classList.contains("hidden");
  }

  function focusFirst(rec) {
    var items = focusables(rec.el);
    var target = items[0] || rec.el;
    if (target && target.focus) {
      try { target.focus({ preventScroll: true }); } catch (e) { target.focus(); }
    }
  }

  // 焦点落在 iframe 内时，父页不拦截 Tab，避免破坏成品内部输入；
  // 此时 activeElement 为 iframe 元素本身，交由浏览器在文档边界间移动。
  function trap(rec, e) {
    if (e.key !== "Tab") return;
    var af = document.activeElement;
    if (!af || af.tagName === "IFRAME") return;
    var items = focusables(rec.el);
    if (!items.length) { e.preventDefault(); return; }
    var first = items[0], last = items[items.length - 1];
    var inside = af && rec.el.contains(af);
    if (e.shiftKey && (!inside || af === first)) { e.preventDefault(); last.focus(); }
    else if (!e.shiftKey && (!inside || af === last)) { e.preventDefault(); first.focus(); }
  }

  function open(opts) {
    opts = opts || {};
    var el = opts.el || document.getElementById(opts.id);
    if (!el) return null;
    var existing = stack.find(function (s) { return s.el === el; });
    if (existing) {
      // 复用原记录并移到栈顶：不重复加锁，保证开闭引用计数严格配对。
      stack.splice(stack.indexOf(existing), 1);
      existing.lastFocus = opts.trigger || existing.lastFocus || document.activeElement;
      existing.mode = opts.mode || existing.mode;
      existing.onClose = opts.onClose || existing.onClose;
      if (existing.mode === "open") el.classList.add("open");
      else el.classList.remove("hidden");
      stack.push(existing);
      focusFirst(existing);
      return existing;
    }
    var rec = {
      el: el,
      lastFocus: opts.trigger || document.activeElement,
      mode: opts.mode || "hidden", // "hidden"：.modal.hidden；"open"：抽屉 .open
      onClose: opts.onClose || null
    };
    stack.push(rec);
    if (rec.mode === "open") el.classList.add("open");
    else el.classList.remove("hidden");
    if (opts.noLock !== true) lock();
    focusFirst(rec);
    return rec;
  }

  function restoreFocus(rec) {
    var t = rec.lastFocus;
    // 仅当触发节点仍挂在文档内才归还；detached/非聚焦节点不强行 focus，避免焦点落空。
    if (t && t.focus && t.isConnected && document.body.contains(t)) {
      try { t.focus({ preventScroll: true }); } catch (e) { try { t.focus(); } catch (_) {} }
    }
  }

  function close(el) {
    if (!el) return;
    var idx = stack.findIndex(function (s) { return s.el === el; });
    if (idx >= 0) {
      var rec = stack.splice(idx, 1)[0];
      if (rec.onClose) { try { rec.onClose(); } catch (e) {} }
      unlock();
      restoreFocus(rec);
    }
    if (el.classList.contains("open")) el.classList.remove("open");
    else el.classList.add("hidden");
  }

  function closeTop() {
    if (!stack.length) return;
    close(stack[stack.length - 1].el);
  }

  function top() {
    for (var i = stack.length - 1; i >= 0; i--) {
      if (visible(stack[i])) return stack[i].el;
    }
    return null;
  }

  document.addEventListener("keydown", function (e) {
    if (e.key === "Escape") {
      if (!stack.length) return;
      e.preventDefault();
      e.stopPropagation();
      closeTop();
      return;
    }
    var t = top();
    if (t) {
      var rec = stack.find(function (s) { return s.el === t; });
      if (rec) trap(rec, e);
    }
  });

  document.addEventListener("click", function (e) {
    if (!stack.length) return;
    var rec = stack[stack.length - 1];
    if (visible(rec) && e.target === rec.el) close(rec.el);
  });

  global.UIOverlay = {
    open: open,
    close: close,
    closeTop: closeTop,
    top: top,
    lock: lock,
    unlock: unlock,
    focusables: focusables
  };
})(window);
