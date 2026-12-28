/* 本地书库异常恢复弹窗：会话失效 / 服务重启 / 站点登录问题 */
(function () {
  "use strict";
  if (window.DiyaiRecovery) return;
  var rawFetch = window.fetch.bind(window);
  var overlay = null, titleEl = null, msgEl = null, detailEl = null, statusEl = null, actionsEl = null;
  var current = null, healthTimer = null, lastFocus = null;
  var serverEpisode = null;

  function ensureStyle() {
    if (document.getElementById("diyaiRecoveryStyle")) return;
    var st = document.createElement("style");
    st.id = "diyaiRecoveryStyle";
    st.textContent = [
      "#diyaiRecoveryOverlay{position:fixed;inset:0;z-index:2147483600;display:flex;align-items:center;justify-content:center;",
      "padding:18px;background:rgba(20,16,10,.52);backdrop-filter:blur(2px);font-family:-apple-system,BlinkMacSystemFont,'Segoe UI','Microsoft YaHei','PingFang SC',sans-serif;color:#211e1a}",
      "#diyaiRecoveryOverlay[hidden]{display:none!important}",
      ".diyai-recovery-card{width:min(470px,100%);max-height:88vh;overflow:auto;box-sizing:border-box;border:1px solid rgba(33,30,26,.14);",
      "border-radius:16px;background:#fffdf8;box-shadow:0 24px 70px rgba(0,0,0,.3);padding:22px 22px 18px}",
      ".diyai-recovery-head{display:flex;align-items:center;gap:12px;margin-bottom:8px}",
      ".diyai-recovery-icon{width:34px;height:34px;border-radius:50%;flex:0 0 auto;display:flex;align-items:center;justify-content:center;",
      "background:#f3e7d2;color:#9a6b24;font-weight:700;font-size:18px;line-height:1}",
      ".diyai-recovery-card h3{margin:0;font-size:17px;line-height:1.35;color:#211e1a}",
      ".diyai-recovery-msg{margin:6px 0 0;font-size:13px;line-height:1.7;color:#4a4238;word-break:break-word}",
      ".diyai-recovery-detail{margin-top:8px;padding:9px 10px;border-radius:9px;background:#f6f0e4;border:1px solid rgba(178,138,69,.28);",
      "font-size:12px;line-height:1.65;color:#6b5a3d;word-break:break-word;display:none}",
      ".diyai-recovery-status{margin-top:10px;font-size:12px;line-height:1.6;color:#7b7265;min-height:19px}",
      ".diyai-recovery-status.ok{color:#4c6b4e}.diyai-recovery-status.err{color:#a34d43}",
      ".diyai-recovery-actions{display:flex;flex-wrap:wrap;gap:8px;justify-content:flex-end;margin-top:14px}",
      ".diyai-recovery-btn{min-width:84px;padding:9px 14px;border-radius:9px;border:1px solid rgba(33,30,26,.2);background:#fffdf8;",
      "color:#3b342b;font-size:13px;font-family:inherit;cursor:pointer;line-height:1.2}",
      ".diyai-recovery-btn:hover{background:#f6efe2}",
      ".diyai-recovery-btn.primary{border-color:#b28a45;background:#b28a45;color:#fff}",
      ".diyai-recovery-btn.primary:hover{background:#9e7838}",
      ".diyai-recovery-btn:disabled{opacity:.55;cursor:default}"
    ].join("");
    document.head.appendChild(st);
  }

  function build() {
    if (overlay) return;
    ensureStyle();
    overlay = document.createElement("div");
    overlay.id = "diyaiRecoveryOverlay";
    overlay.hidden = true;
    overlay.setAttribute("role", "alertdialog");
    overlay.setAttribute("aria-modal", "true");
    overlay.innerHTML =
      '<div class="diyai-recovery-card">' +
        '<div class="diyai-recovery-head"><div class="diyai-recovery-icon" aria-hidden="true">!</div><h3></h3></div>' +
        '<p class="diyai-recovery-msg"></p>' +
        '<div class="diyai-recovery-detail"></div>' +
        '<div class="diyai-recovery-status" aria-live="polite"></div>' +
        '<div class="diyai-recovery-actions"></div>' +
      '</div>';
    document.body.appendChild(overlay);
    titleEl = overlay.querySelector("h3");
    msgEl = overlay.querySelector(".diyai-recovery-msg");
    detailEl = overlay.querySelector(".diyai-recovery-detail");
    statusEl = overlay.querySelector(".diyai-recovery-status");
    actionsEl = overlay.querySelector(".diyai-recovery-actions");
    document.addEventListener("keydown", function (ev) {
      if (ev.key === "Escape" && overlay && !overlay.hidden) hide();
    });
  }

  function clearHealthTimer() {
    if (healthTimer) { clearInterval(healthTimer); healthTimer = null; }
  }

  function setStatus(text, cls) {
    if (!statusEl) return;
    statusEl.textContent = text || "";
    statusEl.className = "diyai-recovery-status" + (cls ? " " + cls : "");
  }

  function setDetail(text) {
    if (!detailEl) return;
    detailEl.textContent = text || "";
    detailEl.style.display = text ? "block" : "none";
  }

  function makeButton(label, primary, onClick) {
    var b = document.createElement("button");
    b.type = "button";
    b.className = "diyai-recovery-btn" + (primary ? " primary" : "");
    b.textContent = label;
    b.addEventListener("click", onClick);
    return b;
  }

  function reloadPage() { try { location.reload(); } catch (e) {} }

  function hide() {
    var wasServer = !!(current && current.kind === "server");
    var recovered = !!(current && current.serverOk);
    clearHealthTimer();
    if (overlay) overlay.hidden = true;
    current = null;
    if (wasServer && serverEpisode && recovered) { serverEpisode = null; }
    try { if (lastFocus && lastFocus.focus) lastFocus.focus(); } catch (e) {}
    lastFocus = null;
  }

  function markServerHealthy() {
    if (!serverEpisode) return;
    if (overlay && !overlay.hidden && current && current.kind === "server") return;
    serverEpisode = null;
  }

  function checkHealth(timeoutMs) {
    var ctrl = null, timer = null;
    try { if (typeof AbortController !== "undefined") { ctrl = new AbortController(); } } catch (e) {}
    var req = { cache: "no-store", credentials: "same-origin" };
    if (ctrl) {
      req.signal = ctrl.signal;
      timer = setTimeout(function () { try { ctrl.abort(); } catch (e) {} }, timeoutMs || 1500);
    }
    return rawFetch("/api/health", req)
      .then(function (r) { return !!(r && r.ok); })
      .catch(function () { return false; })
      .then(function (ok) { if (timer) { clearTimeout(timer); timer = null; } return ok; });
  }

  function startServerWatch() {
    clearHealthTimer();
    var checking = false;
    function tick() {
      if (!current || current.kind !== "server" || !overlay || overlay.hidden) { clearHealthTimer(); return; }
      if (checking) { return; }
      checking = true;
      checkHealth(1500).then(function (ok) {
        checking = false;
        if (!current || current.kind !== "server" || !overlay || overlay.hidden) return;
        if (ok && !current.serverOk) {
          current.serverOk = true;
          if (serverEpisode) serverEpisode.recovered = true;
          clearHealthTimer();
          setStatus("本地书库服务已恢复，点击“刷新页面继续”。", "ok");
          var btn = overlay.querySelector("[data-diyai-server-primary]");
          if (btn) { btn.disabled = false; btn.textContent = "刷新页面继续"; }
        } else if (!ok && !current.serverOk) {
          setStatus("本地书库服务暂无响应，可能正在重启…", "");
        }
      });
    }
    setStatus("正在检查本地书库服务…", "");
    tick();
    healthTimer = setInterval(tick, 1500);
  }

  var DEFAULTS = {
    session: {
      title: "会话已失效，需要重新验证",
      message: "本地书库的安全会话已过期，或服务刚刚重启过。点击“重新验证并继续”会自动重新建立会话并重试刚才的操作；也可以刷新页面后继续。"
    },
    server: {
      title: "本地书库正在重启或连接中断",
      message: "本地书库服务暂时没有响应，可能正在重启，或者还没有启动。服务恢复后点击“刷新页面继续”即可，不会丢失已保存的数据。"
    },
    login: {
      title: "抓取站点需要登录",
      message: "目标站点要求登录，或者已保存的登录凭证已经失效。请打开登录网页完成登录，再把 Cookie / Token 填回本地书库后继续。"
    }
  };

  function show(kind, opts) {
    opts = opts || {};
    if (kind === "server") {
      if (overlay && !overlay.hidden && current && current.kind === "server") return;
      if (opts.force === true) {
        serverEpisode = { active: true, recovered: false, probing: false };
        render("server", opts);
        return;
      }
      if (serverEpisode) {
        if (serverEpisode.probing) return;
        if (!serverEpisode.recovered) return;
        serverEpisode = null;
      }
      var episode = { active: true, recovered: false, probing: true };
      serverEpisode = episode;
      checkHealth(1500).then(function (ok) {
        if (serverEpisode !== episode) return;
        if (ok) { serverEpisode = null; return; }
        episode.probing = false;
        render("server", opts);
      });
      return;
    }
    render(kind, opts);
  }

  function render(kind, opts) {
    build();
    clearHealthTimer();
    lastFocus = document.activeElement;
    current = { kind: kind, opts: opts, serverOk: false };
    var cfg = DEFAULTS[kind] || DEFAULTS.session;
    titleEl.textContent = opts.title || cfg.title;
    msgEl.textContent = opts.message || cfg.message;
    setDetail(opts.detail || "");
    setStatus("", "");
    actionsEl.innerHTML = "";

    if (kind === "server") {
      var reconnect = makeButton("重新连接", true, function () {
        if (!current) return;
        if (current.serverOk) { reloadPage(); return; }
        reconnect.disabled = true;
        reconnect.textContent = "正在连接…";
        setStatus("正在检查本地书库服务…", "");
        checkHealth(1500).then(function (ok) {
          if (!current || current.kind !== "server") return;
          if (ok) {
            current.serverOk = true;
            if (serverEpisode) serverEpisode.recovered = true;
            clearHealthTimer();
            setStatus("本地书库服务已恢复，正在刷新页面…", "ok");
            setTimeout(reloadPage, 350);
          } else {
            reconnect.disabled = false;
            reconnect.textContent = "重新连接";
            setStatus("仍然连接不上，服务恢复后会自动提示；也可以稍后刷新页面。", "err");
          }
        });
      });
      reconnect.setAttribute("data-diyai-server-primary", "1");
      actionsEl.appendChild(reconnect);
      actionsEl.appendChild(makeButton("刷新页面", false, reloadPage));
      actionsEl.appendChild(makeButton("关闭", false, hide));
      startServerWatch();
    } else if (kind === "session") {
      var retryBtn = makeButton("重新验证并继续", true, function () {
        retryBtn.disabled = true;
        retryBtn.textContent = "正在重新验证…";
        setStatus("正在重新建立会话…", "");
        Promise.resolve().then(function () {
          if (typeof opts.onRetry === "function") return opts.onRetry();
          return true;
        }).then(function () {
          setStatus("验证成功，正在刷新页面…", "ok");
          setTimeout(reloadPage, 400);
        }).catch(function (err) {
          retryBtn.disabled = false;
          retryBtn.textContent = "重新验证并继续";
          var why = (err && err.message) ? err.message : "请刷新页面后再试";
          setStatus("重新验证失败：" + why, "err");
        });
      });
      actionsEl.appendChild(retryBtn);
      actionsEl.appendChild(makeButton("刷新页面", false, reloadPage));
      actionsEl.appendChild(makeButton("关闭", false, hide));
    } else if (kind === "login") {
      var loginUrl = String(opts.loginUrl || "").trim();
      if (loginUrl) {
        actionsEl.appendChild(makeButton("打开登录网页", true, function () {
          try {
            var abs = new URL(loginUrl, location.href);
            if (abs.protocol !== "http:" && abs.protocol !== "https:") {
              setStatus("登录地址不是有效的网页地址。", "err");
              return;
            }
            window.open(abs.href, "_blank", "noopener,noreferrer");
            setStatus("已尝试在新窗口打开登录网页；如果没弹出，可复制地址到浏览器打开：" + abs.href, "");
          } catch (e) {
            setStatus("登录地址无效：" + loginUrl, "err");
          }
        }));
      }
      if (typeof opts.onFillAuth === "function") {
        actionsEl.appendChild(makeButton("填写登录凭证", false, function () {
          hide();
          try { opts.onFillAuth(); } catch (e) {}
        }));
      }
      actionsEl.appendChild(makeButton("刷新页面", false, reloadPage));
      actionsEl.appendChild(makeButton("关闭", false, hide));
    } else {
      actionsEl.appendChild(makeButton("刷新页面", true, reloadPage));
      actionsEl.appendChild(makeButton("关闭", false, hide));
    }

    overlay.hidden = false;
    var focusBtn = actionsEl.querySelector(".primary");
    try { if (focusBtn) focusBtn.focus(); } catch (e) {}
  }

  window.DiyaiRecovery = {
    show: show,
    hide: hide,
    markServerHealthy: markServerHealthy,
    isOpen: function () { return !!(overlay && !overlay.hidden); }
  };
})();