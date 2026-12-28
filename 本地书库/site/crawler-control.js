/* 下载进度页的爬虫控制条（电脑版 / 手机版共用） */
(function () {
  "use strict";

  var FALLBACK_STAGES = [
    { key: "apps-index", label: "探索页全部入口" },
    { key: "sections", label: "分区" },
    { key: "authors", label: "作者榜" },
    { key: "apps-details", label: "角色卡详情" },
    { key: "apps-covers", label: "角色卡封面" },
    { key: "books-index", label: "小说全部入口" },
    { key: "books-details", label: "小说详情" },
    { key: "books-covers", label: "小说封面" },
    { key: "books-chapters", label: "小说章节" },
    { key: "movies-index", label: "影视全部入口" },
    { key: "movies-details", label: "影视详情" },
    { key: "movies-covers", label: "影视封面" },
    { key: "shorts-index", label: "短视频全部入口" },
    { key: "shorts-details", label: "短视频详情" },
    { key: "shorts-covers", label: "短视频封面" },
    { key: "cards-index", label: "站外角色卡入口" },
    { key: "cards-details", label: "站外角色卡详情" },
    { key: "cards-covers", label: "站外角色卡封面" },
    { key: "ranking-plan", label: "榜单计划" },
    { key: "build-index", label: "重建索引" }
  ];

  var STAGE_GROUPS = [
    { title: "角色卡", keys: ["apps-index", "sections", "authors", "apps-details", "apps-covers"] },
    { title: "小说", keys: ["books-index", "books-details", "books-covers", "books-chapters"] },
    { title: "影视", keys: ["movies-index", "movies-details", "movies-covers"] },
    { title: "短视频", keys: ["shorts-index", "shorts-details", "shorts-covers"] },
    { title: "站外角色卡", keys: ["cards-index", "cards-details", "cards-covers"] },
    { title: "榜单与索引", keys: ["ranking-plan", "build-index"] }
  ];

  var RANGE_GROUPS = [
    { key: "cards", label: "角色卡", keys: ["apps-index", "sections", "authors", "apps-details", "apps-covers", "cards-index", "cards-details", "cards-covers"] },
    { key: "books", label: "小说", keys: ["books-index", "books-details", "books-covers", "books-chapters"] },
    { key: "movies", label: "影视", keys: ["movies-index", "movies-details", "movies-covers"] },
    { key: "shorts", label: "短视频", keys: ["shorts-index", "shorts-details", "shorts-covers"] }
  ];

  function q(prefix, suffix) {
    return document.getElementById(prefix + suffix);
  }

  function esc(v) {
    return String(v == null ? "" : v).replace(/[&<>"']/g, function (c) {
      return ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c];
    });
  }

  function fmtClock(ts) {
    if (!ts) return "—";
    var d = new Date(Number(ts) * 1000);
    if (isNaN(d)) return "—";
    return d.toLocaleString("zh-CN", { hour12: false });
  }

  function stateText(c) {
    var st = (c && c.state) || {};
    var cfg = (c && c.config) || {};
    if (c && c.running) return "运行中";
    if (!cfg.enabled) return "已关闭";
    if (st.status === "done") return "已完成";
    if (st.status === "error") return "出错";
    if (st.status === "stopped") return "已停止";
    return "未运行";
  }

  function stateClass(c) {
    if (c && c.running) return "running";
    if (c && c.state && c.state.status === "error") return "error";
    if (c && c.config && !c.config.enabled) return "off";
    return "stopped";
  }

  function request(url, opt) {
    return fetch(url, Object.assign({ cache: "no-store" }, opt || {})).then(function (r) {
      return r.json().then(function (data) {
        var msg = (data && data.error) || ("HTTP " + r.status);
        if (msg === "admin session required" || msg === "csrf mismatch" || msg === "admin token required") msg = "控制会话已过期，请刷新页面后再试";
        if (msg === "ip forbidden") msg = "当前访问方式被拒绝，请在本机打开本地书库";
        if (!r.ok) throw new Error(msg);
        return data;
      });
    });
  }

  function init(opts) {
    opts = opts || {};
    var prefix = opts.prefix || "crawler";
    var api = opts.api || "../api/crawler";
    var root = q(prefix, "Panel");
    if (!root) return null;
    var el = function (s) { return q(prefix, s); };
    var latest = null;
    var lastLoginKey = "";
    var urlKey = "";
    var busy = false;
    var stageDefs = FALLBACK_STAGES.slice();
    var selectedUrls = new Set();
    var selectedGroups = new Set();

    function normalize(data) {
      if (!data) return null;
      if (data.snapshot) return data.snapshot;
      return data;
    }

    function normalizeStages(data) {
      var list = (data && data.allStages) || (data && data.stages) || [];
      if (!list || !list.length) return FALLBACK_STAGES.slice();
      var out = [];
      list.forEach(function (item) {
        var key = String(item && item.key != null ? item.key : item);
        if (!key) return;
        var found = null;
        FALLBACK_STAGES.forEach(function (f) { if (f.key === key) found = f; });
        out.push({ key: key, label: String(item && item.label ? item.label : (found ? found.label : key)) });
      });
      return out.length ? out : FALLBACK_STAGES.slice();
    }

    function siteStagesFor(cfg, url) {
      var map = (cfg && cfg.siteStages) || {};
      if (Array.isArray(map[url])) return map[url].slice();
      return ((cfg && cfg.stages) || []).slice();
    }

    function stagesForGroup(groupKey) {
      var found = RANGE_GROUPS.find(function (g) { return g.key === groupKey; });
      return found ? found.keys.slice() : [];
    }

    function selectedRangeStages() {
      var out = [];
      selectedGroups.forEach(function (key) {
        stagesForGroup(key).forEach(function (stage) {
          if (out.indexOf(stage) < 0) out.push(stage);
        });
      });
      return out;
    }

    function ensureRangePicker(box) {
      if (!box) return;
      let div = root.querySelector(".crawler-range");
      if (!div) {
        div = document.createElement("div");
        div.className = "crawler-range";
        div.innerHTML =
          '<div class="crawler-range-head">本次启动范围：勾选网站，或按类别选择整组网站</div>' +
          '<div class="crawler-range-groups">' + RANGE_GROUPS.map(function (g) {
            return '<label><input type="checkbox" data-range-group="' + esc(g.key) + '">' + esc(g.label) + "</label>";
          }).join("") + "</div>" +
          '<div class="crawler-range-note">未勾选的网站不会启动；多选类别时，只保留所选类别对应的抓取内容。</div>';
        root.insertBefore(div, box);
      }
      div.querySelectorAll("input[data-range-group]").forEach(function (cb) {
        cb.checked = selectedGroups.has(cb.getAttribute("data-range-group"));
      });
    }

    function authMap() {
      return (latest && latest.auth) || {};
    }

    function authRecord(url) {
      return authMap()[url] || null;
    }

    function stageSummary(selected) {
      var selectedSet = {};
      (selected || []).forEach(function (k) { selectedSet[k] = true; });
      var picked = stageDefs.filter(function (s) { return selectedSet[s.key]; });
      if (!picked.length) return "不抓取";
      if (picked.length === stageDefs.length) return "全部任务";
      var used = {};
      var groupBits = STAGE_GROUPS.map(function (group) {
        var count = 0;
        group.keys.forEach(function (key) {
          if (selectedSet[key]) {
            used[key] = true;
            count += 1;
          }
        });
        return count ? group.title + " " + count + " 项" : "";
      }).filter(Boolean);
      var rest = picked.filter(function (s) { return !used[s.key]; });
      if (rest.length) groupBits.push("其他 " + rest.length + " 项");
      return groupBits.length ? groupBits.join("、") : "不抓取";
    }

    function updateStageSummary(row) {
      if (!row) return;
      var b = row.querySelector(".crawl-stage-box summary b");
      if (!b) return;
      var checked = [];
      row.querySelectorAll("input[data-stage-key]:checked").forEach(function (inp) {
        checked.push(inp.getAttribute("data-stage-key"));
      });
      b.textContent = stageSummary(checked);
    }

    function ensureAuthStyle() {
      if (document.getElementById(prefix + "AuthStyle")) return;
      var style = document.createElement("style");
      style.id = prefix + "AuthStyle";
      style.textContent = [
        ".auth-overlay{position:fixed;inset:0;background:rgba(20,16,10,.42);z-index:300;display:flex;",
        "align-items:center;justify-content:center;padding:18px}",
        ".auth-card{width:min(540px,100%);max-height:88vh;overflow:auto;border:1px solid var(--line,#ddd6ca);",
        "background:var(--paper,#fffdf8);border-radius:16px;padding:18px;box-shadow:0 18px 50px rgba(0,0,0,.22)}",
        ".auth-card h3{margin:0 0 6px;font-size:16px;color:var(--ink,#211e1a)}",
        ".auth-tip{font-size:11px;color:var(--muted,#666);line-height:1.65;margin:4px 0 12px}",
        ".auth-row{display:grid;gap:5px;margin:10px 0}",
        ".auth-row label{font-size:12px;color:var(--muted,#666)}",
        ".auth-row input,.auth-row textarea{width:100%;box-sizing:border-box;border:1px solid var(--st-line,var(--line,#ddd6ca));",
        "border-radius:8px;background:var(--st-field,#fff);padding:8px;font-size:12px;color:var(--st-ink,#211e1a);outline:none}",
        ".auth-row textarea{min-height:82px;resize:vertical}",
        ".auth-actions{display:flex;gap:8px;justify-content:flex-end;flex-wrap:wrap;margin-top:14px}",
        ".auth-actions .crawl-mini{padding:7px 10px}",
        ".crawler-range{margin:2px 0 10px;border:1px solid rgba(33,30,26,.08);border-radius:10px;background:rgba(255,255,255,.35);padding:9px 10px}",
        ".crawler-range-head{font-size:10px;color:#8b7b64;margin-bottom:6px;letter-spacing:.06em}",
        ".crawler-range-groups{display:flex;gap:12px;flex-wrap:wrap}",
        ".crawler-range-groups label{display:inline-flex;align-items:center;gap:5px;font-size:11px;color:var(--ink,#211e1a)}",
        ".crawler-range-groups input{accent-color:var(--gold,#b28a45);width:14px;height:14px}",
        ".crawler-range-note{margin-top:7px;font-size:10px;color:#8b7b64;line-height:1.6}",
        ".crawl-url-select{accent-color:var(--gold,#b28a45);width:14px;height:14px;flex:0 0 auto}"
      ].join("");
      document.head.appendChild(style);
    }

    function ensureAuthModal() {
      ensureAuthStyle();
      var modal = document.getElementById(prefix + "AuthModal");
      if (modal) return modal;
      modal = document.createElement("div");
      modal.id = prefix + "AuthModal";
      modal.className = "auth-overlay";
      modal.hidden = true;
      modal.innerHTML =
        '<div class="auth-card" role="dialog" aria-label="站点登录凭证">' +
          "<h3>站点登录凭证</h3>" +
          '<div class="auth-tip">支持 Cookie、Token 或自定义请求头。请先在浏览器完成站点登录，再复制 Cookie/Token；本工具不代填账号密码、不代登录。凭证只保存在本机；留空表示保留已保存值，不会回显已有密钥。</div>' +
          '<div class="auth-row"><label>站点地址</label><input type="text" id="' + prefix + 'AuthUrl" spellcheck="false" placeholder="https://example.com"></div>' +
          '<div class="auth-row"><label>Cookie（整段复制，例如 SESSIONID=...）</label><textarea id="' + prefix + 'AuthCookie" spellcheck="false" placeholder="已保存时这里留空即可"></textarea></div>' +
          '<div class="auth-row"><label>Token（自动按 Bearer 发送；也可粘贴 Authorization 整段）</label><input type="text" id="' + prefix + 'AuthToken" spellcheck="false" placeholder="已保存时这里留空即可"></div>' +
          '<div class="auth-row"><label>自定义请求头（JSON 对象，可选）</label><textarea id="' + prefix + 'AuthHeaders" spellcheck="false" placeholder="{\\"X-Custom\\":\\"value\\"}"></textarea></div>' +
          '<div class="auth-row"><label>备注（可选）</label><input type="text" id="' + prefix + 'AuthNote" spellcheck="false" placeholder="例如：账号 / 登录时间 / 站点用途"></div>' +
          '<div class="auth-actions">' +
            '<button type="button" class="crawl-mini" id="' + prefix + 'AuthClose">关闭</button>' +
            '<button type="button" class="crawl-mini danger" id="' + prefix + 'AuthDelete">删除凭证</button>' +
            '<button type="button" class="crawl-mini" id="' + prefix + 'AuthSave">保存凭证</button>' +
          "</div>" +
        "</div>";
      document.body.appendChild(modal);
      q(prefix, "AuthClose").addEventListener("click", closeAuthModal);
      q(prefix, "AuthDelete").addEventListener("click", deleteAuthModal);
      q(prefix, "AuthSave").addEventListener("click", saveAuthModal);
      modal.addEventListener("click", function (ev) {
        if (ev.target === modal) closeAuthModal();
      });
      return modal;
    }

    function closeAuthModal() {
      var modal = document.getElementById(prefix + "AuthModal");
      if (modal) modal.hidden = true;
    }

    function openAuthModal(url) {
      var modal = ensureAuthModal();
      var urlInput = q(prefix, "AuthUrl");
      var rec = authRecord(String(url || "").trim());
      if (urlInput) urlInput.value = String(url || "").trim();
      [q(prefix, "AuthCookie"), q(prefix, "AuthToken"), q(prefix, "AuthHeaders"), q(prefix, "AuthNote")].forEach(function (inp) {
        if (inp) inp.value = "";
      });
      if (rec) {
        var note = q(prefix, "AuthNote");
        if (note) note.value = rec.note || "";
      }
      modal.hidden = false;
    }

    async function saveAuthModal() {
      if (busy) return;
      var urlInput = q(prefix, "AuthUrl");
      var cookie = q(prefix, "AuthCookie");
      var token = q(prefix, "AuthToken");
      var headers = q(prefix, "AuthHeaders");
      var note = q(prefix, "AuthNote");
      var url = String(urlInput ? urlInput.value : "").trim().replace(/\/+$/, "");
      if (!url) { if (window.toast) toast("请填写站点地址"); return; }
      var headersText = String(headers ? headers.value || "" : "").trim();
      var headersObj = {};
      if (headersText) {
        try {
          headersObj = JSON.parse(headersText);
          if (!headersObj || typeof headersObj !== "object" || Array.isArray(headersObj)) throw new Error("object");
        } catch (e) {
          if (window.toast) toast("自定义请求头需为 JSON 对象");
          return;
        }
      }
      setBusy(true);
      try {
        await post("save_auth", {
          url: url,
          cookie: String(cookie ? cookie.value || "" : ""),
          token: String(token ? token.value || "" : ""),
          headers: headersObj,
          note: String(note ? note.value || "" : "")
        });
        closeAuthModal();
        if (window.toast) toast("登录凭证已保存");
      } catch (e) {
        if (window.toast) toast("保存失败：" + e.message);
      } finally {
        setBusy(false);
      }
    }

    async function deleteAuthModal() {
      if (busy) return;
      var urlInput = q(prefix, "AuthUrl");
      var url = String(urlInput ? urlInput.value : "").trim().replace(/\/+$/, "");
      if (!url) { closeAuthModal(); return; }
      if (!confirm("删除该站点已保存的登录凭证？")) return;
      setBusy(true);
      try {
        await post("delete_auth", { url: url });
        closeAuthModal();
        if (window.toast) toast("凭证已删除");
      } catch (e) {
        if (window.toast) toast("删除失败：" + e.message);
      } finally {
        setBusy(false);
      }
    }

    function stageMarkup(url, idx, selected) {
      var selectedSet = {};
      (selected || []).forEach(function (k) { selectedSet[k] = true; });
      var byKey = {};
      stageDefs.forEach(function (s) { byKey[s.key] = s; });
      var used = {};
      function itemHtml(s) {
        used[s.key] = true;
        return '<label><input type="checkbox" data-stage-key="' + esc(s.key) + '"' +
          (selectedSet[s.key] ? " checked" : "") + "> " + esc(s.label) + "</label>";
      }
      var groupsHtml = STAGE_GROUPS.map(function (group) {
        var items = group.keys.filter(function (key) { return !!byKey[key]; }).map(function (key) {
          return itemHtml(byKey[key]);
        }).join("");
        return items ? '<div class="crawl-stage-group-title">' + esc(group.title) + "</div>" + items : "";
      }).join("");
      var rest = stageDefs.filter(function (s) { return !used[s.key]; });
      if (rest.length) {
        groupsHtml += '<div class="crawl-stage-group-title">其他</div>' + rest.map(itemHtml).join("");
      }
      return '<details class="crawl-stage-box">' +
        '<summary><span>抓取内容</span><b>' + esc(stageSummary(selected)) + "</b></summary>" +
        '<div class="crawl-stage-tools">' +
          '<button type="button" class="crawl-mini" data-stage-all>全选</button>' +
          '<button type="button" class="crawl-mini" data-stage-none>清空</button>' +
        "</div>" +
        '<div class="crawl-stage-grid">' + groupsHtml + "</div>" +
        "</details>";
    }

    function setBusy(v) {
      busy = !!v;
      [el("Save"), el("Start"), el("Stop"), el("Restart"), el("AddUrl")].forEach(function (b) {
        if (b) b.disabled = busy;
      });
      root.querySelectorAll(".crawl-stage-grid input,.crawl-stage-tools button").forEach(function (b) {
        b.disabled = busy;
      });
      if (!busy) applyDisabled();
    }

    function applyDisabled() {
      var c = latest || {};
      var cfg = c.config || {};
      var running = !!c.running;
      var hasUrls = !!(cfg.urls && cfg.urls.length);
      if (el("Start")) el("Start").disabled = busy || running || !cfg.enabled || !hasUrls;
      if (el("Stop")) el("Stop").disabled = busy || !running;
      if (el("Restart")) el("Restart").disabled = busy || !cfg.enabled || !hasUrls;
      if (el("Save")) el("Save").disabled = busy;
      // 下载进度页摘要条上的快捷按钮也遵守同一规则：没有网址时不能“开始抓取”。
      var quickStart = document.getElementById("crawlerQuickStart");
      if (quickStart) quickStart.disabled = busy || running || !cfg.enabled || !hasUrls;
      var quickStop = document.getElementById("crawlerQuickStop");
      if (quickStop) quickStop.disabled = busy || !running;
    }

    function maybeShowLoginRecovery(data) {
      var r = window.DiyaiRecovery;
      if (!r || !data) return;
      var issue = data.loginIssue;
      if (!issue) return;
      var cfg = data.config || {};
      var url = String(issue.url || cfg.activeUrl || ((cfg.urls || [])[0]) || "").trim();
      var key = url + "|" + String(issue.message || "").slice(0, 140);
      if (key === lastLoginKey) return;
      lastLoginKey = key;
      r.show("login", {
        message: "抓取站点要求登录，或者保存的登录凭证已经失效。目标站点：" + (url || "当前站点"),
        detail: issue.message ? ("最近报错：" + issue.message) : "",
        loginUrl: url,
        onFillAuth: function () { openAuthModal(url); }
      });
    }

    function render(data) {
      data = normalize(data);
      if (!data) return;
      latest = data;
      stageDefs = normalizeStages(data);
      var cfg = data.config || {};
      selectedUrls.forEach(function (u) { if ((cfg.urls || []).indexOf(u) < 0) selectedUrls.delete(u); });
      var st = data.state || {};
      var running = !!data.running;

      var badge = el("State");
      if (badge) {
        badge.textContent = stateText(data);
        badge.className = "crawler-badge " + stateClass(data);
      }
      var meta = el("Meta");
      if (meta) {
        var bits = [];
        if (running) bits.push("PID " + (st.pid || "—"));
        if (st.stageLabel || st.stage) {
          bits.push((running ? "当前：" : "上次：") + (st.stageLabel || st.stage));
        }
        if (st.startedAt) bits.push("开始：" + fmtClock(st.startedAt));
        bits.push("并发：" + (st.workers || cfg.workers || "—"));
        if (st.lastError) bits.push("错误：" + st.lastError);
        meta.textContent = bits.length ? bits.join(" · ") : "尚未启动过任务";
        meta.classList.toggle("bad", !!(st.lastError && !running));
      }

      var summary = el("Summary");
      if (summary) {
        var urls = cfg.urls || [];
        var current = cfg.activeUrl || "";
        summary.textContent = urls.length
          ? urls.length + " 个网址 · 本次勾选 " + selectedUrls.size + " · 当前 " + current
          : "尚未配置抓取网址";
      }

      var enabled = el("Enabled");
      if (enabled && document.activeElement !== enabled) enabled.checked = !!cfg.enabled;
      var workers = el("Workers");
      if (workers && document.activeElement !== workers) workers.value = cfg.workers || 48;

      var active = cfg.activeUrl || "";
      var select = el("ActiveUrl");
      var nextUrlKey = JSON.stringify(cfg.urls || []) + "|" + active + "|" +
        JSON.stringify(cfg.siteStages || {}) + "|" + JSON.stringify(cfg.stages || []) + "|" +
        JSON.stringify(data.auth || {});
      if (select && nextUrlKey !== urlKey) {
        select.innerHTML = (cfg.urls || []).map(function (u) {
          return '<option value="' + esc(u) + '">' + esc(u) + "</option>";
        }).join("");
        select.value = active;
      }

      if (nextUrlKey !== urlKey) {
        urlKey = nextUrlKey;
        var box = el("Urls");
        ensureRangePicker(box);
        if (box) {
          box.innerHTML = (cfg.urls || []).map(function (u, i) {
            var on = u === active;
            var rec = authRecord(u);
            var selected = siteStagesFor(cfg, u);
            return '<div class="crawl-url-row' + (on ? " active" : "") + '">' +
              '<div class="crawl-url-main">' +
                '<input class="crawl-url-select" type="checkbox" data-url-select="' + esc(u) + '"' + (selectedUrls.has(u) ? " checked" : "") + '>' +
                '<input class="crawl-url-input" data-url-index="' + i + '" value="' + esc(u) + '" spellcheck="false">' +
                '<button class="crawl-mini" data-url-use="' + i + '"' + (on ? " disabled" : "") + '>' + (on ? "当前" : "使用") + "</button>" +
                '<button class="crawl-mini" data-url-save="' + i + '">保存</button>' +
                '<button class="crawl-mini' + (rec && rec.configured ? " active" : "") + '" data-url-auth="' + i + '" title="' + esc(rec && rec.configured ? "已保存登录凭证，点击查看或修改" : "需要登录后才能抓取；点击保存 Cookie/Token") + '">' + (rec && rec.configured ? "已配置" : "登录") + "</button>" +
                '<button class="crawl-mini danger" data-url-del="' + i + '">删除</button>' +
              "</div>" +
              stageMarkup(u, i, selected) +
              "</div>";
          }).join("");
          box.querySelectorAll("input[data-url-select]").forEach(function (cb) {
            cb.checked = selectedUrls.has(cb.value);
          });
        }
      }

      var log = el("Log");
      if (log) {
        var text = data.logTail || "暂无日志";
        log.textContent = text;
        log.scrollTop = log.scrollHeight;
      }
      maybeShowLoginRecovery(data);
      applyDisabled();
    }

    function collect() {
      var box = el("Urls");
      var urls = [];
      var siteStages = {};
      if (box) {
        Array.prototype.forEach.call(box.querySelectorAll(".crawl-url-row"), function (row) {
          var inp = row.querySelector(".crawl-url-input");
          var v = inp ? String(inp.value || "").trim().replace(/\/+$/, "") : "";
          if (!v || urls.indexOf(v) >= 0) return;
          urls.push(v);
          var picked = [];
          row.querySelectorAll("input[data-stage-key]:checked").forEach(function (cb) {
            var key = String(cb.getAttribute("data-stage-key") || "");
            if (key && picked.indexOf(key) < 0) picked.push(key);
          });
          siteStages[v] = picked;
        });
      }
      var active = el("ActiveUrl") ? el("ActiveUrl").value : "";
      if (urls.length && urls.indexOf(active) < 0) active = urls[0];
      var workers = Number(el("Workers") ? el("Workers").value : 48);
      return {
        enabled: !!(el("Enabled") && el("Enabled").checked),
        workers: workers,
        urls: urls,
        activeUrl: active,
        stages: (latest && latest.config && latest.config.stages) || undefined,
        siteStages: siteStages
      };
    }

    async function post(action, extra) {
      var body = Object.assign({ action: action }, extra || {});
      var data = await request(api, {
        method: "POST",
        headers: { "Content-Type": "application/json; charset=utf-8" },
        body: JSON.stringify(body)
      });
      if (!data.ok) throw new Error(data.error || "操作失败");
      render(data.snapshot || data);
      return data;
    }

    async function refresh() {
      try {
        var data = await request(api);
        render(data);
        return data;
      } catch (e) {
        var badge = el("State");
        if (badge) {
          badge.textContent = "控制接口不可用";
          badge.className = "crawler-badge error";
        }
        throw e;
      }
    }

    async function save() {
      if (busy) return;
      setBusy(true);
      try {
        await post("save", collect());
        if (window.toast) toast("爬虫设置已保存");
      } catch (e) {
        if (window.toast) toast("保存失败：" + e.message);
        throw e;
      } finally {
        setBusy(false);
      }
    }

    function rangePayload() {
      return {
        urls: Array.from(selectedUrls),
        groups: Array.from(selectedGroups),
        stages: selectedRangeStages()
      };
    }

    async function start(stage, force) {
      if (busy) return;
      setBusy(true);
      try {
        await post("start", stage ? { stage: stage || "", force: !!force } : Object.assign({ force: !!force }, rangePayload()));
        if (window.toast) toast(stage ? "已启动当前任务" : "已启动继续下载");
      } finally {
        setBusy(false);
      }
    }

    async function restart(stage) {
      if (busy) return;
      setBusy(true);
      try {
        await post("restart", stage ? { stage: stage || "" } : rangePayload());
        if (window.toast) toast("爬虫已重启");
      } finally {
        setBusy(false);
      }
    }

    async function stop() {
      if (busy) return;
      setBusy(true);
      try {
        await post("stop");
        if (window.toast) toast("爬虫已停止");
      } finally {
        setBusy(false);
      }
    }

    // URL 行：网址操作和抓取内容多选
    var urlsBox = el("Urls");
    if (urlsBox) {
      const rangeBox = root.querySelector(".crawler-range");
      if (rangeBox) {
        rangeBox.addEventListener("change", function (ev) {
          const groupCb = ev.target.closest("input[data-range-group]");
          if (!groupCb) return;
          const group = groupCb.getAttribute("data-range-group");
          const wanted = new Set(stagesForGroup(group));
          if (groupCb.checked) selectedGroups.add(group); else selectedGroups.delete(group);
          const remainWanted = new Set();
          selectedGroups.forEach(function (g) { stagesForGroup(g).forEach(function (s) { remainWanted.add(s); }); });
          urlsBox.querySelectorAll("input[data-url-select]").forEach(function (cb) {
            const url = cb.value;
            const stages = siteStagesFor(latest && latest.config, url);
            const matches = stages.some(function (s) { return wanted.has(s); });
            const stillMatches = stages.some(function (s) { return remainWanted.has(s); });
            if (groupCb.checked && matches) {
              cb.checked = true;
              selectedUrls.add(url);
            } else if (!groupCb.checked && matches && !stillMatches) {
              cb.checked = false;
              selectedUrls.delete(url);
            }
          });
        });
      }
      urlsBox.addEventListener("change", function (ev) {
        if (ev.target && ev.target.matches && ev.target.matches("input[data-url-select]")) {
          const url = ev.target.value;
          if (ev.target.checked) selectedUrls.add(url); else selectedUrls.delete(url);
          return;
        }
        if (ev.target && ev.target.matches && ev.target.matches("input[data-stage-key]")) {
          updateStageSummary(ev.target.closest(".crawl-url-row"));
        }
      });
      urlsBox.addEventListener("click", async function (ev) {
        var stageBtn = ev.target.closest("button[data-stage-all],button[data-stage-none]");
        if (stageBtn) {
          var stageRow = stageBtn.closest(".crawl-url-row");
          if (!stageRow) return;
          var on = stageBtn.hasAttribute("data-stage-all");
          stageRow.querySelectorAll("input[data-stage-key]").forEach(function (cb) {
            cb.checked = on;
          });
          updateStageSummary(stageRow);
          return;
        }
        var b = ev.target.closest("button[data-url-use],button[data-url-save],button[data-url-auth],button[data-url-del]");
        if (!b) return;
        var row = b.closest(".crawl-url-row");
        var inp = row ? row.querySelector(".crawl-url-input") : null;
        var oldUrl = inp ? String(inp.value || "").trim().replace(/\/+$/, "") : "";
        try {
          if (b.hasAttribute("data-url-auth")) {
            openAuthModal(oldUrl);
            return;
          }
          if (b.hasAttribute("data-url-use")) {
            await post("set_active", { url: oldUrl });
          } else if (b.hasAttribute("data-url-save")) {
            var idx = Number(b.getAttribute("data-url-save"));
            var old = (latest && latest.config && latest.config.urls && latest.config.urls[idx]) || "";
            await post("update_url", { oldUrl: old, newUrl: oldUrl });
            if (window.toast) toast("网址已修改");
          } else {
            if (!confirm("删除网址 " + oldUrl + "？")) return;
            await post("delete_url", { url: oldUrl });
            if (window.toast) toast("网址已删除");
          }
        } catch (e) {
          if (window.toast) toast("操作失败：" + e.message);
        }
      });
    }

    if (el("AddUrl")) {
      el("AddUrl").addEventListener("click", async function () {
        var input = el("NewUrl");
        var value = input ? String(input.value || "").trim() : "";
        if (!value) { if (window.toast) toast("请填写网址"); return; }
        setBusy(true);
        try {
          await post("add_url", { url: value });
          if (input) input.value = "";
          if (window.toast) toast("网址已添加");
        } catch (e) {
          if (window.toast) toast("添加失败：" + e.message);
        } finally {
          setBusy(false);
        }
      });
    }

    if (!el("AddAuth")) {
      var authAddBtn = document.createElement("button");
      authAddBtn.type = "button";
      authAddBtn.id = prefix + "AddAuth";
      authAddBtn.className = "crawl-mini";
      authAddBtn.textContent = "登录站点";
      authAddBtn.addEventListener("click", function () { openAuthModal(""); });
      var addUrlBtn = el("AddUrl");
      if (addUrlBtn && addUrlBtn.parentNode) addUrlBtn.parentNode.insertBefore(authAddBtn, addUrlBtn);
    }

    if (el("Save")) el("Save").addEventListener("click", save);
    if (el("Start")) el("Start").addEventListener("click", function () { start("", false).catch(function (e) { if (window.toast) toast(e.message); }); });
    if (el("Stop")) el("Stop").addEventListener("click", function () { stop().catch(function (e) { if (window.toast) toast(e.message); }); });
    if (el("Restart")) el("Restart").addEventListener("click", function () {
      if (!confirm("重启会终止当前爬虫进程，并从当前任务继续。确定重启？")) return;
      restart("").catch(function (e) { if (window.toast) toast(e.message); });
    });
    if (el("Enabled")) {
      el("Enabled").addEventListener("change", function () {
        save().catch(function () {});
      });
    }

    // 首次加载；之后由下载进度轮询把 /api/crawl-status 里的 crawler 快照喂进来。
    refresh().catch(function () {});
    return {
      refresh: refresh,
      ingest: render,
      startStage: function (stage, force) { return start(stage, force); },
      restartStage: function (stage) { return restart(stage); },
      startRange: function () { return start("", false); },
      stop: stop,
      isRunning: function () { return !!(latest && latest.running); },
      currentStage: function () { return latest && latest.state ? latest.state.stage : ""; }
    };
  }

  window.CrawlerControl = { init: init };
})();
