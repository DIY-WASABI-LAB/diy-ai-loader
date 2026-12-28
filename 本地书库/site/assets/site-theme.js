/*
 * 本地书库 · 多主题切换器（site-theme.js）
 * - 仅依赖站点自身 DOM；不修改页面业务数据。
 * - 与各页面顶部内联脚本共用 localStorage key：diyai.site.theme.v1
 * - 支持实时预览、确认持久化、取消还原、跨页面/跨标签同步、滚动进度与交互微动效。
 */
(function () {
  "use strict";

  var STORAGE_KEY = "diyai.site.theme.v1";
  var THEMES = [
    { id: "default", name: "默认 · 纸墨书香", tag: "暖纸 / 墨色 / 鎏金", colors: ["#f7f1e4", "#b28a45", "#211e1a"] },
    { id: "aurora", name: "星渊极光", tag: "深空极光 / 冷冽星辉", colors: ["#62e8ff", "#8b7bff", "#58ffc8"] },
    { id: "neon", name: "霓虹脉冲", tag: "透视网格 / 赛博扫光", colors: ["#ff3fd8", "#21f6ff", "#c8ff3d"] },
    { id: "inkgold", name: "墨韵流金", tag: "墨雾流动 / 金粉微光", colors: ["#e2b56c", "#c98f3e", "#d05a45"] },
    { id: "forest", name: "森屿萤火", tag: "林间光束 / 萤火浮动", colors: ["#ffd166", "#6fe3a1", "#ff9f5a"] }
  ];
  var IDS = THEMES.map(function (t) { return t.id; });
  var root = document.documentElement;
  var savedId = "default";
  var previewId = "default";
  var panelOpen = false;
  var built = false;
  var lastFocus = null;
  var scrollRaf = 0;
  var els = { triggers: [] };

  function norm(id) {
    return IDS.indexOf(id) >= 0 ? id : "default";
  }
  function themeById(id) {
    id = norm(id);
    for (var i = 0; i < THEMES.length; i++) {
      if (THEMES[i].id === id) return THEMES[i];
    }
    return THEMES[0];
  }
  function readStore() {
    try { return norm(localStorage.getItem(STORAGE_KEY) || "default"); } catch (e) { return "default"; }
  }
  function writeStore(id) {
    try { localStorage.setItem(STORAGE_KEY, norm(id)); } catch (e) { /* 隐私模式/配额失败时仅本次会话生效 */ }
  }
  function applyTheme(id) {
    id = norm(id);
    root.setAttribute("data-site-theme", id);
  }

  /* ---------- 背景装饰层 ---------- */
  function buildFx() {
    if (document.getElementById("siteThemeFx")) {
      els.fx = document.getElementById("siteThemeFx");
      return;
    }
    var fx = document.createElement("div");
    fx.id = "siteThemeFx";
    fx.className = "st-fx";
    fx.setAttribute("aria-hidden", "true");
    var layers = [
      "st-aur1", "st-aur2", "st-aur3",
      "st-stars", "st-stars2",
      "st-grid", "st-scan",
      "st-ink1", "st-ink2", "st-ink3",
      "st-beam1", "st-beam2", "st-beam3",
      "st-mist1", "st-mist2"
    ];
    for (var i = 0; i < layers.length; i++) {
      var layer = document.createElement("i");
      layer.className = layers[i];
      fx.appendChild(layer);
    }
    var flies = document.createElement("span");
    flies.className = "st-flies";
    flies.setAttribute("aria-hidden", "true");
    for (var k = 0; k < 20; k++) {
      var fly = document.createElement("i");
      fly.style.left = ((k * 37 + 11) % 100) + "%";
      fly.style.top = ((k * 53 + 7) % 100) + "%";
      fly.style.setProperty("--d", (13 + (k % 7) * 1.8).toFixed(1) + "s");
      fly.style.setProperty("--dl", (-(k * 1.7)).toFixed(1) + "s");
      var size = 3 + ((k * 7) % 4);
      fly.style.width = size + "px";
      fly.style.height = size + "px";
      flies.appendChild(fly);
    }
    fx.appendChild(flies);
    var vig = document.createElement("i");
    vig.className = "st-vignette";
    fx.appendChild(vig);
    document.body.insertBefore(fx, document.body.firstChild);
    els.fx = fx;
  }

  /* ---------- 滚动进度条 ---------- */
  function buildScrollBar() {
    if (document.getElementById("stScrollBar")) {
      els.barWrap = document.getElementById("stScrollBar");
      els.bar = els.barWrap.querySelector("i");
      return;
    }
    var wrap = document.createElement("div");
    wrap.id = "stScrollBar";
    wrap.className = "st-scroll-bar";
    wrap.setAttribute("aria-hidden", "true");
    var bar = document.createElement("i");
    wrap.appendChild(bar);
    document.body.appendChild(wrap);
    els.barWrap = wrap;
    els.bar = bar;
  }
  function updateScroll() {
    var y = window.pageYOffset || document.documentElement.scrollTop || document.body.scrollTop || 0;
    root.classList.toggle("st-scrolled", y > 8);
    if (!els.bar) return;
    var doc = document.documentElement;
    var max = Math.max(1, (doc.scrollHeight || document.body.scrollHeight || 0) - window.innerHeight);
    var p = Math.max(0, Math.min(1, y / max));
    els.bar.style.transform = "scaleX(" + p.toFixed(4) + ")";
  }
  function onScroll() {
    if (scrollRaf) return;
    scrollRaf = window.requestAnimationFrame(function () {
      scrollRaf = 0;
      updateScroll();
    });
  }

  /* ---------- 选择器 UI ---------- */
  function makeEl(tag, cls, text) {
    var el = document.createElement(tag);
    if (cls) el.className = cls;
    if (text !== undefined && text !== null) el.textContent = text;
    return el;
  }

  function createTrigger(id, extraCls) {
    var trigger = document.createElement("button");
    trigger.type = "button";
    trigger.id = id;
    trigger.className = "btn st-trigger" + (extraCls ? " " + extraCls : "");
    trigger.setAttribute("aria-haspopup", "dialog");
    trigger.setAttribute("aria-expanded", "false");
    var dots = makeEl("span", "st-trigger-dots");
    dots.setAttribute("aria-hidden", "true");
    for (var d = 0; d < 3; d++) dots.appendChild(makeEl("i"));
    trigger.appendChild(dots);
    trigger.appendChild(makeEl("span", "st-trigger-label", "主题"));
    trigger._stBound = true;
    trigger.addEventListener("click", function () {
      if (panelOpen) cancelAndClose();
      else openPanel(trigger);
    });
    els.triggers.push(trigger);
    return trigger;
  }

  function buildUi() {
    if (built) return;
    built = true;
    buildFx();
    buildScrollBar();

    var anchor = document.querySelector(".topbar") ||
      document.querySelector(".wb-top-actions") ||
      document.querySelector(".cr-actions") ||
      document.querySelector(".top-actions") ||
      document.querySelector(".top");
    if (!anchor) return;
    if (anchor.querySelector(".st-trigger")) return;

    var existing = document.getElementById("stPanel");
    if (existing) {
      els.panel = existing;
      els.mask = document.getElementById("stMask");
      els.grid = document.getElementById("stGrid");
      els.current = document.getElementById("stCurrent");
      els.closeX = existing.querySelector(".st-x");
      els.triggers = Array.prototype.slice.call(document.querySelectorAll(".st-trigger"));
      bindPanelEvents();
      return;
    }

    /* 触发按钮：顶栏/工具区；index 首页 topbar 会被现有脚本隐藏，因此额外在 home-hero 放一个入口 */
    var trigger = createTrigger("stTrigger");
    var topActions = anchor.classList.contains("topbar") ? anchor.querySelector(".top-actions") : null;
    if (topActions && topActions.parentElement === anchor) {
      anchor.insertBefore(trigger, topActions);
    } else {
      anchor.appendChild(trigger);
    }
    var hero = document.querySelector(".home-hero");
    if (hero && !hero.querySelector(".st-trigger")) {
      var heroTrigger = createTrigger("stTriggerHome", "st-trigger-home");
      hero.appendChild(heroTrigger);
    }

    /* 遮罩与面板 */
    var mask = document.createElement("div");
    mask.id = "stMask";
    mask.className = "st-mask";
    mask.hidden = true;
    els.mask = mask;

    var panel = document.createElement("div");
    panel.id = "stPanel";
    panel.className = "st-panel";
    panel.hidden = true;
    panel.setAttribute("role", "dialog");
    panel.setAttribute("aria-modal", "true");
    panel.setAttribute("aria-label", "主题风格选择");
    els.panel = panel;

    var head = makeEl("div", "st-panel-head");
    var headText = makeEl("div", "st-panel-title-wrap");
    headText.appendChild(makeEl("h2", "st-panel-title", "主题风格"));
    headText.appendChild(makeEl("p", "st-panel-sub", "选中卡片即可实时预览；确认后保存到本机并跨页面生效。"));
    head.appendChild(headText);
    var closeX = makeEl("button", "st-x", "×");
    closeX.type = "button";
    closeX.setAttribute("aria-label", "关闭主题选择");
    closeX.addEventListener("click", cancelAndClose);
    head.appendChild(closeX);
    panel.appendChild(head);
    els.closeX = closeX;

    var grid = makeEl("div", "st-grid");
    grid.id = "stGrid";
    els.grid = grid;
    THEMES.forEach(function (t) {
      var card = document.createElement("button");
      card.type = "button";
      card.className = "st-card";
      card.setAttribute("data-theme", t.id);
      card.setAttribute("aria-pressed", "false");
      card.setAttribute("aria-label", "预览主题：" + t.name);
      var prev = makeEl("span", "st-prev st-prev-" + t.id);
      prev.setAttribute("aria-hidden", "true");
      for (var j = 0; j < 3; j++) prev.appendChild(makeEl("i"));
      prev.appendChild(makeEl("b"));
      card.appendChild(prev);
      var info = makeEl("span", "st-card-info");
      info.appendChild(makeEl("span", "st-card-name", t.name));
      info.appendChild(makeEl("span", "st-card-tag", t.tag));
      var sw = makeEl("span", "st-swatches");
      sw.setAttribute("aria-hidden", "true");
      for (var c = 0; c < t.colors.length; c++) {
        var dot = makeEl("i");
        dot.style.background = t.colors[c];
        sw.appendChild(dot);
      }
      info.appendChild(sw);
      card.appendChild(info);
      card.addEventListener("click", function () {
        previewTheme(t.id);
      });
      grid.appendChild(card);
    });
    panel.appendChild(grid);

    var foot = makeEl("div", "st-panel-foot");
    var current = makeEl("span", "st-current");
    current.id = "stCurrent";
    current.setAttribute("aria-live", "polite");
    els.current = current;
    foot.appendChild(current);
    var acts = makeEl("div", "st-foot-acts");
    var cancel = makeEl("button", "st-btn", "取消");
    cancel.type = "button";
    cancel.addEventListener("click", cancelAndClose);
    var apply = makeEl("button", "st-btn st-btn-apply", "应用主题");
    apply.type = "button";
    apply.id = "stApply";
    apply.addEventListener("click", confirmApply);
    acts.appendChild(cancel);
    acts.appendChild(apply);
    foot.appendChild(acts);
    panel.appendChild(foot);
    els.cancel = cancel;
    els.apply = apply;

    document.body.appendChild(mask);
    document.body.appendChild(panel);
    bindPanelEvents();
  }

  function bindPanelEvents() {
    els.triggers.forEach(function (btn) {
      if (btn._stBound) return;
      btn._stBound = true;
      btn.addEventListener("click", function () {
        if (panelOpen) cancelAndClose();
        else openPanel(btn);
      });
    });
    if (els.mask && !els.mask._stBound) {
      els.mask._stBound = true;
      els.mask.addEventListener("click", cancelAndClose);
    }
    if (els.panel && !els.panel._stBound) {
      els.panel._stBound = true;
      els.panel.addEventListener("keydown", function (e) {
        if (e.key === "Escape") {
          e.preventDefault();
          e.stopPropagation();
          cancelAndClose();
          return;
        }
        if (e.key === "Tab") trapFocus(e);
      });
    }
    if (!document._stEscBound) {
      document._stEscBound = true;
      document.addEventListener("keydown", function (e) {
        if (e.key === "Escape" && panelOpen) {
          e.preventDefault();
          cancelAndClose();
        }
      });
    }
  }

  function trapFocus(e) {
    var items = els.panel.querySelectorAll("button, [href], input, select, textarea, [tabindex]:not([tabindex='-1'])");
    var list = [];
    for (var i = 0; i < items.length; i++) {
      if (!items[i].disabled && items[i].offsetParent !== null) list.push(items[i]);
    }
    if (!list.length) return;
    var first = list[0];
    var last = list[list.length - 1];
    if (e.shiftKey && document.activeElement === first) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && document.activeElement === last) {
      e.preventDefault();
      first.focus();
    }
  }

  function syncCards() {
    if (!els.grid) return;
    var cards = els.grid.querySelectorAll(".st-card");
    for (var i = 0; i < cards.length; i++) {
      var id = cards[i].getAttribute("data-theme");
      cards[i].setAttribute("aria-pressed", id === previewId ? "true" : "false");
    }
  }

  function updateCurrent() {
    var cur = themeById(savedId);
    els.triggers.forEach(function (btn) {
      btn.setAttribute("aria-label", "切换主题（当前：" + cur.name + "）");
      btn.setAttribute("title", "切换主题 · 当前：" + cur.name);
    });
    if (!els.current) return;
    var t = themeById(previewId);
    if (panelOpen && previewId !== savedId) {
      els.current.textContent = "正在预览：" + t.name + "（尚未应用）";
    } else {
      els.current.textContent = "当前主题：" + t.name;
    }
  }

  function previewTheme(id) {
    id = norm(id);
    if (!panelOpen) openPanel();
    previewId = id;
    applyTheme(previewId);
    syncCards();
    updateCurrent();
  }

  function openPanel(fromTrigger) {
    if (!built) buildUi();
    if (!els.panel) return;
    savedId = readStore();
    previewId = savedId;
    applyTheme(savedId);
    syncCards();
    updateCurrent();
    lastFocus = fromTrigger || document.activeElement;
    els.panel.hidden = false;
    els.mask.hidden = false;
    root.classList.add("st-panel-open");
    els.triggers.forEach(function (btn) { btn.setAttribute("aria-expanded", "true"); });
    panelOpen = true;
    window.setTimeout(function () {
      if (!panelOpen) return;
      var target = els.grid.querySelector(".st-card[aria-pressed='true']") || els.closeX || els.panel;
      try { target.focus({ preventScroll: true }); } catch (e) { target.focus(); }
    }, 40);
  }

  function closePanel() {
    if (!els.panel) return;
    els.panel.hidden = true;
    if (els.mask) els.mask.hidden = true;
    root.classList.remove("st-panel-open");
    els.triggers.forEach(function (btn) { btn.setAttribute("aria-expanded", "false"); });
    panelOpen = false;
    if (lastFocus && typeof lastFocus.focus === "function") {
      try { lastFocus.focus({ preventScroll: true }); } catch (e) { /* ignore */ }
    }
    lastFocus = null;
  }

  function cancelAndClose() {
    if (!panelOpen) return;
    previewId = savedId;
    applyTheme(savedId);
    syncCards();
    updateCurrent();
    closePanel();
  }

  function confirmApply() {
    savedId = previewId;
    writeStore(savedId);
    applyTheme(savedId);
    syncCards();
    updateCurrent();
    closePanel();
    try {
      window.dispatchEvent(new CustomEvent("site-theme-change", { detail: { theme: savedId } }));
    } catch (e) { /* ignore */ }
  }

  function init() {
    if (!document.body) return;
    savedId = readStore();
    previewId = savedId;
    applyTheme(savedId);
    buildUi();
    window.addEventListener("scroll", onScroll, { passive: true });
    window.addEventListener("resize", onScroll, { passive: true });
    updateScroll();
    window.requestAnimationFrame(function () {
      root.classList.add("st-ready");
    });
  }

  /* 跨标签页同步 */
  window.addEventListener("storage", function (e) {
    if (e.key !== STORAGE_KEY) return;
    savedId = readStore();
    if (!panelOpen) {
      previewId = savedId;
      applyTheme(savedId);
      syncCards();
      updateCurrent();
    }
  });

  /* 暴露一个只读/可测的小 API，供验收脚本与同源页面脚本使用 */
  window.DIYSiteTheme = {
    storageKey: STORAGE_KEY,
    themes: THEMES.map(function (t) { return { id: t.id, name: t.name, tag: t.tag, colors: t.colors.slice() }; }),
    getSaved: function () { return savedId; },
    getPreview: function () { return previewId; },
    isOpen: function () { return panelOpen; },
    preview: function (id) { previewTheme(id); },
    apply: function (id) {
      id = norm(id);
      savedId = id;
      previewId = id;
      writeStore(id);
      applyTheme(id);
      syncCards();
      updateCurrent();
    },
    open: openPanel,
    close: cancelAndClose
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();