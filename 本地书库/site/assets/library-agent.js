/* 本地书库内部助手前端（原生对话 + 草稿预览；无状态沉淀）。
 * - 不覆盖 window.fetch；内部 apiFetch 维护 CSRF 令牌与一次 401/403 重试。
 * - 只调用 /api/agent/status、/api/agent/chat、/api/agent/draft 与 /api/hub/models。
 * - 草稿只预览、只载入制作器表单，不自动写库；最终保存/套用由用户显式点击。
 * 暴露：window.DIYLibraryAgent = { init, open, close, apiFetch, getState }
 */
(function (global) {
  "use strict";
  if (global.DIYLibraryAgent && typeof global.DIYLibraryAgent.init === "function") { return; }

  var AGENT_DRAFT_KEY = "diyai.creator.agentDraft.v1";
  var CREATOR_DRAFT_KEY = "diyai.creator.draft.v1";
  var SESSION_URL = "/api/admin/session";
  var SCOPE_TEXT = "书库内部助手：只基于本地书库内的角色卡、世界书与书库概览回答；不读写书库外文件、不执行命令、不访问其它网络。改卡/保存/套用由你确认后自行操作。";

  var state = {
    opened: false,
    sending: false,
    model: "",
    models: [],
    status: null,
    messages: [],
    draft: null,
    initialized: false
  };
  var els = {};
  var csrf = "";
  var sessionPromise = null;
  var FAB_POS_KEY = "diyai.libraryAgent.fabPos.v1";
  var fabPos = null;
  var fabSuppressClick = false;

  function safeText(v) { return v == null ? "" : String(v); }
  function truncate(s, n) {
    s = safeText(s);
    if (s.length <= n) return s;
    return s.slice(0, Math.max(0, n - 1)) + "…";
  }
  function h(tag, className, text) {
    var el = document.createElement(tag);
    if (className) el.className = className;
    if (text != null) el.textContent = String(text);
    return el;
  }

  /* ---------------- 悬浮入口拖动 ---------------- */

  function clampFabPosition(left, top) {
    var fab = els.fab;
    if (!fab) return { left: 0, top: 0 };
    var rect = fab.getBoundingClientRect();
    var vw = global.innerWidth || document.documentElement.clientWidth || 0;
    var vh = global.innerHeight || document.documentElement.clientHeight || 0;
    var margin = 6;
    var maxLeft = Math.max(margin, vw - rect.width - margin);
    var maxTop = Math.max(margin, vh - rect.height - margin);
    return {
      left: Math.round(Math.min(Math.max(left, margin), maxLeft)),
      top: Math.round(Math.min(Math.max(top, margin), maxTop))
    };
  }

  function applyFabPosition(left, top, persist) {
    if (!els.fab) return;
    var pos = clampFabPosition(left, top);
    els.fab.style.left = pos.left + "px";
    els.fab.style.top = pos.top + "px";
    els.fab.style.right = "auto";
    els.fab.style.bottom = "auto";
    fabPos = pos;
    if (persist) {
      try { localStorage.setItem(FAB_POS_KEY, JSON.stringify(fabPos)); } catch (e) {}
    }
  }

  function restoreFabPosition() {
    var saved = null;
    try { saved = JSON.parse(localStorage.getItem(FAB_POS_KEY) || "null"); } catch (e) { saved = null; }
    if (saved && typeof saved.left === "number" && typeof saved.top === "number" &&
        isFinite(saved.left) && isFinite(saved.top)) {
      applyFabPosition(saved.left, saved.top, false);
    }
  }

  function setupFabDrag() {
    var fab = els.fab;
    if (!fab) return;
    var active = false, moved = false, pointerId = null;
    var startX = 0, startY = 0, originLeft = 0, originTop = 0;

    function onDown(e) {
      if (e.pointerType === "mouse" && e.button !== 0) return;
      active = true;
      moved = false;
      pointerId = e.pointerId;
      var rect = fab.getBoundingClientRect();
      startX = e.clientX;
      startY = e.clientY;
      originLeft = rect.left;
      originTop = rect.top;
      try { fab.setPointerCapture(pointerId); } catch (err) {}
      fab.classList.add("la-fab-dragging");
    }

    function onMove(e) {
      if (!active || e.pointerId !== pointerId) return;
      var dx = e.clientX - startX;
      var dy = e.clientY - startY;
      if (!moved && Math.abs(dx) < 4 && Math.abs(dy) < 4) return;
      moved = true;
      if (e.cancelable) e.preventDefault();
      applyFabPosition(originLeft + dx, originTop + dy, false);
    }

    function onUp(e) {
      if (!active || (e.pointerId != null && e.pointerId !== pointerId)) return;
      active = false;
      try {
        if (fab.releasePointerCapture && fab.hasPointerCapture && fab.hasPointerCapture(pointerId)) {
          fab.releasePointerCapture(pointerId);
        }
      } catch (err) {}
      fab.classList.remove("la-fab-dragging");
      pointerId = null;
      if (moved) {
        fabSuppressClick = true;
        if (fabPos) {
          try { localStorage.setItem(FAB_POS_KEY, JSON.stringify(fabPos)); } catch (err) {}
        }
        setTimeout(function () { fabSuppressClick = false; }, 350);
      }
    }

    fab.addEventListener("pointerdown", onDown);
    fab.addEventListener("pointermove", onMove);
    fab.addEventListener("pointerup", onUp);
    fab.addEventListener("pointercancel", onUp);
  }

  function clampFabOnResize() {
    if (!fabPos || !els.fab) return;
    var rect = els.fab.getBoundingClientRect();
    applyFabPosition(rect.left, rect.top, true);
  }

  /* ---------------- CSRF 会话与请求 ---------------- */

  function ensureSession(force) {
    if (!force && global.__DIYAI_CSRF__) {
      csrf = global.__DIYAI_CSRF__;
      return Promise.resolve({ ok: true, csrf: csrf });
    }
    if (!force && !sessionPromise) {
      // 页面自身（index/creator/admin 顶部脚本）会先取一次会话并挂 window.__DIYAI_CSRF__。
      // 优先等待复用它，避免并发新建多个会话导致 cookie 与页面 fetch 包装器令牌错配。
      sessionPromise = new Promise(function (resolve) {
        var tries = 0;
        (function poll() {
          if (global.__DIYAI_CSRF__) {
            csrf = global.__DIYAI_CSRF__;
            resolve({ ok: true, csrf: csrf });
            return;
          }
          if (tries++ < 25) { setTimeout(poll, 100); return; }
          fetchSession(true).then(resolve);
        })();
      });
      return sessionPromise;
    }
    return fetchSession(force || !sessionPromise);
  }

  function fetchSession(force) {
    if (!force && sessionPromise) return sessionPromise;
    sessionPromise = fetch(SESSION_URL, { cache: "no-store", credentials: "same-origin" })
      .then(function (r) { return r.json(); })
      .then(function (j) {
        if (j && j.ok) {
          csrf = j.csrf || "";
          global.__DIYAI_CSRF__ = csrf;
        }
        return j;
      })
      .catch(function () { return null; });
    return sessionPromise;
  }

  function apiFetch(path, opts) {
    opts = opts || {};
    var method = String(opts.method || "GET").toUpperCase();
    var isWrite = method !== "GET" && method !== "HEAD";
    var bodyText = opts.body !== undefined && typeof opts.body !== "string"
      ? JSON.stringify(opts.body) : opts.body;
    var retried = false;

    function run() {
      var headers = { "Accept": "application/json" };
      if (bodyText !== undefined) headers["Content-Type"] = "application/json";
      if (isWrite && csrf) headers["X-CSRF-Token"] = csrf;
      return fetch(path, {
        method: method,
        credentials: "same-origin",
        cache: "no-store",
        headers: headers,
        body: bodyText
      }).then(function (r) {
        var status = r.status;
        if (isWrite && (status === 401 || status === 403) && !retried) {
          retried = true;
          return ensureSession(true).then(run);
        }
        return r.text().then(function (txt) {
          var data = null;
          try { data = txt ? JSON.parse(txt) : null; } catch (e) { data = null; }
          return { ok: status >= 200 && status < 300, status: status, data: data, raw: txt };
        });
      });
    }

    var ready = isWrite ? ensureSession(false) : Promise.resolve();
    return ready.then(run).catch(function (e) {
      return { ok: false, status: 0, data: null, error: (e && e.message) || "网络请求失败" };
    });
  }

  /* ---------------- 数据加载 ---------------- */

  function loadModels() {
    return apiFetch("/api/hub/models", {}).then(function (res) {
      var models = [];
      if (res.ok && res.data && res.data.ok) {
        (res.data.groups || []).forEach(function (g) {
          if (g && (g.kind === "chat" || g.groupKind === "chat")) {
            (g.items || []).forEach(function (it) {
              if (it && it.id != null) models.push({ id: String(it.id), name: it.name || String(it.id) });
            });
          }
        });
        (res.data.models || []).forEach(function (it) {
          if (it && it.id != null && (it.kind == null || it.kind === "chat")) {
            models.push({ id: String(it.id), name: it.name || String(it.id) });
          }
        });
      }
      var seen = {};
      models = models.filter(function (m) {
        if (seen[m.id]) return false;
        seen[m.id] = true;
        return true;
      });
      state.models = models;
      if (state.model && !models.some(function (m) { return m.id === state.model; })) state.model = "";
      if (state.status && state.status.defaultModel && !state.model) {
        if (models.some(function (m) { return m.id === state.status.defaultModel; })) {
          state.model = state.status.defaultModel;
        }
      }
      if (!state.model && models.length) state.model = models[0].id;
      renderModelSelect();
      return models;
    });
  }

  function loadStatus() {
    return apiFetch("/api/agent/status", {}).then(function (res) {
      if (res.ok && res.data && res.data.ok) {
        state.status = res.data;
      } else {
        state.status = state.status || {
          hub: { available: false, error: (res.data && res.data.error) || "状态获取失败" }
        };
      }
      if (state.status && state.status.defaultModel && !state.model) {
        state.model = state.status.defaultModel;
        if (state.models.length) renderModelSelect();
      }
      renderStatus();
      return state.status;
    });
  }

  function refreshAll() {
    return Promise.all([loadStatus(), loadModels()]);
  }

  /* ---------------- 草稿读取（兼容现有制作器） ---------------- */

  function currentDraftSnapshot() {
    try {
      var cp = global.__creator;
      if (cp) {
        if (typeof cp.getAgentDraft === "function") return cp.getAgentDraft() || null;
        if (typeof cp.getDraft === "function") return cp.getDraft() || null;
        if (typeof cp.getState === "function") return cp.getState() || null;
      }
      var raw = localStorage.getItem(CREATOR_DRAFT_KEY);
      if (raw) return JSON.parse(raw);
    } catch (e) { return null; }
    return null;
  }

  function compactDraftForRequest(d) {
    if (!d) return null;
    function cut(v, n) { return v == null ? "" : safeText(v).slice(0, n); }
    var wb = Array.isArray(d.worldbook) ? d.worldbook.slice(0, 20).map(function (e) {
      e = e || {};
      return {
        title: cut(e.title, 120),
        keys: Array.isArray(e.keys) ? e.keys.slice(0, 10).map(function (k) { return cut(k, 40); }) : cut(e.keys, 200),
        content: cut(e.content, 500),
        enabled: e.enabled !== false
      };
    }) : [];
    var alts = Array.isArray(d.alternateGreetings) ? d.alternateGreetings.slice(0, 5).map(function (x) { return cut(x, 600); }) : [];
    var tags = Array.isArray(d.tags) ? d.tags.slice(0, 20).map(function (x) { return cut(x, 40); }) : [];
    var out = {
      name: cut(d.name, 120), author: cut(d.author, 60), summary: cut(d.summary, 500), tags: tags,
      prompt: cut(draftField(d, "prompt"), 2000), personality: cut(draftField(d, "personality"), 500),
      scenario: cut(draftField(d, "scenario"), 500), systemPrompt: cut(draftField(d, "systemPrompt"), 800),
      opening: cut(draftField(d, "opening"), 1000), alternateGreetings: alts,
      postHistoryInstructions: cut(draftField(d, "postHistoryInstructions"), 500), worldbook: wb
    };
    if (!out.name && !out.summary && !out.prompt && !out.opening && !out.tags.length && !out.worldbook.length) {
      return null;
    }
    return out;
  }

  function getCurrentDraftForRequest() {
    var onCreator = /(^|\/)creator\.html(\?|$)/.test(global.location.pathname);
    if (!onCreator && !global.__creator) return null;
    return compactDraftForRequest(currentDraftSnapshot());
  }

  function draftField(d, key) {
    if (!d) return "";
    if (d[key] != null) return d[key];
    if (d.character && d.character[key] != null) return d.character[key];
    return "";
  }

  function summarizeDraft(d) {
    var lines = [];
    lines.push("名称：" + (safeText(d.name) || "未命名"));
    if (d.author) lines.push("作者：" + safeText(d.author));
    if (d.summary) lines.push("简介：" + truncate(d.summary, 100));
    var tags = Array.isArray(d.tags) ? d.tags : [];
    if (tags.length) lines.push("标签：" + tags.join("、"));
    var opening = draftField(d, "opening");
    if (opening) lines.push("开场白：" + truncate(opening, 80));
    var wb = Array.isArray(d.worldbook) ? d.worldbook.length : 0;
    var alt = Array.isArray(d.alternateGreetings) ? d.alternateGreetings.length : 0;
    lines.push("世界书条目：" + wb + "；备用开场白：" + alt + " 条");
    var prompt = draftField(d, "prompt");
    if (prompt) lines.push("设定：" + truncate(prompt, 120));
    return lines.join("\n");
  }

  /* ---------------- DOM ---------------- */

  function buildDOM() {
    if (document.getElementById("la-drawer")) return;
    var fab = document.createElement("button");
    fab.id = "la-fab";
    fab.className = "la-fab";
    fab.setAttribute("aria-label", "打开书库内部助手");
    fab.title = "书库内部助手";
    var dot = h("span", "la-fab-dot");
    dot.id = "la-fab-dot";
    var fabLabel = h("span", "la-fab-label", "书库助手");
    fab.appendChild(dot);
    fab.appendChild(fabLabel);

    var drawer = h("div", "la-drawer hidden");
    drawer.id = "la-drawer";
    drawer.setAttribute("role", "dialog");
    drawer.setAttribute("aria-label", "书库内部助手");
    drawer.setAttribute("aria-hidden", "true");

    var mask = h("div", "la-mask");
    mask.id = "la-mask";

    var panel = h("aside", "la-panel");

    var header = h("div", "la-header");
    var title = h("div", "la-title", "书库内部助手");
    var closeBtn = h("button", "la-close", "关闭");
    closeBtn.id = "la-close";
    closeBtn.setAttribute("aria-label", "关闭书库内部助手");
    closeBtn.title = "关闭";
    header.appendChild(title);
    header.appendChild(closeBtn);

    var statusBar = h("div", "la-statusbar");
    var status = h("div", "la-status", "正在初始化…");
    status.id = "la-status";
    var modelSel = document.createElement("select");
    modelSel.id = "la-model";
    modelSel.className = "la-model";
    modelSel.setAttribute("aria-label", "对话模型");
    var refreshBtn = h("button", "la-refresh", "刷新");
    refreshBtn.id = "la-refresh";
    refreshBtn.setAttribute("aria-label", "刷新书库状态");
    refreshBtn.title = "刷新书库状态";
    statusBar.appendChild(status);
    statusBar.appendChild(modelSel);
    statusBar.appendChild(refreshBtn);

    var scope = h("div", "la-status", SCOPE_TEXT);
    scope.id = "la-scope";
    scope.style.padding = "8px 14px";
    scope.style.lineHeight = "1.5";

    var chatPane = h("div", "la-pane la-pane-chat active");
    chatPane.id = "la-pane-chat";

    var actions = h("div", "la-actions");
    var actOv = h("button", "la-act", "书库概览");
    actOv.id = "la-act-overview";
    actOv.setAttribute("aria-label", "查看书库概览");
    var actDraft = h("button", "la-act", "生成新卡草稿");
    actDraft.id = "la-act-draft";
    actDraft.setAttribute("aria-label", "生成角色卡草稿");
    var actInspect = h("button", "la-act", "检查当前草稿");
    actInspect.id = "la-act-inspect";
    actInspect.setAttribute("aria-label", "检查当前草稿");
    actions.appendChild(actOv);
    actions.appendChild(actDraft);
    actions.appendChild(actInspect);

    var draftCard = h("div", "la-draft hidden");
    draftCard.id = "la-draft";

    var messages = h("div", "la-messages");
    messages.id = "la-messages";
    messages.appendChild(h("div", "la-empty", "你好，我是书库内部助手。可以让我概览书库、按书库内容生成新卡草稿或检查当前草稿；所有保存/套用都由你确认后自行操作。"));

    var inputRow = h("div", "la-input-row");
    var input = document.createElement("textarea");
    input.id = "la-input";
    input.className = "la-input";
    input.rows = 2;
    input.placeholder = "输入消息，Enter 发送，Shift+Enter 换行…";
    input.setAttribute("aria-label", "消息输入框");
    var send = h("button", "la-send", "发送");
    send.id = "la-send";
    send.setAttribute("aria-label", "发送消息");
    inputRow.appendChild(input);
    inputRow.appendChild(send);

    chatPane.appendChild(actions);
    chatPane.appendChild(draftCard);
    chatPane.appendChild(messages);
    chatPane.appendChild(inputRow);

    var toast = h("div", "la-toast");
    toast.id = "la-toast";
    toast.setAttribute("role", "status");

    panel.appendChild(header);
    panel.appendChild(statusBar);
    panel.appendChild(scope);
    panel.appendChild(chatPane);
    panel.appendChild(toast);

    drawer.appendChild(mask);
    drawer.appendChild(panel);
    document.body.appendChild(drawer);
    document.body.appendChild(fab);

    els = {
      fab: fab, drawer: drawer, mask: mask, panel: panel, close: closeBtn,
      status: status, model: modelSel, refresh: refreshBtn, scope: scope,
      actions: actions, draft: draftCard, messages: messages,
      input: input, send: send, toast: toast
    };
  }

  /* ---------------- 渲染 ---------------- */

  function renderStatus() {
    var s = state.status;
    if (!s) { els.status.textContent = "状态获取中…"; return; }
    var hub = s.hub || {};
    var hubText = hub.available ? "模型可用" : "模型降级";
    var cards = "书库角色卡 " + (s.totalCards != null ? s.totalCards : 0) + " 张";
    var books = "世界书 " + (s.worldbookCount != null ? s.worldbookCount : 0) + " 本";
    els.status.textContent = hubText + " · " + cards + " · " + books;
    els.status.classList.toggle("la-status-off", !hub.available);
    var dot = document.getElementById("la-fab-dot");
    if (dot) dot.classList.toggle("la-dot-off", !hub.available);
    if (els.scope) els.scope.textContent = safeText(s.scopeNote) || SCOPE_TEXT;
  }

  function renderModelSelect() {
    var sel = els.model;
    if (!sel) return;
    sel.textContent = "";
    if (!state.models.length) {
      var empty = document.createElement("option");
      empty.value = "";
      empty.textContent = "未发现可用模型";
      sel.appendChild(empty);
      sel.disabled = true;
      return;
    }
    sel.disabled = false;
    if (!state.model) state.model = state.models[0].id;
    state.models.forEach(function (m) {
      var op = document.createElement("option");
      op.value = m.id;
      op.textContent = m.name || m.id;
      sel.appendChild(op);
    });
    sel.value = state.model;
  }

  function addMessage(role, content, extra) {
    var box = els.messages;
    var old = box.querySelector(".la-empty");
    if (old) old.remove();
    var bubble = h("div", "la-msg la-msg-" + role);
    bubble.appendChild(h("div", "la-msg-who", role === "user" ? "你" : role === "error" ? "提示" : "助手"));
    bubble.appendChild(h("div", "la-msg-body", safeText(content)));
    if (extra && extra.relatedCards && extra.relatedCards.length) {
      var rel = h("div", "la-related");
      extra.relatedCards.forEach(function (c) {
        var label = safeText(c.name);
        if (c.tags && c.tags.length) label += "（" + c.tags.join("、") + "）";
        rel.appendChild(h("span", "la-related-chip", label));
      });
      bubble.appendChild(rel);
    }
    if (extra && extra.degraded) {
      bubble.appendChild(h("div", "la-degraded", "降级模式：当前使用书库离线概览或离线占位草稿。"));
    }
    box.appendChild(bubble);
    box.scrollTop = box.scrollHeight;
  }

  function renderDraft() {
    var d = state.draft;
    var card = els.draft;
    card.textContent = "";
    if (!d) { card.classList.add("hidden"); return; }
    card.classList.remove("hidden");

    var head = h("div", "la-draft-head");
    head.appendChild(h("div", "la-draft-name", safeText(d.name) || "未命名草稿"));
    head.appendChild(h("span", "la-badge", d.source === "offline" ? "离线模板" : "模型生成"));

    var summaryRow = h("div", "la-draft-row", "简介：" + truncate(d.summary, 80));
    var tags = Array.isArray(d.tags) ? d.tags : [];
    var tagsRow = h("div", "la-draft-row", "标签：" + (tags.length ? tags.join("、") : "无"));
    var alt = Array.isArray(d.alternateGreetings) ? d.alternateGreetings.length : 0;
    var wb = Array.isArray(d.worldbook) ? d.worldbook.length : 0;
    var opening = draftField(d, "opening");
    var meta = h("div", "la-draft-row", "开场白 " + (opening ? "有" : "无") + " · 备用开场白 " + alt + " 条 · 世界书 " + wb + " 条");
    var prompt = draftField(d, "prompt") || draftField(d, "personality");
    var promptRow = h("div", "la-draft-row la-draft-prompt", "设定摘要：" + truncate(prompt, 120));

    var apply = h("button", "la-draft-apply", "载入制作器（需自行保存）");
    apply.id = "la-draft-apply";
    apply.setAttribute("aria-label", "将草稿载入制作器表单");
    apply.title = "只载入制作器表单，不会自动保存或修改书库";
    apply.addEventListener("click", applyDraft);

    card.appendChild(head);
    card.appendChild(summaryRow);
    card.appendChild(tagsRow);
    card.appendChild(meta);
    card.appendChild(promptRow);
    card.appendChild(apply);
  }

  function setSending(v) {
    state.sending = v;
    els.send.disabled = v;
    els.input.disabled = v;
    els.send.textContent = v ? "…" : "发送";
  }

  function showToast(msg) {
    var t = els.toast;
    t.textContent = safeText(msg);
    t.classList.add("show");
    clearTimeout(t._timer);
    t._timer = setTimeout(function () { t.classList.remove("show"); }, 2600);
  }

  /* ---------------- 行为 ---------------- */

  function sendChat(text) {
    text = safeText(text).trim();
    if (state.sending || !text) return;
    state.messages.push({ role: "user", content: text });
    addMessage("user", text);
    els.input.value = "";
    setSending(true);

    var history = state.messages.slice(-20).map(function (m) {
      return { role: m.role === "assistant" ? "assistant" : "user", content: m.content };
    });
    apiFetch("/api/agent/chat", {
      method: "POST",
      body: {
        model: state.model || "",
        messages: history,
        currentDraft: getCurrentDraftForRequest()
      }
    }).then(function (res) {
      setSending(false);
      if (!res.ok || !res.data || !res.data.ok) {
        addMessage("error", "请求失败：" + ((res.data && res.data.error) || res.error || "对话请求失败，请稍后再试"));
        return;
      }
      var d = res.data;
      var reply = safeText(d.reply) || "（无回复内容）";
      state.messages.push({ role: "assistant", content: reply });
      addMessage("assistant", reply, { relatedCards: d.relatedCards, degraded: d.degraded });
      if (d.overview && state.status) {
        state.status.totalCards = d.overview.totalCards;
        state.status.worldbookCount = d.overview.worldbookCount;
        renderStatus();
      }
      if (d.draft) { state.draft = d.draft; renderDraft(); }
    });
  }

  function runOverview() {
    sendChat("请概览当前本地书库：有多少角色卡和世界书、常见标签，以及与这些主题相关的角色卡。");
  }

  function runDraft() {
    if (state.sending) return;
    var idea = safeText(els.input.value).trim() || "按当前书库的常见风格生成一张新的中文角色卡草稿";
    setSending(true);
    apiFetch("/api/agent/draft", {
      method: "POST",
      body: {
        model: state.model || "",
        idea: idea,
        requirements: "",
        currentDraft: getCurrentDraftForRequest()
      }
    }).then(function (res) {
      setSending(false);
      if (!res.ok || !res.data || !res.data.ok) {
        showToast("草稿生成失败：" + ((res.data && res.data.error) || res.error || "网络或服务异常"));
        return;
      }
      var d = res.data;
      if (d.draft) { state.draft = d.draft; renderDraft(); }
      var note = safeText(d.reply) || "已生成新卡草稿，可在下方预览并载入制作器。";
      state.messages.push({ role: "assistant", content: note });
      addMessage("assistant", note);
      if (d.degraded) showToast("降级模式：草稿来自离线占位模板");
    });
  }

  function runInspect() {
    var draft = currentDraftSnapshot();
    if (!draft) {
      addMessage("assistant", "当前没有可检查的草稿：制作器中尚未填写内容，或不在制作器页面。");
      return;
    }
    sendChat("请检查当前草稿（仅根据我贴出的书库内草稿摘要给出建议，不要自动修改或保存）：\n" + summarizeDraft(draft));
  }

  function applyDraft() {
    var draft = state.draft;
    if (!draft) return;
    var cp = global.__creator;
    if (cp && typeof cp.applyAgentDraft === "function") {
      var confirmed = false;
      try { confirmed = global.confirm("将用草稿载入当前制作器表单（不会自动保存到书库），是否继续？"); } catch (e) { confirmed = false; }
      if (!confirmed) return;
      try {
        var r = cp.applyAgentDraft(draft);
        if (r === false) { showToast("草稿载入失败：制作器未接受该草稿"); return; }
        showToast("草稿已载入制作器表单；请核对后自行点击保存");
      } catch (e) {
        showToast("草稿载入出错：" + (e && e.message ? e.message : "未知错误"));
      }
      return;
    }
    try {
      var rawStore = JSON.stringify({ draft: draft, savedAt: Date.now() });
      if (rawStore.length > 900000) {
        showToast("草稿过大（超过约 900KB），请精简后再载入制作器");
        return;
      }
      localStorage.setItem(AGENT_DRAFT_KEY, rawStore);
    } catch (e) {
      try { localStorage.removeItem(AGENT_DRAFT_KEY); } catch (e2) {}
      showToast("草稿暂存失败：本地存储不可用");
      return;
    }
    global.location.href = "creator.html?agentDraft=1";
  }

  function open() {
    if (!els.drawer) buildDOM();
    state.opened = true;
    els.drawer.classList.remove("hidden");
    els.drawer.setAttribute("aria-hidden", "false");
    if (!state.initialized) {
      state.initialized = true;
      refreshAll();
    }
    setTimeout(function () { try { els.input.focus(); } catch (e) {} }, 30);
  }

  function close() {
    if (!els.drawer) return;
    state.opened = false;
    els.drawer.classList.add("hidden");
    els.drawer.setAttribute("aria-hidden", "true");
  }

  function bindEvents() {
    els.fab.addEventListener("click", function (ev) {
      if (fabSuppressClick) {
        fabSuppressClick = false;
        ev.preventDefault();
        ev.stopPropagation();
        return;
      }
      state.opened ? close() : open();
    });
    setupFabDrag();
    restoreFabPosition();
    var resizeTimer = 0;
    global.addEventListener("resize", function () {
      clearTimeout(resizeTimer);
      resizeTimer = setTimeout(clampFabOnResize, 80);
    });
    els.close.addEventListener("click", close);
    els.mask.addEventListener("click", close);
    els.refresh.addEventListener("click", function () { refreshAll(); showToast("已刷新书库状态"); });
    els.model.addEventListener("change", function () { state.model = els.model.value || ""; });
    document.getElementById("la-act-overview").addEventListener("click", runOverview);
    document.getElementById("la-act-draft").addEventListener("click", runDraft);
    document.getElementById("la-act-inspect").addEventListener("click", runInspect);
    els.send.addEventListener("click", function () { sendChat(els.input.value); });
    els.input.addEventListener("keydown", function (e) {
      if (e.key === "Enter" && !e.shiftKey) {
        e.preventDefault();
        sendChat(els.input.value);
      }
    });
    document.addEventListener("keydown", function (e) {
      if (e.key === "Escape" && state.opened) close();
    });
  }

  function init() {
    if (state.initialized && els.fab) return;
    buildDOM();
    bindEvents();
    state.initialized = true;
    refreshAll();
  }

  global.DIYLibraryAgent = {
    init: init, open: open, close: close, apiFetch: apiFetch,
    getState: function () {
      return {
        opened: state.opened, sending: state.sending, model: state.model,
        models: state.models.slice(), status: state.status,
        draft: state.draft, initialized: state.initialized
      };
    }
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})(window);