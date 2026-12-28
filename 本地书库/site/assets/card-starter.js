/* 角色卡交互式开局器共享逻辑（角色卡优化-20261217）
 * 策略：宽松 sandbox（脚本/同源/表单/弹窗/下载均放开），用 iframe 隔离样式与脚本；
 * iframe 继承父级同源，localStorage / sessionStorage 原生可用；postMessage 桥仅接受已登记 iframe 来源。
 */
(function () {
  "use strict";

  var SANDBOX = "allow-scripts allow-same-origin allow-forms allow-popups allow-modals allow-downloads";
  var registered = new Map(); // ev.source -> {cardId, host, onOpening, onResult, onError, ready, timer}

  function esc(s) {
    return String(s == null ? "" : s)
      .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;").replace(/'/g, "&#39;");
  }

  function storageKey(cardId) { return "diyai.card.starter." + cardId + ".v1"; }

  function legacyCopy(text) {
    var ta = document.createElement("textarea");
    ta.value = text;
    ta.style.position = "fixed"; ta.style.opacity = "0";
    document.body.appendChild(ta); ta.select();
    var ok = false;
    try { ok = document.execCommand("copy"); } catch (e) { ok = false; }
    ta.remove(); return ok;
  }

  function copyText(text) {
    text = String(text || "");
    if (!text) return Promise.resolve(false);
    if (navigator.clipboard && navigator.clipboard.writeText) {
      return navigator.clipboard.writeText(text).then(function () { return true; })
        .catch(function () { return legacyCopy(text); });
    }
    return Promise.resolve(legacyCopy(text));
  }

  function normalizeType(type) {
    if (!type) return "";
    var prefix = "diyai:starter:";
    return type.indexOf(prefix) === 0 ? type.slice(prefix.length) : type;
  }

  function onMessage(ev) {
    var rec = registered.get(ev.source);
    if (!rec) return;
    var data = ev.data;
    if (!data || typeof data !== "object") return;
    var type = normalizeType(data.type);
    if (type === "ready") rec.ready = true;
    else if (type === "opening" && rec.onOpening) rec.onOpening(String(data.text || ""));
    else if (type === "result") {
      if (rec.onResult) rec.onResult(String(data.text || ""));
      else if (rec.onOpening) rec.onOpening(String(data.text || ""));
    }
    else if (type === "error" && rec.onError) rec.onError(String(data.text || data.error || ""));
    else if (type === "copy") copyText(String(data.text || ""));
    else if (type === "save") {
      try { localStorage.setItem(storageKey(rec.cardId), JSON.stringify({ key: data.key, state: data.state })); } catch (e) {}
    }
  }
  window.addEventListener("message", onMessage);

  var FORMAT_LABELS = {
    diyai: "DIY-AI mods",
    catai: "参考卡 · catai",
    tavern_v2: "Tavern V2",
    tavern_v3: "Tavern V3",
    tavern_v1: "Tavern V1",
    generic_json: "通用 JSON",
    character_png: "PNG 内嵌卡",
    character_webp: "WebP 内嵌卡",
    html_card: "HTML 动态卡",
    legacy: "本库旧卡"
  };

  function formatLabel(fmt) { return FORMAT_LABELS[fmt] || fmt || "未知格式"; }

  function capabilityBanner(card) {
    var caps = (card && card.capabilities) || {};
    var ch = (card && card.character) || {};
    if (caps.needsPrompt) {
      return '<div class="cap-banner cap-warn"><span>⚠️</span><div>' +
        '<div class="cap-title">仅开局展示 / 需补提示词</div>' +
        '<div>这张卡未下发设定提示词或世界书，不能直接本地对话；可先体验交互式开局器，' +
        '在后台补填「设定提示词 / 世界书」后再开始聊天。</div></div></div>';
    }
    return '<div class="cap-banner cap-ok"><span>✓</span><div>' +
      '<div class="cap-title">可本地运行</div>' +
      '<div>设定提示词 ' + (ch.prompt ? String(ch.prompt).length + " 字" : "无") +
      " · 世界书 " + (ch.worldbook ? String(ch.worldbook).length + " 字" : "无") + "。</div></div></div>";
  }

  function frameDoc(html) {
    // 宽松策略：不注入 CSP 白名单，保留内联脚本/样式/动画/画布/外链图片与字体能力。
    return "<!doctype html><html><head><meta charset=\"utf-8\"></head><body style=\"margin:0\">" +
      String(html || "") + "</body></html>";
  }

  function registerFrame(win, cardId, onOpening, onError, host, onResult) {
    registered.set(win, { cardId: cardId, host: host || null, onOpening: onOpening, onResult: onResult || null, onError: onError, ready: false });
  }

  // 重建预览前，清掉同一宿主上已失效的旧 iframe 登记，避免 Map 累积与孤儿消息路由。
  function unregisterHost(host) {
    if (!host) return;
    registered.forEach(function (rec, win) { if (rec.host === host) registered.delete(win); });
  }

  // 弹层可达性适配：优先复用站点统一 UIOverlay（背景锁 / Esc / 焦点陷阱 / 焦点归还）；
  // UIOverlay 缺失（如离线单文件未内联本工具）时走本地最小兜底，保证不破坏成品内部输入。
  var OVL = window.UIOverlay || null;

  function overlayFocusables(container) {
    if (!container) return [];
    var sel = 'a[href],button:not([disabled]),input:not([disabled]),select,textarea,[tabindex]:not([tabindex="-1"])';
    return Array.prototype.slice.call(container.querySelectorAll(sel)).filter(function (el) {
      return el.offsetParent !== null || el === document.activeElement;
    });
  }

  function overlayLock() { if (OVL) OVL.lock(); else document.body.classList.add("modal-open"); }
  function overlayUnlock() { if (OVL) OVL.unlock(); else document.body.classList.remove("modal-open"); }
  function restoreTargetOk(t) { return !!(t && t.focus && t.isConnected && document.body.contains(t)); }

  function overlayFocusFirst(container) {
    var items = overlayFocusables(container);
    var target = items[0] || container;
    if (target && target.focus) { try { target.focus({ preventScroll: true }); } catch (e) { target.focus(); } }
  }

  // Tab 陷阱：焦点在 iframe 内（activeElement 为 iframe）时不拦截，交给浏览器在文档边界间移动。
  function overlayTrap(container, e) {
    if (e.key !== "Tab") return;
    var af = document.activeElement;
    if (!af || af.tagName === "IFRAME") return;
    var items = overlayFocusables(container);
    if (!items.length) { e.preventDefault(); return; }
    var first = items[0], last = items[items.length - 1];
    var inside = af && container.contains(af);
    if (e.shiftKey && (!inside || af === first)) { e.preventDefault(); last.focus(); }
    else if (!e.shiftKey && (!inside || af === last)) { e.preventDefault(); first.focus(); }
  }

  function setStatus(wrap, state, message, retryFn) {
    var old = wrap.querySelector(".starter-status");
    if (old) old.remove();
    if (!state) return;
    var el = document.createElement("div");
    el.className = "starter-status";
    if (state === "loading") el.innerHTML = '<span class="spinner"></span><span>' + esc(message || "开局器加载中…") + "</span>";
    else if (state === "warn") el.innerHTML = "<span>⚠️</span><span>" + esc(message || "") + "</span>";
    else if (state === "fallback") el.innerHTML = "<span>📄</span><span>" + esc(message || "") + "</span>";
    if (retryFn) {
      var btn = document.createElement("button");
      btn.className = "btn"; btn.style.marginLeft = "8px"; btn.textContent = "重试";
      btn.onclick = retryFn; el.appendChild(btn);
    }
    wrap.appendChild(el);
  }

  function mountStarter(host, card, opts) {
    opts = opts || {};
    var cardId = card.id || "";
    var starter = card.interactiveStarter;
    var html = starter && starter.html ? starter.html : "";
    unregisterHost(host);
    host.innerHTML = "";

    var wrap = document.createElement("div");
    wrap.className = "starter-frame-wrap";
    var frame = document.createElement("iframe");
    frame.className = "starter-frame";
    frame.sandbox = SANDBOX;
    frame.referrerPolicy = "no-referrer";
    frame.setAttribute("allow", "fullscreen; autoplay; clipboard-read; clipboard-write");
    wrap.appendChild(frame);
    host.appendChild(wrap);

    var timer = null, settled = false;
    function finishOk() {
      if (settled) return; settled = true;
      if (timer) { clearTimeout(timer); timer = null; }
      setStatus(wrap, "");
    }
    function fail() {
      if (settled) return; settled = true;
      if (timer) { clearTimeout(timer); timer = null; }
      var fallbackText = (card.character && card.character.opening) || card.summary || "";
      setStatus(wrap, "fallback", "开局器未能完整加载，已降级为纯文本。" + (fallbackText ? "开场白见下方文本。" : ""), mount);
    }
    function mount() {
      settled = false;
      var old = wrap.querySelector(".starter-status"); if (old) old.remove();
      frame.srcdoc = frameDoc(html);
      registerFrame(frame.contentWindow, cardId, opts.onOpening, opts.onError, host, opts.onResult);
      setStatus(wrap, "loading", "开局器加载中…");
      timer = setTimeout(function () { if (!settled) fail(); }, 12000);
    }
    frame.addEventListener("load", finishOk);
    if (!html) {
      setStatus(wrap, "fallback", "这张卡没有交互式开局页。");
      return { frame: frame, reload: function () {} };
    }
    mount();
    return { frame: frame, reload: mount };
  }

  function openOverlay(card, opts) {
    opts = opts || {};
    var cardId = card.id || "";
    var starter = card.interactiveStarter;
    var html = starter && starter.html ? starter.html : "";
    var overlay = document.createElement("div");
    overlay.className = "starter-overlay";
    overlay.innerHTML =
      '<div class="starter-overlay-bar">' +
      '  <span class="title">' + esc(card.name || "交互式开局") + "</span>" +
      '  <button class="btn" data-act="copy-opening">复制开局文本</button>' +
      '  <button class="btn" data-act="inject">注入聊天</button>' +
      '  <button class="btn" data-act="reset">清除开局状态</button>' +
      '  <button class="btn btn-primary" data-act="close">关闭</button>' +
      "</div>" +
      '<div class="starter-overlay-body"><iframe class="starter-frame" sandbox="' + SANDBOX +
      '" referrerpolicy="no-referrer" allow="fullscreen; autoplay; clipboard-read; clipboard-write"></iframe></div>';
    var lastFocus = document.activeElement;
    document.body.appendChild(overlay);
    var frame = overlay.querySelector("iframe");
    var openingText = (card.character && card.character.opening) || "";

    function cleanup() { registered.delete(frame.contentWindow); overlay.remove(); }
    function restore() { if (restoreTargetOk(lastFocus)) { try { lastFocus.focus({ preventScroll: true }); } catch (e) { try { lastFocus.focus(); } catch (_) {} } } }
    function close() {
      if (onKey) document.removeEventListener("keydown", onKey);
      if (OVL) { OVL.close(overlay); } else { cleanup(); overlayUnlock(); restore(); }
    }
    function onKey(e) {
      if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); close(); return; }
      overlayTrap(overlay, e);
    }
    if (OVL) { OVL.open({ el: overlay, onClose: cleanup }); }
    else { overlayLock(); overlayFocusFirst(overlay); document.addEventListener("keydown", onKey); }

    overlay.querySelector('[data-act="close"]').onclick = close;
    overlay.querySelector('[data-act="copy-opening"]').onclick = function () {
      copyText(openingText).then(function (ok) {
        toast(ok ? "开局文本已复制" : "复制失败");
      });
    };
    overlay.querySelector('[data-act="inject"]').onclick = function () {
      if (opts.onInject) opts.onInject(openingText);
      close();
    };
    overlay.querySelector('[data-act="reset"]').onclick = function () {
      try { localStorage.removeItem(storageKey(cardId)); } catch (e) {}
      toast("开局状态已清除");
      frame.srcdoc = frameDoc(html);
    };

    // 弹层内生成的开局文本：更新局部 openingText，并回传父页 onOpening；注入优先使用最新文本。
    function onOpening(text) {
      openingText = text || openingText;
      if (opts.onOpening) opts.onOpening(openingText);
    }
    registerFrame(frame.contentWindow, cardId, onOpening, opts.onError, null);
    if (html) frame.srcdoc = frameDoc(html);
    else setStatus(overlay, "fallback", "这张卡没有交互式开局页。");

    overlay.addEventListener("click", function (ev) {
      if (ev.target === overlay) close();
    });
    return { overlay: overlay, frame: frame, close: close };
  }

  function openRawJson(cardId) {
    fetch("../api/app/" + encodeURIComponent(cardId) + "/raw-json")
      .then(function (r) { return r.json(); })
      .then(function (j) {
        if (!j || !j.ok) throw new Error("原始 JSON 不可用");
        var lastFocus = document.activeElement;
        var modal = document.createElement("div");
        modal.className = "rawjson-modal";
        modal.innerHTML =
          '<div class="rawjson-box">' +
          '  <div class="rawjson-head"><span class="title">原始 JSON</span>' +
          '  <button class="btn" data-act="copy">复制</button>' +
          '  <button class="btn" data-act="close">关闭</button></div>' +
          '  <div class="rawjson-body"><pre></pre></div></div>';
        modal.querySelector("pre").textContent = JSON.stringify(j.rawJson, null, 2);
        document.body.appendChild(modal);

        function cleanup() { modal.remove(); }
        function restore() { if (restoreTargetOk(lastFocus)) { try { lastFocus.focus({ preventScroll: true }); } catch (e) { try { lastFocus.focus(); } catch (_) {} } } }
        function close() {
          if (onKey) document.removeEventListener("keydown", onKey);
          if (OVL) { OVL.close(modal); } else { cleanup(); overlayUnlock(); restore(); }
        }
        function onKey(e) {
          if (e.key === "Escape") { e.preventDefault(); e.stopPropagation(); close(); return; }
          overlayTrap(modal, e);
        }
        if (OVL) { OVL.open({ el: modal, onClose: cleanup }); }
        else { overlayLock(); overlayFocusFirst(modal); document.addEventListener("keydown", onKey); }

        modal.querySelector('[data-act="close"]').onclick = close;
        modal.querySelector('[data-act="copy"]').onclick = function () {
          copyText(modal.querySelector("pre").textContent).then(function (ok) { toast(ok ? "已复制" : "复制失败"); });
        };
        modal.addEventListener("click", function (ev) { if (ev.target === modal) close(); });
      })
      .catch(function (e) { toast(e.message || "原始 JSON 读取失败"); });
  }

  // 旧卡兼容：从详情 descriptionRaw 提取完整 HTML 作为开局器
  function legacyStarterFromDetail(detail) {
    if (!detail) return null;
    var apps = (detail.data && detail.data.apps) || detail.apps || detail.app || {};
    var raw = apps.descriptionRaw || apps.description_raw || apps.description || "";
    if (raw && /^\s*(<!doctype\s+html|<html[\s>])/i.test(raw) || /<body[\s>]/i.test(raw)) {
      return { enabled: true, title: apps.name || "", html: raw, url: "", mode: "html" };
    }
    return null;
  }

  window.DIYAIStarter = {
    SANDBOX: SANDBOX,
    copyText: copyText,
    formatLabel: formatLabel,
    capabilityBanner: capabilityBanner,
    mountStarter: mountStarter,
    openOverlay: openOverlay,
    openRawJson: openRawJson,
    legacyStarterFromDetail: legacyStarterFromDetail,
    storageKey: storageKey
  };
})();
