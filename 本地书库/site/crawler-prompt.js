/* 爬取逻辑提示词：查看/编辑爬虫规则口径，供据此修改或新增站点抓取逻辑。 */
(function () {
  "use strict";

  var API = "../api/crawler/prompt";

  function q(id) { return document.getElementById(id); }
  function esc(v) {
    return String(v == null ? "" : v).replace(/[&<>"']/g, function (c) {
      return ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c];
    });
  }

  function load(box) {
    var out = q("cpResult");
    fetch(API, { cache: "no-store" }).then(function (r) { return r.json(); }).then(function (data) {
      var ta = q("cpPrompt");
      if (ta && typeof data.prompt === "string") ta.value = data.prompt;
      if (out) out.textContent = "";
    }).catch(function (e) {
      if (out) out.innerHTML = '<span class="ss-bad">提示词读取失败：' + esc(e.message) + "</span>";
    });
  }

  function save(box) {
    var ta = q("cpPrompt");
    var out = q("cpResult");
    if (!ta) return;
    if (out) out.textContent = "正在保存…";
    fetch(API, {
      method: "POST",
      headers: { "Content-Type": "application/json; charset=utf-8" },
      body: JSON.stringify({ prompt: ta.value })
    }).then(function (r) { return r.json(); }).then(function (data) {
      if (out) out.innerHTML = '<span class="ss-ok">已保存，可据此提示词调整爬取逻辑。</span>';
    }).catch(function (e) {
      if (out) out.innerHTML = '<span class="ss-bad">保存失败：' + esc(e.message) + "</span>";
    });
  }

  function buildUI() {
    var css = [
      ".cp-box{margin-top:10px}",
      ".cp-box summary{cursor:pointer;font-weight:600}",
      "#cpPrompt{width:100%;min-height:180px;margin-top:8px;box-sizing:border-box;" +
      "font:12px/1.6 ui-monospace,Consolas,monospace;padding:9px;border:1px solid var(--st-line,#d9d2c4);" +
      "border-radius:8px;background:var(--st-field,#fff);color:var(--st-ink,#211e1a);resize:vertical}",
      ".cp-actions{margin-top:8px;display:flex;gap:8px;align-items:center}",
      ".ss-ok{color:#4d7656}.ss-bad{color:#9d5148}"
    ].join("\n");
    var styleEl = document.createElement("style");
    styleEl.textContent = css;
    document.head.appendChild(styleEl);

    var target = q("crawlerPanel") || q("mCrawlerPanel");
    if (!target) return null;

    var box = document.createElement("details");
    box.className = "cp-box";
    box.innerHTML =
      "<summary>爬取逻辑提示词：规则口径与新站接入说明</summary>" +
      '<p class="ss-hint" style="margin:6px 0 0;color:var(--st-muted,#6b6355);font-size:11px">' +
      "这份提示词沉淀爬虫架构、字段口径与接入步骤；用于指导修改爬取逻辑，不在线做兜底抽取。</p>" +
      '<textarea id="cpPrompt" placeholder="爬取规则提示词…"></textarea>' +
      '<div class="cp-actions">' +
      '<button type="button" id="cpSave" class="crawl-mini">保存提示词</button>' +
      '<span id="cpResult" class="ss-result"></span>' +
      "</div>";
    target.appendChild(box);

    q("cpSave").addEventListener("click", function () { save(box); });
    load(box);
    return box;
  }

  buildUI();
})();
