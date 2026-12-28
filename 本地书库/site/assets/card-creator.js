/*
 * 角色卡制作器页面逻辑（schemaVersion 2）：
 * 表单状态、动态列表编辑器、外观 DIY、实时预览、保存到书库、导出/导入 JSON、
 * 技术覆盖层（分层结构 HTML / CSS / JS / head / 完整源码）编辑与回填。
 * 开局器 HTML 全部由 card-starter-generator.js 数据驱动生成，本文件不写死角色文案。
 */
(function () {
  "use strict";

  var $ = function (id) { return document.getElementById(id); };

  function splitLines(v) {
    return String(v || "").split(/\n+/).map(function (x) { return x.trim(); }).filter(Boolean);
  }
  function splitTags(v) {
    return String(v || "").split(/[,，、;；\s]+/).map(function (x) { return x.trim(); }).filter(Boolean);
  }
  function getPath(obj, path) {
    return path.split(".").reduce(function (o, k) { return o == null ? o : o[k]; }, obj);
  }
  function setPath(obj, path, val) {
    var parts = path.split("."), o = obj;
    for (var i = 0; i < parts.length - 1; i++) {
      if (o[parts[i]] == null || typeof o[parts[i]] !== "object") o[parts[i]] = {};
      o = o[parts[i]];
    }
    o[parts[parts.length - 1]] = val;
  }
  function clone(v) { return v == null ? v : JSON.parse(JSON.stringify(v)); }
  function escHtml(s) {
    return String(s == null ? "" : s).replace(/[&<>"']/g, function (c) {
      return ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c];
    });
  }

  /* 备选开场白：与 scripts/card_formats.py normalize_alternate_greetings 同口径。
     数组项内的 --- 一律视为正文；仅字符串输入按独立分隔行拆分。 */
  var ALT_KEYS = ["alternate_greetings", "alternateGreetings", "greetings"];
  function normalizeAlternateGreetings(value, primary) {
    var raw = [];
    if (Array.isArray(value)) raw = value.slice();
    else if (typeof value === "string") raw = value.split(/^[ \t]*(?:-{3,}|={3,}|_{3,}|—{3,})[ \t]*$/m);
    else if (value != null) raw = [value];
    var out = [], seen = Object.create(null);
    var main = String(primary == null ? "" : primary).trim();
    raw.forEach(function (item) {
      if (item == null) return;
      var s = String(item).slice(0, 30000).trim();
      if (!s) return;
      if (main && s === main) return;
      if (seen[s]) return;
      seen[s] = true;
      out.push(s);
    });
    return out.slice(0, 100);
  }
  function findAlternateGreetings(sources, primary) {
    for (var i = 0; i < sources.length; i++) {
      var src = sources[i];
      if (!src || typeof src !== "object") continue;
      for (var j = 0; j < ALT_KEYS.length; j++) {
        var k = ALT_KEYS[j];
        if (!Object.prototype.hasOwnProperty.call(src, k)) continue;
        var v = src[k];
        if (v == null) continue;
        var norm = normalizeAlternateGreetings(v, primary);
        if (norm.length) return norm;
      }
    }
    return [];
  }
  function ensureCharacter() {
    if (!state.character || typeof state.character !== "object") state.character = defaultState().character;
    if (!Array.isArray(state.character.alternateGreetings)) state.character.alternateGreetings = [];
    return state.character;
  }

  var DRAFT_KEY = "diyai.creator.draft.v1";
  var AGENT_DRAFT_KEY = "diyai.creator.agentDraft.v1";
  var WORLDBOOK_APPLY_KEY = "diyai.creator.worldbookApply.v1";

  /* ---------------- 初始状态 ---------------- */

  function defaultRp() {
    return {
      name: "", userName: "", userAvatar: "", aiCount: 1,
      groupAiEnabled: false,        // AI 多槽位总开关；新建卡默认关闭
      ais: [],                       // 活动槽位（开启时为有效槽位；关闭时为空）
      aisDraft: [],                 // 关闭后保留的槽位草稿，不注入 starter / 聊天
      extraAiCount: 0,
      persona: "", world: "", prompt: "", opening: "", cover: "", chatTitle: "",
      rankLabel: "", rankHint: "", rankPlaceholder: "",
      userProfile: { name: "", age: "", look: "", talent: "", rank: "" },
      narratorOn: true, statusOn: true,
      q: { relation: "", traits: "", voice: "", scene: "" },
      directives: [],
      theme: { html: true, css: "", bg: "", bgMobile: "" },
      stats: [],
      wallet: { currency: "", balance: 0, items: [] },
      quests: [],
      scenarios: [],
      setup: { fields: [] },
      web: { title: "", url: "" },
      meta: { tags: [], author: "", summary: "", sourceUrl: "", sourceId: "", detailHtml: "" }
    };
  }

  function defaultState() {
    return {
      cardId: "",
      name: "", author: "", summary: "", tags: [],
      character: {
        prompt: "", personality: "", scenario: "", systemPrompt: "",
        exampleDialogues: "", postHistoryInstructions: "", opening: "",
        alternateGreetings: []
      },
      worldbook: [{ title: "", keys: "", content: "", enabled: true, priority: 5, position: "before" }],
      rp: defaultRp(),
      dynamic: { enabled: true, auto: false, mode: "relevance", metric: "turns", stages: [] },
      regex_replaces: [],
      starter: DIYAIStarterGenerator.defaultConfig()
    };
  }

  var state = defaultState();

  /* ---------------- 固定字段绑定 ---------------- */

  var TEXT_BINDS = [
    ["fName", "name"], ["fAuthor", "author"], ["fSummary", "summary"], ["fTags", "tags"],
    ["fPrompt", "character.prompt"], ["fPersonality", "character.personality"],
    ["fScenario", "character.scenario"], ["fSystemPrompt", "character.systemPrompt"],
    ["fExampleDialogues", "character.exampleDialogues"], ["fPostHistory", "character.postHistoryInstructions"],
    ["fOpening", "character.opening"],
    ["rpName", "rp.name"], ["rpUserName", "rp.userName"], ["rpUserAvatar", "rp.userAvatar"],
    ["rpPersona", "rp.persona"], ["rpWorld", "rp.world"],
    ["rpPrompt", "rp.prompt"], ["rpOpening", "rp.opening"], ["rpCover", "rp.cover"],
    ["rpChatTitle", "rp.chatTitle"], ["rpRankLabel", "rp.rankLabel"], ["rpRankHint", "rp.rankHint"],
    ["rpRankPlaceholder", "rp.rankPlaceholder"],
    ["qRelation", "rp.q.relation"], ["qTraits", "rp.q.traits"], ["qVoice", "rp.q.voice"], ["qScene", "rp.q.scene"],
    ["wCurrency", "rp.wallet.currency"], ["wBalance", "rp.wallet.balance"], ["wItems", "rp.wallet.items"],
    ["webTitle", "rp.web.title"], ["webUrl", "rp.web.url"],
    ["metaTags", "rp.meta.tags"], ["metaAuthor", "rp.meta.author"], ["metaSummary", "rp.meta.summary"],
    ["metaDetailHtml", "rp.meta.detailHtml"],
    ["sTitle", "starter.title"], ["sSubtitle", "starter.subtitle"],
    ["dBgType", "starter.design.bgType"], ["dBgColor", "starter.design.bgColor"],
    ["dBgGradient", "starter.design.bgGradient"], ["dBgImage", "starter.design.bgImage"],
    ["dAccent", "starter.design.accent"], ["dFontFamily", "starter.design.fontFamily"],
    ["dFontSize", "starter.design.fontSize"], ["dRadius", "starter.design.radius"],
    ["dSpacing", "starter.design.spacing"], ["dContentWidth", "starter.design.contentWidth"],
    ["dColumns", "starter.design.columns"], ["dAlign", "starter.design.align"],
    ["dBtnStyle", "starter.design.btnStyle"], ["dPortraitUrl", "starter.design.portraitUrl"],
    ["dCardBg", "starter.design.cardBg"],
    ["sRoles", "starter.roles"], ["sCompanions", "starter.companions"], ["sTraits", "starter.traits"],
    ["sTraitCount", "starter.traitCount"], ["sResultNote", "starter.resultNote"],
    ["cCustomCss", "starter.customCss"], ["cCustomHtml", "starter.customHtml"],
    ["cCustomJs", "starter.customJs"], ["cCustomHead", "starter.customHead"],
    ["cBodyHtml", "starter.bodyHtml"], ["cSourceHtml", "starter.sourceHtml"]
  ];

  var CHECK_BINDS = [
    ["rpNarratorOn", "rp.narratorOn"], ["rpStatusOn", "rp.statusOn"],
    ["rpGroupAiEnabled", "rp.groupAiEnabled"],
    ["dynEnabled", "dynamic.enabled"], ["dynAuto", "dynamic.auto"]
  ];

  var SELECT_BINDS = [
    ["dynMode", "dynamic.mode"], ["dynMetric", "dynamic.metric"]
  ];

  function readField(id, path) {
    var el = $(id);
    if (!el) return;
    if (path === "tags" || path === "rp.meta.tags") { setPath(state, path, splitTags(el.value)); return; }
    if (path === "starter.roles" || path === "starter.companions" || path === "starter.traits" ||
        path === "rp.wallet.items") { setPath(state, path, splitLines(el.value)); return; }
    if (path === "rp.wallet.balance" || path === "starter.traitCount" ||
        path === "starter.design.fontSize" || path === "starter.design.radius" ||
        path === "starter.design.spacing" || path === "starter.design.contentWidth") {
      setPath(state, path, Number(el.value) || 0); return;
    }
    setPath(state, path, el.value);
  }

  function writeField(id, path) {
    var el = $(id);
    if (!el) return;
    var val = getPath(state, path);
    if (path === "tags" || path === "rp.meta.tags") el.value = (val || []).join(", ");
    else if (path === "starter.roles" || path === "starter.companions" || path === "starter.traits" ||
             path === "rp.wallet.items") el.value = (val || []).join("\n");
    else el.value = val == null ? "" : val;
  }

  function readForm() {
    TEXT_BINDS.forEach(function (b) { readField(b[0], b[1]); });
    CHECK_BINDS.forEach(function (b) { var el = $(b[0]); if (el) setPath(state, b[1], el.checked); });
    SELECT_BINDS.forEach(function (b) { var el = $(b[0]); if (el) setPath(state, b[1], el.value); });
  }

  function writeForm() {
    TEXT_BINDS.forEach(function (b) { writeField(b[0], b[1]); });
    CHECK_BINDS.forEach(function (b) { var el = $(b[0]); if (el) el.checked = !!getPath(state, b[1]); });
    SELECT_BINDS.forEach(function (b) { var el = $(b[0]); if (el) el.value = String(getPath(state, b[1]) || ""); });
  }

  /* ---------------- AI 槽位投影契约 ---------------- */

  // 有效槽位判定：name/avatar/prompt 任一去空白非空即有效；persona 作为旧数据别名兼容。
  function slotValid(s) {
    if (!s || typeof s !== "object") return false;
    return !!(String(s.name || "").trim() || String(s.avatar || "").trim() ||
      String(s.prompt || "").trim() || String(s.persona || "").trim());
  }

  // 归一化槽位数组：容忍非数组 / 异常字段，只保留对象并裁剪为标准字段，过滤空白槽。
  function normalizeSlots(arr) {
    if (!Array.isArray(arr)) return [];
    return arr.filter(function (s) { return s && typeof s === "object"; }).map(function (s) {
      return {
        name: String(s.name || "").trim(),
        avatar: String(s.avatar || "").trim(),
        prompt: String(s.prompt || "").trim(),
        persona: String(s.persona || "").trim()
      };
    }).filter(slotValid);
  }

  /*
   * 保存 / 导出活动投影：
   * 关闭：groupAiEnabled=false、活动 ais=[]、aiCount=1、extraAiCount=0，原槽位完整进 aisDraft。
   * 开启：groupAiEnabled=true、ais=有效槽位、aiCount=1+有效槽位数，aisDraft 同步保留；
   *       活动槽为空而草稿非空时，以草稿回填活动槽（与导入口径一致）。
   */
  function projectRp() {
    var rp = state.rp;
    var current = normalizeSlots(rp.ais);
    var draft = normalizeSlots(rp.aisDraft);
    if (!rp.groupAiEnabled) {
      rp.aisDraft = current.length ? current : draft;
      rp.ais = [];
      rp.aiCount = 1;
      rp.extraAiCount = 0;
    } else {
      var valid = current.length ? current : draft;
      rp.aisDraft = valid.length ? valid : draft;
      rp.ais = valid;
      rp.aiCount = 1 + valid.length;
      rp.extraAiCount = valid.length;
    }
    return rp;
  }

  // 旧数据 / 本地草稿归一化迁移：统一 ais/aisDraft/aiCount 口径，容忍字符串计数与非数组字段。
  function migrateRp(imported) {
    var rp = defaultRp();
    if (imported && typeof imported === "object") {
      Object.assign(rp, imported);
      rp.q = Object.assign(defaultRp().q, imported.q || {});
      rp.theme = Object.assign(defaultRp().theme, imported.theme || {});
      rp.wallet = Object.assign(defaultRp().wallet, imported.wallet || {});
      rp.setup = Object.assign(defaultRp().setup, imported.setup || {});
      rp.web = Object.assign(defaultRp().web, imported.web || {});
      rp.meta = Object.assign(defaultRp().meta, imported.meta || {});
      rp.userProfile = Object.assign(defaultRp().userProfile, imported.userProfile || {});
    }
    var legacyCount = Number(rp.aiCount);
    if (!isFinite(legacyCount)) legacyCount = 0;
    var legacyAis = normalizeSlots(rp.ais);
    var draftAis = normalizeSlots(rp.aisDraft);
    if (!legacyAis.length && draftAis.length) legacyAis = draftAis;
    var hasValid = legacyAis.some(slotValid);
    var hasExplicit = imported && Object.prototype.hasOwnProperty.call(imported, "groupAiEnabled");
    rp.groupAiEnabled = hasExplicit ? !!rp.groupAiEnabled : (legacyCount > 1 || hasValid);
    rp.aisDraft = legacyAis;
    rp.ais = rp.groupAiEnabled ? legacyAis : [];
    rp.extraAiCount = rp.groupAiEnabled ? rp.ais.length : 0;
    rp.aiCount = rp.groupAiEnabled ? 1 + rp.ais.length : 1;
    return rp;
  }

  function syncAiPanel() {
    var on = !!(state.rp.groupAiEnabled);
    var panel = $("aisPanel");
    if (panel) panel.classList.toggle("cr-hidden", !on);
    var note = $("aisNote");
    if (note) note.classList.toggle("cr-hidden", on);
    var count = $("rpAiCount");
    if (count) count.value = on ? state.rp.aiCount : 1;
  }

  /* ---------------- 动态列表编辑器 ---------------- */

  function fieldInput(item, prop, label, type, placeholder, value, opts) {
    var wrap = document.createElement("label");
    wrap.className = "cr-field";
    var lab = document.createElement("span");
    lab.textContent = label;
    var inp;
    if (type === "textarea") {
      inp = document.createElement("textarea");
      inp.rows = 2;
    } else if (type === "select") {
      inp = document.createElement("select");
      (opts || []).forEach(function (o) {
        var opt = document.createElement("option");
        opt.value = o; opt.textContent = o;
        inp.appendChild(opt);
      });
    } else {
      inp = document.createElement("input");
      inp.type = type || "text";
    }
    inp.value = value == null ? "" : value;
    inp.placeholder = placeholder || "";
    inp.addEventListener("input", function () {
      item[prop] = type === "number" ? (Number(inp.value) || 0) : inp.value;
      schedulePreview();
    });
    wrap.appendChild(lab); wrap.appendChild(inp);
    return wrap;
  }

  var LIST_DEFS = {
    worldbook: {
      container: "wbList", listPath: "worldbook",
      fields: [
        { prop: "title", label: "标题", type: "text", placeholder: "条目标题" },
        { prop: "keys", label: "关键词（空格分隔）", type: "text", placeholder: "灯塔 雾笛 潮汐" },
        { prop: "position", label: "注入位置", type: "select", opts: ["before", "after", "append"] },
        { prop: "priority", label: "优先级", type: "number", placeholder: "5" },
        { prop: "content", label: "正文", type: "textarea", placeholder: "条目设定内容…" }
      ],
      enable: "enabled"
    },
    ais: {
      container: "aisList", listPath: "rp.ais",
      fields: [
        { prop: "name", label: "槽位名称", type: "text", placeholder: "角色名" },
        { prop: "avatar", label: "头像 URL（可空）", type: "text", placeholder: "https://…" },
        { prop: "prompt", label: "槽位提示词", type: "textarea", placeholder: "身份、性格、与玩家关系…" }
      ]
    },
    directives: {
      container: "dirList", listPath: "rp.directives",
      fields: [{ prop: "text", label: "规则内容", type: "textarea", placeholder: "保持在故事内，不跳出角色…" }]
    },
    stats: {
      container: "statsList", listPath: "rp.stats",
      fields: [
        { prop: "label", label: "属性名", type: "text", placeholder: "精神" },
        { prop: "value", label: "当前值", type: "number", placeholder: "7" },
        { prop: "max", label: "上限", type: "number", placeholder: "10" }
      ]
    },
    quests: {
      container: "questList", listPath: "rp.quests",
      fields: [
        { prop: "title", label: "任务标题", type: "text", placeholder: "任务名" },
        { prop: "desc", label: "任务说明", type: "textarea", placeholder: "要做什么…" }
      ],
      enable: "done", enableLabel: "已完成"
    },
    scenarios: {
      container: "scenarioList", listPath: "rp.scenarios",
      fields: [
        { prop: "title", label: "场景名", type: "text", placeholder: "场景名" },
        { prop: "desc", label: "场景描述", type: "textarea", placeholder: "画面与氛围…" },
        { prop: "place", label: "地点", type: "text", placeholder: "位置" }
      ]
    },
    setupFields: {
      container: "setupFieldsList", listPath: "rp.setup.fields",
      fields: [
        { prop: "key", label: "字段键", type: "text", placeholder: "name" },
        { prop: "label", label: "显示名", type: "text", placeholder: "称呼" },
        { prop: "type", label: "类型", type: "select", opts: ["text", "number", "textarea", "select"] },
        { prop: "hint", label: "提示", type: "text", placeholder: "占位提示" }
      ]
    },
    stages: {
      container: "stageList", listPath: "dynamic.stages",
      fields: [
        { prop: "from", label: "起始回合 from", type: "number", placeholder: "0" },
        { prop: "name", label: "阶段名", type: "text", placeholder: "首夜值班" },
        { prop: "keys", label: "触发关键词（空格分隔）", type: "text", placeholder: "值班 夜雾 航标灯" },
        { prop: "persona", label: "阶段 persona", type: "textarea", placeholder: "该阶段角色口径…" },
        { prop: "world", label: "阶段 world", type: "textarea", placeholder: "该阶段场景…" },
        { prop: "prompt", label: "阶段 prompt", type: "textarea", placeholder: "该阶段叙述要求…" },
        { prop: "pre", label: "前置 pre", type: "textarea", placeholder: "进入前追加（可空）" },
        { prop: "post", label: "后置 post", type: "textarea", placeholder: "退出后追加（可空）" }
      ],
      enable: "enabled"
    },
    regex: {
      container: "regexList", listPath: "regex_replaces",
      fields: [
        { prop: "group", label: "分组（可空）", type: "text", placeholder: "分组名" },
        { prop: "title", label: "标题", type: "text", placeholder: "状态面板" },
        { prop: "match_regex", label: "匹配正则", type: "text", placeholder: "(?:<|&lt;)status_panel(?:>|&gt;)…" },
        { prop: "replace_text", label: "替换模板", type: "textarea", placeholder: "<details class=\"dxg-status\" open>…$1…</details>" },
        { prop: "scope", label: "作用域 scope", type: "number", placeholder: "10" }
      ],
      enable: "is_enable", enableLabel: "启用",
      extra: [{ prop: "is_only_render", label: "仅渲染 is_only_render", type: "checkbox" }]
    },
    starterFields: {
      container: "starterFieldsList", listPath: "starter.fields",
      fields: [
        { prop: "key", label: "字段键", type: "text", placeholder: "name" },
        { prop: "label", label: "显示名", type: "text", placeholder: "称呼" },
        { prop: "type", label: "类型", type: "select", opts: ["text", "number", "textarea", "select"] },
        { prop: "hint", label: "提示", type: "text", placeholder: "占位提示" }
      ]
    }
  };

  function renderList(defKey) {
    var def = LIST_DEFS[defKey];
    var box = $(def.container);
    if (!box) return;
    box.innerHTML = "";
    var list = getPath(state, def.listPath) || [];
    list.forEach(function (item, idx) {
      var row = document.createElement("div");
      row.className = "cr-row-card";
      var head = document.createElement("div");
      head.className = "cr-row-head";
      var title = document.createElement("span");
      title.className = "cr-row-title";
      title.textContent = (def.fields[0].label || "条目") + " " + (idx + 1);
      var acts = document.createElement("span");
      acts.className = "cr-row-acts";

      function actBtn(label, fn) {
        var b = document.createElement("button");
        b.type = "button"; b.className = "mini-btn"; b.textContent = label;
        b.onclick = function () { fn(); renderList(defKey); schedulePreview(); };
        acts.appendChild(b);
      }
      actBtn("↑", function () { if (idx > 0) { list.splice(idx - 1, 0, list.splice(idx, 1)[0]); } });
      actBtn("↓", function () { if (idx < list.length - 1) { list.splice(idx + 1, 0, list.splice(idx, 1)[0]); } });
      actBtn("✕", function () { list.splice(idx, 1); });

      if (def.enable) {
        var chk = document.createElement("label");
        chk.className = "cr-row-toggle";
        var ci = document.createElement("input");
        ci.type = "checkbox"; ci.checked = !!item[def.enable];
        ci.onchange = function () { item[def.enable] = ci.checked; schedulePreview(); };
        var ct = document.createElement("span");
        ct.textContent = def.enableLabel || "启用";
        chk.appendChild(ci); chk.appendChild(ct);
        acts.appendChild(chk);
      }

      head.appendChild(title); head.appendChild(acts);
      row.appendChild(head);

      var body = document.createElement("div");
      body.className = "cr-row-body";
      def.fields.forEach(function (f) { body.appendChild(fieldInput(item, f.prop, f.label, f.type, f.placeholder, item[f.prop], f.opts)); });
      (def.extra || []).forEach(function (f) {
        if (f.type !== "checkbox") return;
        var lab = document.createElement("label");
        lab.className = "cr-row-toggle";
        var ci = document.createElement("input");
        ci.type = "checkbox"; ci.checked = !!item[f.prop];
        ci.onchange = function () { item[f.prop] = ci.checked; schedulePreview(); };
        var ct = document.createElement("span"); ct.textContent = f.label;
        lab.appendChild(ci); lab.appendChild(ct); body.appendChild(lab);
      });
      row.appendChild(body);
      box.appendChild(row);
    });
  }

  function renderAltList() {
    var box = $("altList");
    if (!box) return;
    ensureCharacter();
    var list = state.character.alternateGreetings;
    box.innerHTML = "";
    list.forEach(function (text, idx) {
      var row = document.createElement("div");
      row.className = "cr-row-card cr-alt-card";
      row.dataset.altIndex = String(idx);
      var head = document.createElement("div");
      head.className = "cr-row-head";
      var title = document.createElement("span");
      title.className = "cr-row-title";
      title.textContent = "备选开场白 " + (idx + 1);
      var acts = document.createElement("span");
      acts.className = "cr-row-acts";
      function actBtn(label, fn, title) {
        var b = document.createElement("button");
        b.type = "button"; b.className = "mini-btn"; b.textContent = label;
        if (title) b.title = title;
        b.onclick = function () { fn(); renderAltList(); schedulePreview(); };
        acts.appendChild(b);
      }
      actBtn("↑", function () { if (idx > 0) { list.splice(idx - 1, 0, list.splice(idx, 1)[0]); } }, "上移");
      actBtn("↓", function () { if (idx < list.length - 1) { list.splice(idx + 1, 0, list.splice(idx, 1)[0]); } }, "下移");
      actBtn("✕", function () { list.splice(idx, 1); }, "删除这条备选开场白");
      head.appendChild(title); head.appendChild(acts);
      row.appendChild(head);
      var ta = document.createElement("textarea");
      ta.className = "cr-alt-input";
      ta.rows = 4;
      ta.placeholder = "第 " + (idx + 1) + " 条备选开场白正文（可含 --- 分隔线，不会被拆条）";
      ta.value = text == null ? "" : String(text);
      ta.setAttribute("aria-label", "备选开场白 " + (idx + 1));
      ta.addEventListener("input", function () {
        if (!Array.isArray(state.character.alternateGreetings)) state.character.alternateGreetings = [];
        state.character.alternateGreetings[idx] = ta.value;
        schedulePreview();
      });
      row.appendChild(ta);
      box.appendChild(row);
    });
    if (!list.length) {
      var empty = document.createElement("p");
      empty.className = "cr-hint cr-alt-empty";
      empty.textContent = "暂无备选开场白；点击上方「＋ 备选开场白」添加。";
      box.appendChild(empty);
    }
  }

  function renderAllLists() {
    Object.keys(LIST_DEFS).forEach(renderList);
    renderAltList();
  }

  /* 正则常用模板 */
  var REGEX_TEMPLATES = [
    {
      title: "状态面板",
      match_regex: "(?:\\\\?<|&lt;)status_panel(?:>|&gt;)\\s*([\\s\\S]*?)\\s*(?:\\\\?<|&lt;)\\/status_panel(?:>|&gt;)",
      replace_text: '<details class="dxg-status" open><summary><span>当前状态</span></summary><div class="dxg-panel-body">$1</div></details>'
    },
    {
      title: "特质分组",
      match_regex: '(?:\\\\?<|&lt;)trait_group\\s+t=(?:\\"|&quot;)([^"<>\\\\"]+)(?:\\"|&quot;)(?:>|&gt;)([\\s\\S]*?)(?:\\\\?<|&lt;)\\/trait_group(?:>|&gt;)',
      replace_text: '<section class="dxg-trait-group" data-title="$1"><div class="dxg-group-title">$1</div><div class="dxg-group-body">$2</div></section>'
    },
    {
      title: "备忘折叠",
      match_regex: "(?:\\\\?<|&lt;)memo(?:>|&gt;)\\s*([\\s\\S]*?)\\s*(?:\\\\?<|&lt;)\\/memo(?:>|&gt;)",
      replace_text: '<details class="dxg-memo"><summary><span>备忘</span></summary><div class="dxg-panel-body">$1</div></details>'
    }
  ];

  function renderRegexTemplates() {
    var row = $("regexTplRow");
    if (!row) return;
    row.innerHTML = "";
    REGEX_TEMPLATES.forEach(function (t) {
      var b = document.createElement("button");
      b.type = "button"; b.className = "btn tpl-btn"; b.textContent = "填入：" + t.title;
      b.onclick = function () {
        state.regex_replaces.push({
          group: "", title: t.title, match_regex: t.match_regex, replace_text: t.replace_text,
          scope: 10, is_enable: true, is_only_render: true
        });
        renderList("regex"); schedulePreview();
      };
      row.appendChild(b);
    });
  }

  /* ---------------- 独立世界书库 / 书库 Agent 互通 ---------------- */

  var worldbookLibCache = [];
  var worldbookLibLoaded = false;

  function wbEntryForCreator(w) {
    w = w || {};
    var pos = (w.position === "after" || w.position === "append" || w.position === "before") ? w.position : "before";
    var pr = Number(w.priority);
    return {
      title: String(w.title || "").trim(),
      keys: Array.isArray(w.keys) ? w.keys.join(" ") : String(w.keys || ""),
      content: String(w.content || ""),
      enabled: w.enabled !== false,
      priority: isFinite(pr) ? pr : 5,
      position: pos
    };
  }
  function wbEntryForLibrary(w) {
    w = w || {};
    var pos = (w.position === "after" || w.position === "append" || w.position === "before") ? w.position : "before";
    var pr = Number(w.priority);
    return {
      title: String(w.title || "").trim(),
      keys: Array.isArray(w.keys) ? w.keys.slice() : String(w.keys || ""),
      content: String(w.content || ""),
      enabled: w.enabled !== false,
      priority: isFinite(pr) ? pr : 5,
      position: pos
    };
  }
  function setWbLibraryStatus(msg, isErr) {
    var el = $("wbLibraryStatus");
    if (!el) return;
    el.textContent = msg || "";
    el.style.color = isErr ? "#a14c45" : "";
  }
  var pendingBindWorldbookId = "";
  function currentCardId() {
    var cid = String((state && state.cardId) || "").trim();
    return /^[A-Za-z0-9._-]{1,120}$/.test(cid) ? cid : "";
  }
  function refreshWbLibraryCacheItem(updated) {
    if (!updated || !updated.id) return;
    for (var i = 0; i < worldbookLibCache.length; i++) {
      if (String(worldbookLibCache[i].id) === String(updated.id)) {
        worldbookLibCache[i] = Object.assign({}, worldbookLibCache[i], updated);
        return;
      }
    }
  }
  async function updateWorldbookBinding(book, cardId, unbind) {
    if (!book || !book.id) throw new Error("世界书尚未入库");
    var current = Array.isArray(book.boundCardIds) ? book.boundCardIds.map(String) : [];
    var next = unbind
      ? current.filter(function (x) { return x !== String(cardId); })
      : (current.indexOf(String(cardId)) >= 0 ? current : current.concat([String(cardId)]));
    if (next.length === current.length && next.every(function (x, i) { return x === current[i]; })) {
      return book;
    }
    var payload = {
      id: book.id,
      title: book.title || "未命名世界书",
      description: book.description || "",
      tags: Array.isArray(book.tags) ? book.tags.slice() : [],
      entries: (Array.isArray(book.entries) ? book.entries : []).map(wbEntryForLibrary),
      boundCardIds: next,
      source: book.source || ""
    };
    var r = await fetch("/api/worldbooks", {
      method: "POST", credentials: "same-origin",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload)
    });
    var j = await r.json();
    if (!r.ok || !j || !j.ok) throw new Error((j && j.error) || ("HTTP " + r.status));
    var item = (j.item && typeof j.item === "object") ? j.item : Object.assign({}, book, { boundCardIds: next });
    book.boundCardIds = Array.isArray(item.boundCardIds) ? item.boundCardIds.slice() : next;
    book.boundCards = Array.isArray(item.boundCards) ? item.boundCards.slice() : [];
    refreshWbLibraryCacheItem(item);
    refreshWbLibraryOptions(book.id);
    return item;
  }
  function syncAppliedBookBinding(book, baseMsg) {
    var cid = currentCardId();
    if (!cid) {
      setWbLibraryStatus(baseMsg + " 当前草稿尚未保存为角色卡，未记录绑定；保存角色卡后可到世界书库页绑定。", false);
      return;
    }
    if (!book || !book.id) {
      setWbLibraryStatus(baseMsg + " 该世界书尚未保存到世界书库，未记录绑定。", false);
      return;
    }
    var doUnbind = !!($("wbLibraryUnbind") && $("wbLibraryUnbind").checked);
    updateWorldbookBinding(book, cid, doUnbind).then(function () {
      setWbLibraryStatus(baseMsg + (doUnbind ? " 已解除当前角色卡与该世界书的绑定。" : " 已记录当前角色卡绑定。"), false);
    }).catch(function (e) {
      setWbLibraryStatus(baseMsg + " 绑定记录失败：" + e.message, true);
    });
  }
  async function syncCreatorSavedWorldbookBinding(cardId) {
    var wid = pendingBindWorldbookId;
    pendingBindWorldbookId = "";
    if (!wid || !cardId) return;
    try {
      var r = await fetch("/api/worldbooks/" + encodeURIComponent(wid), { credentials: "same-origin", cache: "no-store" });
      var j = await r.json();
      if (!r.ok || !j || !j.ok || !j.item) throw new Error((j && j.error) || ("HTTP " + r.status));
      await updateWorldbookBinding(j.item, cardId, false);
      refreshWbLibraryCacheItem(j.item);
      setWbLibraryStatus("已将当前角色卡绑定到刚另存的世界书。", false);
    } catch (e) {
      setWbLibraryStatus("补记世界书绑定失败：" + e.message, true);
    }
  }
  function refreshWbLibraryOptions(selectedId) {
    var sel = $("wbLibrarySelect");
    if (!sel) return;
    var keep = selectedId || sel.value || "";
    sel.innerHTML = "";
    var o0 = document.createElement("option");
    o0.value = ""; o0.textContent = worldbookLibCache.length ? "选择独立世界书库…" : "（世界书库为空）";
    sel.appendChild(o0);
    worldbookLibCache.forEach(function (b) {
      var op = document.createElement("option");
      op.value = b.id;
      var cnt = Array.isArray(b.entries) ? b.entries.length : Number(b.entryCount || 0);
      op.textContent = String(b.title || "未命名世界书") + "（" + cnt + " 条）";
      sel.appendChild(op);
    });
    if (keep && worldbookLibCache.some(function (b) { return b.id === keep; })) sel.value = keep;
  }
  async function loadWorldbookLibrary(selectedId) {
    if (isOffline) return;
    try {
      var r = await fetch("/api/worldbooks", { credentials: "same-origin", cache: "no-store" });
      var j = await r.json();
      if (!r.ok || !j || !j.ok) throw new Error((j && j.error) || ("HTTP " + r.status));
      worldbookLibCache = Array.isArray(j.items) ? j.items : [];
      worldbookLibLoaded = true;
      refreshWbLibraryOptions(selectedId);
    } catch (e) {
      setWbLibraryStatus("读取独立世界书库失败：" + e.message, true);
    }
  }
  function applyWorldbookEntries(book, replace) {
    if (!book || !Array.isArray(book.entries)) return false;
    var incoming = book.entries.map(wbEntryForCreator);
    if (replace) {
      state.worldbook = incoming;
    } else {
      if (!Array.isArray(state.worldbook)) state.worldbook = [];
      var seen = Object.create(null);
      state.worldbook.forEach(function (w) {
        seen[String(w.title || "").trim() + "\u0000" + String(w.keys || "").trim() + "\u0000" + String(w.content || "")] = true;
      });
      incoming.forEach(function (w) {
        var key = String(w.title || "").trim() + "\u0000" + String(w.keys || "").trim() + "\u0000" + String(w.content || "");
        if (!seen[key]) { seen[key] = true; state.worldbook.push(w); }
      });
    }
    renderList("worldbook");
    schedulePreview();
    var baseMsg = (replace ? "已替换为独立世界书《" : "已合并独立世界书《") + String(book.title || "未命名世界书") + "》共 " + incoming.length + " 条。";
    setWbLibraryStatus(baseMsg, false);
    if (book.id) { syncAppliedBookBinding(book, baseMsg); }
    return true;
  }
  function selectedWorldbookBook() {
    var sel = $("wbLibrarySelect");
    var id = sel ? sel.value : "";
    if (!id) return null;
    return worldbookLibCache.find(function (b) { return String(b.id) === String(id); }) || null;
  }
  function applySelectedWorldbook(replace) {
    var book = selectedWorldbookBook();
    if (!book) { setWbLibraryStatus("请先选择一本独立世界书。", true); return; }
    var msg = replace
      ? "将用独立世界书《" + (book.title || "未命名世界书") + "》替换当前草稿的全部世界书条目，是否继续？"
      : "将把独立世界书《" + (book.title || "未命名世界书") + "》的条目合并追加到当前草稿（重复条目不重复添加），是否继续？";
    if (!confirm(msg)) return;
    applyWorldbookEntries(book, replace);
  }
  async function saveCurrentWorldbookToLibrary() {
    if (isOffline) { setWbLibraryStatus("离线页面不能写入独立世界书库。", true); return; }
    readForm();
    var entries = (state.worldbook || []).map(wbEntryForLibrary).filter(function (w) {
      return w.title || w.content;
    });
    if (!entries.length) { setWbLibraryStatus("当前草稿没有可保存的世界书条目。", true); return; }
    var titleEl = $("wbLibraryTitle");
    var title = (titleEl && titleEl.value.trim()) || ((String(state.name || "").trim() ? String(state.name).trim() + " · 世界书" : "草稿世界书"));
    var cid = currentCardId();
    var doUnbind = !!($("wbLibraryUnbind") && $("wbLibraryUnbind").checked);
    var boundIds = (cid && !doUnbind) ? [cid] : [];
    try {
      var r = await fetch("/api/worldbooks", {
        method: "POST", credentials: "same-origin",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          title: title, description: "来自角色卡制作器草稿", tags: [],
          entries: entries, boundCardIds: boundIds, source: "creator"
        })
      });
      var j = await r.json();
      if (!r.ok || !j || !j.ok) throw new Error((j && j.error) || ("HTTP " + r.status));
      await loadWorldbookLibrary(j.item && j.item.id);
      if (titleEl) titleEl.value = "";
      if (j.item && j.item.id) refreshWbLibraryCacheItem(j.item);
      if (cid && !doUnbind) {
        setWbLibraryStatus("已另存到独立世界书库：" + ((j.item && j.item.title) || title) + "（" + entries.length + " 条），已记录当前角色卡绑定。", false);
      } else if (cid && doUnbind) {
        setWbLibraryStatus("已另存到独立世界书库：" + ((j.item && j.item.title) || title) + "（" + entries.length + " 条），按勾选未绑定当前角色卡。", false);
      } else {
        pendingBindWorldbookId = String((j.item && j.item.id) || "");
        setWbLibraryStatus("已另存到独立世界书库：" + ((j.item && j.item.title) || title) + "（" + entries.length + " 条）。当前草稿尚未保存为角色卡，保存后将自动补记绑定。", false);
      }
    } catch (e) {
      setWbLibraryStatus("另存世界书失败：" + e.message, true);
    }
  }
  function consumePendingWorldbook() {
    var q = "";
    try { q = new URLSearchParams(location.search).get("applyWorldbook") || ""; } catch (e) {}
    if (q !== "1") return;
    var raw = null;
    try { raw = localStorage.getItem(WORLDBOOK_APPLY_KEY); } catch (e) { raw = null; }
    if (!raw) return;
    try { localStorage.removeItem(WORLDBOOK_APPLY_KEY); } catch (e) {}
    try {
      var obj = JSON.parse(raw);
      var book = obj && obj.book;
      if (!book || !Array.isArray(book.entries)) return;
      var replace = confirm("检测到待套用的独立世界书《" + String(book.title || "未命名世界书") + "》。\n点击“确定”替换当前世界书；点击“取消”改为合并追加。");
      applyWorldbookEntries(book, replace);
    } catch (e) {
      setWbLibraryStatus("待套用世界书读取失败：" + e.message, true);
    }
  }

  function getAgentDraft() {
    readForm();
    var ch = ensureCharacter();
    return {
      name: state.name || "", author: state.author || "", summary: state.summary || "",
      tags: Array.isArray(state.tags) ? state.tags.slice() : splitTags(state.tags || ""),
      prompt: ch.prompt || "", personality: ch.personality || "", scenario: ch.scenario || "",
      systemPrompt: ch.systemPrompt || "", exampleDialogues: ch.exampleDialogues || "",
      postHistoryInstructions: ch.postHistoryInstructions || "", opening: ch.opening || "",
      alternateGreetings: normalizeAlternateGreetings(ch.alternateGreetings, ch.opening),
      worldbook: (state.worldbook || []).map(wbEntryForLibrary)
    };
  }
  function applyAgentDraft(draft) {
    if (!draft || typeof draft !== "object") throw new Error("Agent 草稿格式不正确");
    readForm();
    var base = defaultState();
    state.name = String(draft.name || "").trim() || String(state.name || "").trim() || "未命名草稿";
    state.author = String(draft.author || "").trim() || "本地制作";
    state.summary = String(draft.summary || "");
    state.tags = Array.isArray(draft.tags) ? draft.tags.map(function (x) { return String(x).trim(); }).filter(Boolean).slice(0, 30)
      : splitTags(draft.tags || "");
    var opening = String(draft.opening || "");
    state.character = Object.assign(base.character, {
      prompt: String(draft.prompt || ""),
      personality: String(draft.personality || ""),
      scenario: String(draft.scenario || ""),
      systemPrompt: String(draft.systemPrompt || ""),
      exampleDialogues: String(draft.exampleDialogues || ""),
      postHistoryInstructions: String(draft.postHistoryInstructions || ""),
      opening: opening,
      alternateGreetings: normalizeAlternateGreetings(draft.alternateGreetings, opening)
    });
    var wb = Array.isArray(draft.worldbook) ? draft.worldbook : [];
    state.worldbook = wb.map(wbEntryForCreator);
    state.rp.alternateGreetings = state.character.alternateGreetings.slice();
    // Agent 草稿是新来源：清掉旧来源快照，避免旧 raw 的未知字段盖住新草稿。
    state.__sourceEnvelope = null;
    state.__sourceMod = null;
    writeForm();
    renderAllLists();
    syncAiPanel();
    refreshPreview();
    showResult("ok", "已载入 Agent 草稿：" + escHtml(state.name));
    return true;
  }
  function consumePendingAgentDraft() {
    var q = "";
    try { q = new URLSearchParams(location.search).get("agentDraft") || ""; } catch (e) {}
    if (q !== "1") return;
    var raw = null;
    try { raw = localStorage.getItem(AGENT_DRAFT_KEY); } catch (e) { raw = null; }
    if (!raw) return;
    try {
      var obj = JSON.parse(raw);
      var draft = obj && obj.draft;
      if (!draft || typeof draft !== "object") { localStorage.removeItem(AGENT_DRAFT_KEY); return; }
      if (!confirm("检测到书库 Agent 草稿《" + String(draft.name || "未命名草稿") + "》。\n是否载入制作器并覆盖当前表单？")) return;
      try { localStorage.removeItem(AGENT_DRAFT_KEY); } catch (e) {}
      applyAgentDraft(draft);
    } catch (e) {
      showResult("err", "待载入 Agent 草稿失败：" + escHtml(e.message));
    }
  }

  /* ---------------- 预览 ---------------- */

  var previewTimer = null;
  function refreshPreview() {
    readForm();
    var base = {
      name: state.name, summary: state.summary, tags: state.tags,
      prompt: state.character.prompt, worldbook: worldbookText(), opening: state.character.opening
    };
    var view = DIYAIStarterGenerator.buildCard(state.starter, base);
    DIYAIStarter.mountStarter($("starterHost"), view, {
      onOpening: function (text) { $("fOpeningLive").value = text || ""; },
      onError: function (msg) { showResult("err", "自定义 JS 报错：" + escHtml(msg)); }
    });
    updateSourceBanner();
    $("previewState").textContent = "已生成";
    $("previewState").className = "cr-state ok";
    saveDraft();
  }
  function schedulePreview() {
    clearTimeout(previewTimer);
    previewTimer = setTimeout(refreshPreview, 350);
  }

  /* 世界书纯文本（后端落库口径）；结构化条目另存导出 JSON。 */
  function worldbookText() {
    return state.worldbook
      .filter(function (w) { return w.enabled !== false; })
      .map(function (w) {
        var head = w.title || "条目";
        if (w.keys) head += "｜关键词：" + w.keys;
        return head + "\n" + (w.content || "");
      })
      .join("\n\n");
  }

  /* ---------------- 草稿持久化（localStorage） ---------------- */

  var draftTimer = null;
  function saveDraft() {
    clearTimeout(draftTimer);
    draftTimer = setTimeout(function () {
      try {
        projectRp(); // 草稿按投影契约保存：关闭态活动槽位进 aisDraft，活动 ais 为空
        localStorage.setItem(DRAFT_KEY, JSON.stringify(state));
      } catch (e) {}
    }, 250);
  }
  function restoreDraft() {
    try {
      var raw = localStorage.getItem(DRAFT_KEY);
      if (!raw) return false;
      var draft = JSON.parse(raw);
      if (!draft || typeof draft !== "object") return false;
      state = Object.assign(defaultState(), draft);
      state.character = Object.assign(defaultState().character, draft.character || {});
      state.character.alternateGreetings = normalizeAlternateGreetings(
        draft.character && draft.character.alternateGreetings, state.character.opening);
      // 本地草稿与导入走同一套归一化 / 迁移，避免字符串计数、非数组字段原样进入状态。
      state.rp = migrateRp(draft.rp || {});
      state.starter = Object.assign(DIYAIStarterGenerator.defaultConfig(), draft.starter || {});
      return true;
    } catch (e) { return false; }
  }
  function clearDraft() {
    try { localStorage.removeItem(DRAFT_KEY); } catch (e) {}
  }

  /* ---------------- 保存 / 导出 / 导入 ---------------- */

  function buildExportRaw() {
    readForm();
    var starter = state.starter;
    // 开局填写字段与 rp.setup.fields 保持同一份结构，避免两处分叉。
    state.rp.setup.fields = starter.fields;
    ensureCharacter();
    state.character.alternateGreetings = normalizeAlternateGreetings(
      state.character.alternateGreetings, state.character.opening);
    var alternateGreetings = state.character.alternateGreetings.slice();
    var rp = projectRp();
    rp.alternateGreetings = alternateGreetings.slice();
    state.rp.alternateGreetings = rp.alternateGreetings.slice();
    var summary = state.rp.meta.summary || state.summary;
    var tags = state.rp.meta.tags.length ? state.rp.meta.tags : state.tags;

    // 来源快照深拷贝：已知字段显式覆盖，快照中存在的未知/额外键原样保留，保证导入→导出往返不丢字段。
    var baseMod = state.__sourceMod ? clone(state.__sourceMod) : {};
    var baseRaw = state.__sourceEnvelope ? clone(state.__sourceEnvelope) : {};
    var baseChar = baseMod.character ? clone(baseMod.character) : {};
    var baseDynamic = baseMod.dynamic ? clone(baseMod.dynamic) : {};
    var baseRp = baseMod.rp ? clone(baseMod.rp) : {};

    var mod = Object.assign(baseMod, {
      id: state.cardId || starter.cardId,
      name: String(state.name || "").trim(),
      author: String(state.author || "").trim() || "本地制作",
      layer: "prompt",
      mode: "roleplay",
      image: state.rp.cover || "",
      prompt: state.character.prompt,
      opening: state.character.opening,
      character: Object.assign(baseChar, {
        personality: state.character.personality,
        scenario: state.character.scenario,
        systemPrompt: state.character.systemPrompt,
        exampleDialogues: state.character.exampleDialogues,
        postHistoryInstructions: state.character.postHistoryInstructions,
        opening: state.character.opening,
        alternateGreetings: alternateGreetings.slice()
      }),
      worldbook: state.worldbook.map(function (w) {
        return { title: w.title, keys: splitLines(w.keys), content: w.content, enabled: w.enabled !== false, priority: w.priority, position: w.position };
      }),
      content: state.rp.persona,
      rp: Object.assign(baseRp, rp),
      dynamic: Object.assign(baseDynamic, state.dynamic),
      regex_replaces: state.regex_replaces,
      interactiveStarter: {
        enabled: true,
        title: starter.title,
        html: DIYAIStarterGenerator.buildStarterHtml(starter),
        url: "",
        mode: "html",
        config: starter
      },
      summary: summary,
      tags: tags
    });
    return Object.assign(baseRaw, { app: "DIY-AI", type: "mods", schemaVersion: 2, exportedAt: Date.now(), mods: [mod] });
  }

  /*
   * 保存负载：完整 schemaVersion:2 mods 结构 + 顶层列表索引字段；
   * 顶层不重复发送 worldbook，使后端保留 mod 内结构化世界书数组。
   */
  function buildSavePayload() {
    var raw = buildExportRaw();
    var mod = raw.mods[0];
    return Object.assign({}, raw, {
      name: mod.name,
      author: mod.author,
      summary: mod.summary,
      tags: mod.tags,
      cover: mod.image,
      prompt: mod.prompt,
      opening: mod.opening,
      starter: {
        enabled: true,
        title: mod.interactiveStarter.title,
        html: mod.interactiveStarter.html,
        config: mod.interactiveStarter.config
      }
    });
  }

  function showResult(kind, msg) {
    var el = $("saveResult");
    el.hidden = false;
    el.className = "cr-save-result " + kind;
    el.innerHTML = msg;
  }

  var isOffline = (function () {
    return location.protocol === "file:";
  })();

  function currentHtml() {
    readForm();
    return DIYAIStarterGenerator.buildStarterHtml(state.starter);
  }

  /* ---- 完整源码模式状态条与归档备份 ---- */

  function sourceHtmlActive() {
    return !!(state.starter && String(state.starter.sourceHtml || "").trim());
  }

  function updateSourceBanner() {
    var banner = $("sourceModeBanner");
    if (!banner) return;
    banner.classList.toggle("cr-hidden", !sourceHtmlActive());
  }

  // 归档当前完整源码到 sourceHtmlBackup（随草稿 / 导出 JSON 保留，可恢复）。
  function backupSourceHtml() {
    if (sourceHtmlActive()) state.starter.sourceHtmlBackup = String(state.starter.sourceHtml);
  }

  // 切回分层 / 表单生成：先归档完整源码，再停用 sourceHtml，避免静默丢失。
  function activateLayerMode() {
    backupSourceHtml();
    state.starter.sourceHtml = "";
    writeForm();
    switchCodeTab("layer", { confirmed: true });
    refreshPreview();
  }

  var saving = false;
  function statusText(status) {
    if (status === 401 || status === 403) return "会话已失效，请刷新页面后重试（管理员登录态无效）。";
    if (status === 413) return "卡片内容过大，无法保存，请精简提示词/世界书后重试。";
    if (status === 500) return "服务端内部错误，请查看服务日志后重试。";
    if (status >= 500) return "服务端暂时不可用（" + status + "），请稍后重试。";
    return "保存失败（HTTP " + status + "）。";
  }

  function offlineSave() {
    var raw = buildExportRaw();
    var blob = new Blob([JSON.stringify(raw, null, 2)], { type: "application/json" });
    downloadBlob(blob, (state.name || "角色卡") + ".json");
    showResult("ok", "离线版不能直接写入书库：已导出 JSON，请在书库后台「导入 / 扫描」该文件入库。");
  }

  $("btnSave").onclick = function () {
    if (saving) return;
    var body = buildSavePayload();
    if (!body.name) { showResult("err", "名称不能为空，请先填写基本信息。"); return; }
    // file:// 或无后端环境：保存动作降级为下载 JSON，不发未捕获异常。
    if (isOffline) { offlineSave(); return; }
    saving = true;
    $("btnSave").disabled = true;
    showResult("", "正在保存…");
    var ctrl = new AbortController();
    var timer = setTimeout(function () { ctrl.abort(); }, 20000);
    fetch("/api/creator/card", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
      signal: ctrl.signal
    }).then(function (r) {
      return r.text().then(function (text) {
        var j = null;
        try { j = text ? JSON.parse(text) : null; } catch (e) { j = null; }
        if (!r.ok) {
          throw new Error(statusText(r.status) + (j && j.error ? " " + j.error : (text ? " " + text.slice(0, 120) : "")));
        }
        if (j && j.ok) return j;
        throw new Error((j && j.error) || "保存失败");
      });
    }).then(function (j) {
      var id = j.item.id;
      state.cardId = String(id || "");
      if (state.starter) { state.starter.cardId = state.cardId; }
      saveDraft();
      syncCreatorSavedWorldbookBinding(id);
      showResult("ok", "已保存到书库：" + escHtml(j.item.name) + "（ID " + escHtml(id) + "）。 " +
        '<a href="/site/index.html?app=' + encodeURIComponent(id) + '&tab=apps">打开详情 →</a>');
    }).catch(function (e) {
      var msg = /aborted/i.test(e.message) ? "保存超时（20 秒无响应），请检查服务后重试。" : "保存异常：" + escHtml(e.message);
      showResult("err", msg);
    }).finally(function () {
      clearTimeout(timer);
      saving = false;
      $("btnSave").disabled = false;
    });
  };

  function downloadBlob(blob, filename) {
    var a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    a.download = filename;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    setTimeout(function () { URL.revokeObjectURL(a.href); }, 1000);
  }

  $("btnExport").onclick = function () {
    var raw = buildExportRaw();
    var blob = new Blob([JSON.stringify(raw, null, 2)], { type: "application/json" });
    downloadBlob(blob, (state.name || "角色卡") + ".json");
  };

  $("btnExportHtml").onclick = function () {
    var html = currentHtml();
    var blob = new Blob([html], { type: "text/html;charset=utf-8" });
    downloadBlob(blob, (state.name || "开局器") + "-starter.html");
  };

  /* ---- 图片角色卡 PNG：导出后立刻回读校验 ---- */

  function eq(a, b) { return JSON.stringify(a === undefined ? null : a) === JSON.stringify(b === undefined ? null : b); }

  function verifyRoundTrip(origRaw, parsedEnvelope) {
    var problems = [];
    var A = origRaw.mods && origRaw.mods[0];
    var B = parsedEnvelope.mods && parsedEnvelope.mods[0];
    if (!A || !B) { problems.push("mods[0] 缺失"); return problems; }

    var scalarChecks = [
      ["name", A.name, B.name], ["author", A.author, B.author],
      ["tags", A.tags, B.tags], ["prompt", A.prompt, B.prompt],
      ["opening", A.opening, B.opening], ["summary", A.summary, B.summary],
      ["content", A.content, B.content]
    ];
    scalarChecks.forEach(function (c) {
      if (!eq(c[1], c[2])) problems.push("字段 " + c[0] + " 往返不一致");
    });

    var ca = A.character || {}, cb = B.character || {};
    ["personality", "scenario", "systemPrompt", "exampleDialogues", "postHistoryInstructions", "opening"].forEach(function (k) {
      if (!eq(ca[k], cb[k])) problems.push("character." + k + " 往返不一致");
    });
    if (!eq(ca.alternateGreetings || [], cb.alternateGreetings || [])) problems.push("character.alternateGreetings 往返不一致");

    var ra = A.rp || {}, rb = B.rp || {};
    if (!eq(ra.alternateGreetings || [], rb.alternateGreetings || [])) problems.push("rp.alternateGreetings 往返不一致");
    if (!eq(ra.cover, rb.cover)) problems.push("rp.cover 往返不一致");
    if (!eq((ra.ai || []).length, (rb.ai || []).length)) problems.push("AI 槽位数量往返不一致");
    if (!eq((ra.aisDraft || []).length, (rb.aisDraft || []).length)) problems.push("AI 草稿槽位数量往返不一致");
    if (!eq(ra.persona, rb.persona)) problems.push("rp.persona 往返不一致");

    var wa = Array.isArray(A.worldbook) ? A.worldbook : [], wb = Array.isArray(B.worldbook) ? B.worldbook : [];
    if (wa.length !== wb.length) problems.push("世界书条目数量往返不一致（" + wa.length + "→" + wb.length + "）");
    else wa.forEach(function (w, i) {
      if (!eq(w.title, wb[i].title) || !eq(w.keys, wb[i].keys) || !eq(w.content, wb[i].content)) problems.push("世界书第 " + (i + 1) + " 条往返不一致");
    });

    var da = A.dynamic || {}, db = B.dynamic || {};
    if (da.enabled !== db.enabled) problems.push("动态开关往返不一致");
    if (!eq(da.stages ? da.stages.length : 0, db.stages ? db.stages.length : 0)) problems.push("动态阶段数量往返不一致");

    if (!eq((A.regex_replaces || []).length, (B.regex_replaces || []).length)) problems.push("正则条目数量往返不一致");

    var sa = A.interactiveStarter || {}, sb = B.interactiveStarter || {};
    var caCfg = sa.config || {}, cbCfg = sb.config || {};
    ["title", "customHtml", "customCss", "customJs", "sourceHtml"].forEach(function (k) {
      if (!eq(caCfg[k], cbCfg[k])) problems.push("starter.config." + k + " 往返不一致");
    });
    if (!eq((caCfg.fields || []).length, (cbCfg.fields || []).length)) problems.push("starter 填写字段数量往返不一致");

    // 未知 / 额外字段：来源 mod 顶层每一个键都必须在解析结果中保留。
    Object.keys(A).forEach(function (k) {
      if (!(k in B)) problems.push("未知字段丢失：" + k);
    });
    return problems;
  }

  $("btnExportPng").onclick = async function () {
    var raw = buildExportRaw();
    if (!raw.mods[0].name) { showResult("err", "名称不能为空，请先填写基本信息。"); return; }
    if (!window.DIYCardImage) { showResult("err", "图片编解码模块（card-image-codec.js）未加载，无法导出 PNG。"); return; }
    var btn = this;
    btn.disabled = true;
    try {
      var res = await DIYCardImage.encodePngCard({ envelope: raw, coverSrc: raw.mods[0].image });
      var check = DIYCardImage.parseCardBuffer(await res.blob.arrayBuffer());
      var problems = verifyRoundTrip(raw, check.envelope);
      if (problems.length) {
        showResult("err", "导出回读校验未通过：" + escHtml(problems.join("；")));
        return;
      }
      downloadBlob(res.blob, (state.name || "角色卡") + ".png");
      var msg = "已导出图片角色卡 PNG（" + (res.usedDefaultCover ? "无封面，已用默认封面" : "封面已嵌入") +
        (res.coverTainted ? "；跨域污染已降级默认封面" : "") + "，回读校验通过）。";
      showResult("ok", msg);
    } catch (e) {
      showResult("err", "导出 PNG 失败：" + escHtml(e.message));
    } finally {
      btn.disabled = false;
    }
  };

  /* 本地封面图片选择：转 dataURL 存入 rp.cover，导出 PNG 时统一转 PNG 内嵌。 */
  (function bindCoverFile() {
    var coverFile = $("coverFile");
    if (!coverFile) return;
    var pick = $("btnCoverFile");
    if (pick) pick.onclick = function () { coverFile.click(); };
    coverFile.onchange = function () {
      var f = this.files && this.files[0];
      if (!f) return;
      var reader = new FileReader();
      reader.onload = function () {
        state.rp.cover = String(reader.result || "");
        writeForm();
        var pv = $("coverPreview");
        if (pv) { pv.src = state.rp.cover; pv.hidden = false; }
        showResult("ok", "已选择本地封面，导出 PNG 时会转为 PNG 内嵌。");
      };
      reader.readAsDataURL(f);
      this.value = "";
    };
    var rpCover = $("rpCover");
    if (rpCover) rpCover.addEventListener("input", function () {
      var pv = $("coverPreview");
      if (pv) { pv.src = rpCover.value || ""; pv.hidden = !rpCover.value; }
    });
  })();

  /* ---- 预览工具条：视口 / 刷新 / 独立打开 / 复制 HTML ---- */

  function setViewport(mode) {
    var host = $("starterHost");
    if (!host) return;
    host.classList.toggle("cr-host-mobile", mode === "mobile");
    var pc = $("vpPc"), mob = $("vpMobile");
    if (pc) pc.classList.toggle("on", mode === "pc");
    if (mob) mob.classList.toggle("on", mode === "mobile");
  }

  function openStandalone() {
    var html = currentHtml();
    var blob = new Blob([html], { type: "text/html;charset=utf-8" });
    var url = URL.createObjectURL(blob);
    // 在线 / 离线环境：Blob URL 新开标签被拦截（返回 null）时，降级下载临时 HTML，避免无产物。
    var win = window.open(url, "_blank");
    if (!win) downloadBlob(blob, (state.name || "开局器") + "-starter.html");
    setTimeout(function () { URL.revokeObjectURL(url); }, 30000);
  }

  function copyHtml() {
    var html = currentHtml();
    var done = function (ok) { showResult(ok ? "ok" : "err", ok ? "最终开局器 HTML 已复制到剪贴板。" : "复制失败，请检查剪贴板权限。"); };
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(html).then(function () { done(true); }, function () { done(false); });
    } else {
      var ta = document.createElement("textarea");
      ta.value = html; ta.style.position = "fixed"; ta.style.opacity = "0";
      document.body.appendChild(ta); ta.select();
      try { done(document.execCommand("copy")); } catch (e) { done(false); }
      ta.remove();
    }
  }

  /* ---- 代码编辑面板：分层模式 / 完整源码模式 ---- */

  function switchCodeTab(tab, opts) {
    opts = opts || {};
    // 从完整源码切回分层 / 表单生成：需二次确认并归档源码；取消则停留完整源码标签。
    if (tab === "layer" && sourceHtmlActive() && !opts.confirmed) {
      if (!confirm("将停用完整源码并切回分层覆盖层 / 表单生成。\n当前完整源码会先归档到 sourceHtmlBackup（可在导出 JSON 中找回），此后分层与表单修改才会参与输出。\n确认切回？")) {
        var tFCancel = $("codeTabFull"), tLCancel = $("codeTabLayer");
        if (tFCancel) tFCancel.classList.add("on");
        if (tLCancel) tLCancel.classList.remove("on");
        return;
      }
      backupSourceHtml();
      state.starter.sourceHtml = "";
      writeForm();
    }
    var layer = $("codeLayerPanel"), full = $("codeFullPanel");
    var tL = $("codeTabLayer"), tF = $("codeTabFull");
    if (layer) layer.classList.toggle("cr-hidden", tab !== "layer");
    if (full) full.classList.toggle("cr-hidden", tab !== "full");
    if (tL) tL.classList.toggle("on", tab === "layer");
    if (tF) tF.classList.toggle("on", tab === "full");
    updateSourceBanner();
  }

  function toggleCodePanel(force) {
    var panel = $("crCodePanel");
    if (!panel) return;
    var show = typeof force === "boolean" ? force : panel.classList.contains("cr-hidden");
    panel.classList.toggle("cr-hidden", !show);
    var btn = $("btnCodeToggle");
    if (btn) btn.classList.toggle("on", show);
  }

  function resetSource() {
    var layerKeys = ["bodyHtml", "customHead", "customCss", "customHtml", "customJs", "sourceHtml"];
    var hasContent = layerKeys.some(function (k) { return String(state.starter[k] || "").trim(); });
    if (!confirm("将清空分层结构 HTML、自定义 CSS/HTML/JS/head 与完整源码，仅保留表单生成层配置？")) return;
    if (hasContent && !confirm("再次确认：此操作会清空上述手写代码层；清空前当前副本会归档到 layerBackup，可在导出 JSON 中找回。")) return;
    if (hasContent) {
      state.starter.layerBackup = {
        bodyHtml: state.starter.bodyHtml, customHead: state.starter.customHead,
        customCss: state.starter.customCss, customHtml: state.starter.customHtml,
        customJs: state.starter.customJs, sourceHtml: state.starter.sourceHtml
      };
    }
    var d = DIYAIStarterGenerator.defaultConfig();
    state.starter.bodyHtml = d.bodyHtml;
    state.starter.customHead = d.customHead;
    state.starter.customCss = d.customCss;
    state.starter.customHtml = d.customHtml;
    state.starter.customJs = d.customJs;
    state.starter.sourceHtml = d.sourceHtml;
    writeForm();
    refreshPreview();
    showResult("", "已恢复内置模板，自定义源码已清空。");
  }

  function asArr(v) { return Array.isArray(v) ? v : []; }

  function importRaw(raw) {
    var mod = (raw.mods && raw.mods[0]) || raw;
    // 保留来源 envelope / mod 快照：导出时在已知字段之外原样合并未知键，保证往返不丢字段。
    state.__sourceEnvelope = clone(raw);
    state.__sourceMod = clone(mod);
    state.cardId = "";
    var rp = migrateRp(mod.rp || {});

    state.name = mod.name || raw.name || "";
    state.author = mod.author || (raw.author && raw.author.name) || "本地制作";
    state.summary = mod.summary || raw.summary || "";
    state.tags = Array.isArray(mod.tags) ? mod.tags : splitTags(raw.tags || "");

    state.character.prompt = mod.prompt || (mod.character && mod.character.prompt) || rp.persona || "";
    state.character.personality = (mod.character && mod.character.personality) || "";
    state.character.scenario = (mod.character && mod.character.scenario) || "";
    state.character.systemPrompt = (mod.character && mod.character.systemPrompt) || "";
    state.character.exampleDialogues = (mod.character && mod.character.exampleDialogues) || "";
    state.character.postHistoryInstructions = (mod.character && mod.character.postHistoryInstructions) || "";
    state.character.opening = mod.opening || (mod.character && mod.character.opening) || rp.opening || "";
    state.character.alternateGreetings = findAlternateGreetings([
      mod.character,
      mod.rp,
      mod,
      raw.data && raw.data.character,
      raw.data,
      raw,
      raw.card && raw.card.character,
      raw.detail && raw.detail.card && raw.detail.card.character,
      raw.detail && raw.detail.model_config
    ], state.character.opening);

    // 世界书：结构化条目优先；纯文本回落为单条目。
    if (Array.isArray(mod.worldbook) && mod.worldbook.length) {
      state.worldbook = mod.worldbook.map(function (w) {
        return {
          title: w.title || "", keys: Array.isArray(w.keys) ? w.keys.join(" ") : (w.keys || ""),
          content: w.content || "", enabled: w.enabled !== false, priority: w.priority || 5, position: w.position || "before"
        };
      });
    } else {
      var wbText = typeof mod.worldbook === "string" ? mod.worldbook : "";
      state.worldbook = [{ title: "", keys: "", content: wbText, enabled: true, priority: 5, position: "before" }];
    }

    // AI 槽位启发式 / 草稿回填 / 计数归一化已统一在 migrateRp() 内完成，与本地草稿回填同口径。

    state.rp = rp;
    state.dynamic = Object.assign({ enabled: true, auto: false, mode: "relevance", metric: "turns", stages: [] }, mod.dynamic || {});
    state.regex_replaces = asArr(mod.regex_replaces).map(function (r) {
      return Object.assign({ group: "", title: "", match_regex: "", replace_text: "", scope: 10, is_enable: true, is_only_render: true }, r);
    });

    // 开局器配置：优先内嵌配置岛；取不到则保留整页源码，避免覆盖手写内容。
    var st = mod.interactiveStarter || {};
    var parsed = DIYAIStarterGenerator.extractConfig(st.html);
    var cfg = parsed || DIYAIStarterGenerator.defaultConfig();
    if (st.config && typeof st.config === "object") cfg = Object.assign(cfg, st.config);
    if (!parsed && st.html) cfg.sourceHtml = st.html;
    if (st.title) cfg.title = st.title;
    if ((!cfg.fields || !cfg.fields.length) && rp.setup.fields && rp.setup.fields.length) {
      cfg.fields = rp.setup.fields;
    }
    state.starter = cfg;

    writeForm();
    renderAllLists();
    syncAiPanel();
    refreshPreview();
  }

  $("fileLoad").onchange = function () {
    var f = this.files && this.files[0];
    if (!f) return;
    var reader = new FileReader();
    var isImage = /^image\//.test(f.type) || /\.(png|webp|jpe?g)$/i.test(f.name);
    if (isImage) {
      reader.onload = function () {
        try {
          if (!window.DIYCardImage) throw new Error("图片编解码模块（card-image-codec.js）未加载");
          var parsed = DIYCardImage.parseCardBuffer(reader.result);
          importRaw(parsed.envelope);
          showResult("ok", "已载入图片卡：" + escHtml(state.name) + "（来源 " + escHtml(parsed.source) + "）");
        } catch (e) {
          showResult("err", "图片卡解析失败：" + escHtml(e.message));
        }
      };
      reader.readAsArrayBuffer(f);
    } else {
      reader.onload = function () {
        try {
          var raw = JSON.parse(reader.result);
          importRaw(raw);
          showResult("ok", "已载入：" + escHtml(state.name));
        } catch (e) {
          showResult("err", "JSON 解析失败：" + escHtml(e.message));
        }
      };
      reader.readAsText(f, "utf-8");
    }
    this.value = "";
  };
  $("btnLoad").onclick = function () { $("fileLoad").click(); };

  /* 外部完整 HTML 模板导入：进入完整源码层，可继续编辑与导出。 */
  var fileHtml = $("fileHtml");
  if (fileHtml) {
    fileHtml.onchange = function () {
      var f = this.files && this.files[0];
      if (!f) return;
      var existing = String(state.starter.sourceHtml || "");
      if (existing && !confirm("将用所选文件「" + f.name + "」覆盖当前完整源码；原源码已备份到 sourceHtmlBackup。\n继续导入？")) {
        this.value = "";
        return;
      }
      var reader = new FileReader();
      reader.onload = function () {
        if (existing) state.starter.sourceHtmlBackup = existing;
        state.starter.sourceHtml = String(reader.result || "");
        writeForm();
        switchCodeTab("full");
        toggleCodePanel(true);
        refreshPreview();
        showResult("ok", "已导入 HTML 模板到完整源码层，可继续编辑后导出。");
      };
      reader.readAsText(f, "utf-8");
      this.value = "";
    };
  }

  $("btnReset").onclick = function () {
    if (!confirm("确定重置为预设配置？当前未导出的自定义内容会清空。")) return;
    state = defaultState();
    clearDraft();
    writeForm();
    renderAllLists();
    syncAiPanel();
    refreshPreview();
    showResult("", "已重置为预设配置。");
  };

  /* 列表「＋」按钮委托 */
  document.addEventListener("click", function (ev) {
    var add = ev.target.closest && ev.target.closest(".mini-add");
    if (!add) return;
    var defKey = add.dataset.list;
    var def = LIST_DEFS[defKey];
    if (!def) return;
    var list = getPath(state, def.listPath);
    if (!Array.isArray(list)) return;
    var blank = {};
    def.fields.forEach(function (f) { blank[f.prop] = f.type === "number" ? 0 : ""; });
    if (def.enable) blank[def.enable] = true;
    (def.extra || []).forEach(function (f) { blank[f.prop] = true; });
    list.push(blank);
    renderList(defKey);
    schedulePreview();
  });

  /* 工具条 / 代码面板事件绑定 */
  function bindControls() {
    var bind = function (id, fn) { var el = $(id); if (el) el.onclick = fn; };
    bind("vpPc", function () { setViewport("pc"); });
    bind("vpMobile", function () { setViewport("mobile"); });
    bind("btnRefresh", refreshPreview);
    bind("btnOpen", openStandalone);
    bind("btnCopyHtml", copyHtml);
    bind("btnCodeToggle", function () { toggleCodePanel(); });
    bind("codeTabLayer", function () { switchCodeTab("layer"); });
    bind("codeTabFull", function () { switchCodeTab("full"); });
    bind("btnResetSource", resetSource);
    bind("btnLoadHtml", function () { if (fileHtml) fileHtml.click(); });
    bind("btnKeepSource", function () { /* 保留完整源码：停留当前模式，不改动数据。 */ });
    bind("btnBackToLayer", function () {
      if (!confirm("切回分层覆盖层 / 表单生成？当前完整源码会归档到 sourceHtmlBackup，可在导出 JSON 中找回。")) return;
      activateLayerMode();
    });

    var addAltBtn = $("addAlt");
    if (addAltBtn) addAltBtn.onclick = function () {
      ensureCharacter();
      state.character.alternateGreetings.push("");
      renderAltList();
      var inputs = document.querySelectorAll(".cr-alt-input");
      if (inputs.length) inputs[inputs.length - 1].focus();
      schedulePreview();
    };
    bind("wbLibraryRefresh", function () { loadWorldbookLibrary(); });
    bind("wbLibraryApplyReplace", function () { applySelectedWorldbook(true); });
    bind("wbLibraryApplyMerge", function () { applySelectedWorldbook(false); });
    bind("wbLibrarySave", function () { saveCurrentWorldbookToLibrary(); });

    var groupChk = $("rpGroupAiEnabled");
    if (groupChk) groupChk.onchange = function () {
      state.rp.groupAiEnabled = groupChk.checked;
      // 重新开启时：活动槽为空而草稿非空，先从草稿回填活动槽，再渲染列表，避免列表为空。
      if (groupChk.checked) {
        var active = normalizeSlots(state.rp.ais);
        var draft = normalizeSlots(state.rp.aisDraft);
        if (!active.length && draft.length) state.rp.ais = draft;
      }
      renderList("ais");
      syncAiPanel();
      schedulePreview();
    };

    // 分层 / 完整源码编辑防抖刷新；草稿随预览保存。
    var codeIds = ["cCustomCss", "cCustomHtml", "cCustomJs", "cCustomHead", "cBodyHtml", "cSourceHtml"];
    codeIds.forEach(function (id) {
      var el = $(id);
      if (el) el.addEventListener("input", schedulePreview);
    });

    // 主表单 input/change 统一接入防抖预览；refreshPreview 只重建预览 iframe，
    // 不重绘左侧表单列表，输入焦点不丢失。文件选择 / 导入 / 保存 / 复制等按钮仍走显式动作。
    var formShell = document.querySelector(".cr-form");
    if (formShell) {
      formShell.addEventListener("input", schedulePreview);
      formShell.addEventListener("change", schedulePreview);
    }

    if (isOffline) {
      var saveBtn = $("btnSave");
      if (saveBtn) saveBtn.textContent = "导出 JSON（离线）";
    }
  }

  /* ---------------- 启动 ---------------- */

  restoreDraft();
  bindControls();
  writeForm();
  renderRegexTemplates();
  renderAllLists();
  syncAiPanel();
  refreshPreview();
  loadWorldbookLibrary();
  setTimeout(function () {
    consumePendingAgentDraft();
    consumePendingWorldbook();
  }, 0);

  /* 供闭环测试 / 回填校验读取；不暴露任何凭据。 */
  window.__creator = {
    getState: function () { readForm(); return state; },
    getAgentDraft: getAgentDraft,
    applyAgentDraft: applyAgentDraft,
    applyWorldbookEntries: applyWorldbookEntries,
    loadWorldbookLibrary: loadWorldbookLibrary,
    importRaw: importRaw,
    buildSavePayload: buildSavePayload,
    buildExportRaw: buildExportRaw,
    refreshPreview: refreshPreview,
    setViewport: setViewport,
    projectRp: projectRp,
    slotValid: slotValid,
    normalizeSlots: normalizeSlots,
    normalizeAlternateGreetings: normalizeAlternateGreetings,
    renderAltList: renderAltList,
    migrateRp: migrateRp,
    sourceHtmlActive: sourceHtmlActive,
    activateLayerMode: activateLayerMode,
    backupSourceHtml: backupSourceHtml,
    verifyRoundTrip: verifyRoundTrip,
    getSourceEnvelope: function () { return state.__sourceEnvelope || null; },
    encodePngCard: function (envelope) { return DIYCardImage.encodePngCard({ envelope: envelope || buildExportRaw() }); },
    parseCardBuffer: function (buffer) { return DIYCardImage.parseCardBuffer(buffer); }
  };
})();
