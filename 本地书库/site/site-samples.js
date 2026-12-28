/* 样本定位：用用户提供的页面文字学习小说/角色卡/影视站点的抓取位置。 */
(function () {
  "use strict";

  var API = "../api/site-samples";
  // 与服务端 site_samples.py 常量对齐：URL 500 / 锚点 2000 / 锚点字段 6。
  var MAX_URL = 500, MAX_ANCHOR = 2000, MAX_ANCHORS = 6;
  var KIND_LABELS = { novel: "小说", card: "角色卡", movie: "影视", short: "短视频" };
  var FIELDS = {
    novel: [
      ["title", "书名", "input"],
      ["author", "作者", "input"],
      ["description", "简介片段", "textarea"],
      ["chapter", "章节标题片段", "input"],
      ["content", "正文片段", "textarea"]
    ],
    card: [
      ["title", "角色名", "input"],
      ["description", "设定 / 世界书片段", "textarea"]
    ],
    movie: [
      ["title", "影片名", "input"],
      ["description", "简介片段", "textarea"]
    ],
    short: [
      ["title", "短视频名", "input"],
      ["description", "简介片段", "textarea"]
    ]
  };

  function esc(v) {
    return String(v == null ? "" : v).replace(/[&<>"']/g, function (c) {
      return ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c];
    });
  }

  function q(id) { return document.getElementById(id); }

  function request(path, opt) {
    return fetch(path, Object.assign({ cache: "no-store" }, opt || {})).then(function (r) {
      return r.json().then(function (data) {
        if (!r.ok) throw new Error((data && data.error) || ("HTTP " + r.status));
        return data;
      });
    });
  }

  function toast(msg) {
    if (window.toast) window.toast(msg);
  }

  function buildUI() {
    var css = document.createElement("style");
    css.textContent = [
      ".ss-box{margin:12px 0 8px;border:1px solid var(--line,#e7dfd1);border-radius:12px;background:rgba(255,255,255,.35);padding:10px 12px}",
      ".ss-box summary{cursor:pointer;font-weight:600;color:var(--ink,#2d2822)}",
      ".ss-hint{font-size:11px;color:var(--muted,#7c7163);line-height:1.6;margin:8px 0}",
      ".ss-row{display:flex;gap:8px;flex-wrap:wrap}",
      ".ss-row label{display:flex;flex-direction:column;gap:4px;font-size:10px;color:var(--muted)}",
      ".ss-url{flex:1;min-width:220px}",
      ".ss-field{margin-top:8px}",
      ".ss-field label{font-size:10px;color:var(--muted);display:block;margin-bottom:3px}",
      ".ss-field input,.ss-field textarea{width:100%;box-sizing:border-box;border:1px solid var(--st-line,var(--line,#ddd3c4));border-radius:8px;background:var(--st-field,#fff);color:var(--st-ink,#211e1a);padding:7px 8px;font-size:12px}",
      ".ss-field textarea{min-height:54px;resize:vertical}",
      ".ss-actions{display:flex;gap:8px;margin-top:10px;flex-wrap:wrap}",
      ".ss-list{margin-top:10px;display:flex;flex-direction:column;gap:8px}",
      ".ss-item{border:1px solid var(--line,#e7dfd1);border-radius:10px;padding:8px}",
      ".ss-item-top{display:flex;gap:8px;align-items:center;justify-content:space-between;flex-wrap:wrap}",
      ".ss-host{font-weight:600;font-size:12px;word-break:break-all}",
      ".ss-meta{font-size:10px;color:var(--muted);margin-top:3px;line-height:1.55}",
      ".ss-chips{display:flex;gap:5px;flex-wrap:wrap;margin-top:6px}",
      ".ss-chip{font-size:9px;border:1px solid var(--line,#ddd3c4);border-radius:999px;padding:2px 7px;color:var(--muted)}",
      ".ss-result{margin-top:8px;font-size:11px;line-height:1.6}",
      ".ss-ok{color:#4d7656}.ss-bad{color:#9d5148}"
    ].join("\n");
    document.head.appendChild(css);

    var target = q("crawlerPanel") || q("mCrawlerPanel");
    if (!target) return null;

    var box = document.createElement("details");
    box.className = "ss-box";
    box.open = true;
    box.innerHTML =
      "<summary>样本定位：用页面文字学习抓取位置</summary>" +
      '<p class="ss-hint">粘贴一个详情页网址，再把页面上能看到的标题、章节、正文等片段复制进来；系统会在页面里定位对应元素，并把选择器保存到该域名。同类型站点以后优先按样本位置抓取，定位不到再走通用规则。</p>' +
      '<div class="ss-row">' +
        '<label>类型<select id="ssKind">' +
          Object.keys(KIND_LABELS).map(function (k) {
            return '<option value="' + k + '">' + esc(KIND_LABELS[k]) + "</option>";
          }).join("") +
        "</select></label>" +
        '<label class="ss-url">详情页网址<input id="ssUrl" type="text" placeholder="https://example.com/novel/123/"></label>' +
      "</div>" +
      '<div id="ssAnchors"></div>' +
      '<div class="ss-actions">' +
        '<button type="button" id="ssLearn" class="crawl-mini">读取并学习</button>' +
        '<button type="button" id="ssDelete" class="crawl-mini danger">删除本站样本</button>' +
      "</div>" +
      '<div id="ssResult" class="ss-result"></div>' +
      '<div id="ssList" class="ss-list"></div>';
    target.appendChild(box);
    return box;
  }

  function renderAnchors(kind, rec) {
    var host = q("ssAnchors");
    if (!host) return;
    var anchors = (rec && rec.anchors) || {};
    host.innerHTML = FIELDS[kind].map(function (item) {
      var key = item[0], label = item[1], type = item[2];
      var value = esc(anchors[key] || "");
      return '<div class="ss-field"><label>' + esc(label) +
        "</label>" +
        (type === "textarea"
          ? '<textarea id="ssAnchor-' + key + '" placeholder="复制当前页面上可见的' + esc(label) + '">' + value + "</textarea>"
          : '<input id="ssAnchor-' + key + '" type="text" placeholder="复制当前页面上可见的' + esc(label) + '">' +
        "</div>");
    }).join("");
  }

  function collectAnchors(kind) {
    var out = {};
    FIELDS[kind].forEach(function (item) {
      var key = item[0];
      var node = q("ssAnchor-" + key);
      if (node && node.value.trim()) out[key] = node.value.trim();
    });
    return out;
  }

  function renderList(sites) {
    var list = q("ssList");
    if (!list) return;
    var hosts = Object.keys(sites || {});
    if (!hosts.length) {
      list.innerHTML = '<div class="ss-meta">尚未保存站点样本。先选类型、填网址和页面片段，再点“读取并学习”。</div>';
      return;
    }
    list.innerHTML = hosts.map(function (host) {
      var rec = sites[host] || {};
      var found = rec.found || {};
      var matched = Object.keys(found).filter(function (k) { return found[k]; }).length;
      var total = Object.keys(found).length;
      var chips = Object.keys(rec.selectors || {}).map(function (k) {
        return '<span class="ss-chip">' + esc(k) + " → " + esc(rec.selectors[k]) + "</span>";
      }).join("");
      return '<div class="ss-item">' +
        '<div class="ss-item-top">' +
          '<div><div class="ss-host">' + esc(host) + "</div>" +
          '<div class="ss-meta">' + esc(KIND_LABELS[rec.kind] || rec.kind || "未知") +
            " · 匹配 " + matched + "/" + total + " · " + esc(rec.anchors && rec.anchors.title || "未命名") + "</div></div>" +
          '<button type="button" class="crawl-mini danger" data-host="' + esc(host) + '">删除</button>' +
        "</div>" +
        '<div class="ss-chips">' + chips + "</div>" +
      "</div>";
    }).join("");
  }

  async function refresh() {
    try {
      var data = await request(API);
      renderList(data.sites || {});
      return data;
    } catch (e) {
      var res = q("ssResult");
      if (res) res.innerHTML = '<span class="ss-bad">样本列表读取失败：' + esc(e.message) + "</span>";
      return null;
    }
  }

  function bind(box) {
    if (!box) return;
    var kindSel = q("ssKind");
    var urlInput = q("ssUrl");

    kindSel.addEventListener("change", function () { renderAnchors(kindSel.value); });
    renderAnchors(kindSel.value);

    q("ssLearn").addEventListener("click", async function () {
      var result = q("ssResult");
      var kind = kindSel.value;
      var url = urlInput.value.trim();
      var anchors = collectAnchors(kind);
      if (Object.keys(KIND_LABELS).indexOf(kind) < 0) { result.innerHTML = '<span class="ss-bad">样本类型不合法。</span>'; return; }
      if (!url) { result.innerHTML = '<span class="ss-bad">请填写详情页网址。</span>'; return; }
      if (url.length > MAX_URL) { result.innerHTML = '<span class="ss-bad">网址过长（上限 ' + MAX_URL + ' 字）。</span>'; return; }
      var tooLong = Object.keys(anchors).some(function (k) { return anchors[k].length > MAX_ANCHOR; });
      if (tooLong) { result.innerHTML = '<span class="ss-bad">样本片段过长（单项上限 ' + MAX_ANCHOR + ' 字）。</span>'; return; }
      if (Object.keys(anchors).length > MAX_ANCHORS) { anchors = Object.keys(anchors).slice(0, MAX_ANCHORS).reduce(function (o, k) { o[k] = anchors[k]; return o; }, {}); }
      if (!anchors.title) { result.innerHTML = '<span class="ss-bad">请填写标题/名称样本。</span>'; return; }
      if (Object.keys(anchors).length < 2) { result.innerHTML = '<span class="ss-bad">至少再填一个简介、章节或正文片段。</span>'; return; }
      result.textContent = "正在读取页面并定位样本…";
      try {
        var data = await request(API + "/learn", {
          method: "POST",
          headers: { "Content-Type": "application/json; charset=utf-8" },
          body: JSON.stringify({ kind: kind, url: url, anchors: anchors })
        });
        var rec = data.record || {};
        var matched = Object.keys(rec.found || {}).filter(function (k) { return rec.found[k]; }).length;
        result.innerHTML = '<span class="ss-ok">已学习，匹配 ' + matched + " 项：" +
          Object.keys(rec.found || {}).map(function (k) {
            return esc(k) + (rec.found[k] ? " ✓" : " ✗");
          }).join("，") + "</span>";
        await refresh();
      } catch (e) {
        result.innerHTML = '<span class="ss-bad">学习失败：' + esc(e.message) + "</span>";
      }
    });

    q("ssDelete").addEventListener("click", async function () {
      var url = urlInput.value.trim();
      if (!url) return;
      if (!confirm("删除 " + url + " 的样本定位？")) return;
      try {
        await request(API + "/delete", {
          method: "POST",
          headers: { "Content-Type": "application/json; charset=utf-8" },
          body: JSON.stringify({ url: url })
        });
        toast("样本已删除");
        await refresh();
      } catch (e) {
        q("ssResult").innerHTML = '<span class="ss-bad">删除失败：' + esc(e.message) + "</span>";
      }
    });

    box.addEventListener("click", async function (ev) {
      var btn = ev.target.closest("button[data-host]");
      if (!btn) return;
      var host = btn.getAttribute("data-host");
      if (!confirm("删除 " + host + " 的样本定位？")) return;
      try {
        await request(API + "/delete", {
          method: "POST",
          headers: { "Content-Type": "application/json; charset=utf-8" },
          body: JSON.stringify({ url: host })
        });
        toast("样本已删除");
        await refresh();
      } catch (e) {
        q("ssResult").innerHTML = '<span class="ss-bad">删除失败：' + esc(e.message) + "</span>";
      }
    });
  }

  var box = buildUI();
  bind(box);
  refresh();
  window.SiteSamples = { refresh: refresh };
})();
