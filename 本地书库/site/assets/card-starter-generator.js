/*
 * 数据驱动生成完整单文件交互开局器 HTML（schemaVersion 2 配套）。
 * 不内置任何具体角色/地名文案；步骤、选项、特质、开场白模板、外观与自定义代码均来自配置。
 * 对外暴露：
 *   DIYAIStarterGenerator.defaultConfig()
 *   DIYAIStarterGenerator.buildStarterHtml(cfg)
 *   DIYAIStarterGenerator.buildCard(cfg, base)
 *   DIYAIStarterGenerator.extractConfig(html)  从生成页 HTML 内嵌配置岛回填
 *
 * 生成页内嵌配置 JSON 岛（#diyai-starter-config），保证 表单→源码→表单 尽量可回填；
 * 手写整页源码（cfg.sourceHtml）无法解析时原样保留，不被静默覆盖。
 */
(function (global) {
  "use strict";

  function str(v) { return String(v == null ? "" : v); }

  function cleanList(v) {
    if (Array.isArray(v)) return v.map(function (x) { return str(x).trim(); }).filter(Boolean);
    return str(v).split(/[,，、;；\n]+/).map(function (x) { return x.trim(); }).filter(Boolean);
  }

  function num(v, dft, min, max) {
    var n = Number(v);
    if (!isFinite(n)) n = dft;
    if (typeof min === "number") n = Math.max(min, n);
    if (typeof max === "number") n = Math.min(max, n);
    return n;
  }

  function defaultDesign() {
    return {
      bgType: "gradient",            // solid | gradient | image
      bgColor: "#101820",
      bgGradient: "linear-gradient(160deg,#223344,#0e161d)",
      bgImage: "",
      accent: "#5fd0c8",
      fontFamily: '"PingFang SC","Microsoft YaHei","Segoe UI",system-ui,-apple-system,sans-serif',
      fontSize: 14,
      radius: 16,
      spacing: 16,
      contentWidth: 980,
      columns: 1,                    // 1 | 2
      align: "left",                 // left | center
      portraitUrl: "",
      cardBg: "rgba(30,47,61,.72)",
      btnStyle: "solid"              // solid | outline
    };
  }

  function defaultConfig() {
    return {
      cardId: "creator-card-" + Date.now().toString(36),
      title: "交互式开局器",
      accent: "#5fd0c8",
      subtitle: "填写身份与特质，生成个性化开局文本。",
      fields: [
        { key: "name", label: "称呼", hint: "同伴怎么称呼你" },
        { key: "motive", label: "入局缘由", hint: "你为什么来到这里" }
      ],
      roles: ["见习员", "同行者", "访客", "本地人"],
      companions: ["同行同伴", "引荐人", "旧识"],
      traits: ["细心", "沉稳", "机敏", "耐劳", "善察", "健谈"],
      traitCount: 3,
      resultNote: "请从上述情境切入，先给可感知的细节，再交代局面，结尾给出 4 个编号的可选下一步走向，不替我做决定。",
      steps: ["身份填写", "角色选择", "天赋特质", "入世确认"],
      design: defaultDesign(),
      customCss: "",
      customHtml: "",
      customJs: "",
      customHead: "",                // 自定义 <head> 内容（分层覆盖层）
      bodyHtml: "",                  // 结构 HTML 片段（分层覆盖层，插入首屏区块后）
      sourceHtml: ""                 // 手写整页源码；非空时优先原样输出
    };
  }

  function normalizeConfig(cfg) {
    cfg = Object.assign(defaultConfig(), cfg || {});
    cfg.design = Object.assign(defaultDesign(), cfg.design || {});
    cfg.roles = cleanList(cfg.roles);
    cfg.companions = cleanList(cfg.companions);
    cfg.traits = cleanList(cfg.traits);
    cfg.fields = (Array.isArray(cfg.fields) && cfg.fields.length ? cfg.fields : defaultConfig().fields)
      .map(function (f, i) {
        return {
          key: str(f.key) || ("f" + i),
          label: str(f.label) || ("字段 " + (i + 1)),
          hint: str(f.hint) || ""
        };
      });
    cfg.traitCount = Math.max(1, Math.min(num(cfg.traitCount, 3, 1, 8), cfg.traits.length || 1));
    cfg.steps = (Array.isArray(cfg.steps) && cfg.steps.length ? cfg.steps : defaultConfig().steps)
      .map(function (s) { return str(s); });
    cfg.design.fontSize = num(cfg.design.fontSize, 14, 11, 22);
    cfg.design.radius = num(cfg.design.radius, 16, 4, 28);
    cfg.design.spacing = num(cfg.design.spacing, 16, 8, 32);
    cfg.design.contentWidth = num(cfg.design.contentWidth, 980, 320, 1200);
    cfg.design.columns = cfg.design.columns === 2 ? 2 : 1;
    cfg.design.align = cfg.design.align === "center" ? "center" : "left";
    cfg.customCss = str(cfg.customCss);
    cfg.customHtml = str(cfg.customHtml);
    cfg.customJs = str(cfg.customJs);
    cfg.customHead = str(cfg.customHead);
    cfg.bodyHtml = str(cfg.bodyHtml);
    return cfg;
  }

  function buildDesignCss(d) {
    var bg;
    if (d.bgType === "image" && d.bgImage) {
      bg = "url(\"" + String(d.bgImage).replace(/"/g, "%22") + "\") center/cover no-repeat, " + d.bgColor;
    } else if (d.bgType === "gradient") {
      bg = d.bgGradient;
    } else {
      bg = d.bgColor;
    }
    var align = d.align === "center" ? "center" : "left";
    var grid = d.columns === 2 ? "grid-template-columns:1fr 1fr;gap:" + d.spacing + "px" : "block";
    var btn = d.btnStyle === "outline"
      ? "border:1px solid var(--accent);color:var(--accent);background:transparent"
      : "border:1px solid var(--accent);color:#07201e;background:var(--accent);font-weight:600";
    return [
      ":root{",
      "  --accent:" + d.accent + "; --radius:" + d.radius + "px; --spacing:" + d.spacing + "px;",
      "  --card:" + d.cardBg + "; --line:rgba(120,150,170,.28); --text:#eaf2f7; --muted:#9db4c4;",
      "}",
      "*{box-sizing:border-box;margin:0;padding:0}",
      "html,body{min-height:100%}",
      "body{",
      "  background:" + bg + ";color:var(--text);",
      "  font-family:" + d.fontFamily + ";font-size:" + d.fontSize + "px;line-height:1.65;",
      "  -webkit-text-size-adjust:100%;min-height:100%;",
      "}",
      "#app{max-width:" + d.contentWidth + "px;margin:0 auto;min-height:100%;display:flex;flex-direction:column;padding:var(--spacing);text-align:" + align + "}",
      ".cr-head{padding:6px 2px 10px}",
      ".cr-head h1{font-size:" + Math.round(d.fontSize * 1.35) + "px;letter-spacing:.5px}",
      ".cr-head p{color:var(--muted);font-size:12.5px;margin-top:4px}",
      ".cr-portrait{width:" + Math.round(d.radius * 3.2) + "px;height:" + Math.round(d.radius * 3.2) +
        "px;border-radius:var(--radius);overflow:hidden;border:1px solid var(--line);background:var(--card);flex:none}",
      ".cr-portrait img{width:100%;height:100%;object-fit:cover;display:block}",
      ".cr-top-row{display:flex;gap:14px;align-items:center;flex-wrap:wrap;justify-content:" + align + "}",
      ".custom-block{margin:10px 0}",
      "nav.cr-tabs{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0}",
      ".tab{border:1px solid var(--line);background:var(--card);color:var(--muted);border-radius:999px;padding:5px 12px;font-size:12px;cursor:pointer}",
      ".tab.on{border-color:var(--accent);color:var(--accent);background:rgba(95,208,200,.12)}",
      ".cr-step{display:" + grid + "}",
      ".cr-sub{margin:10px 0 6px;color:#c3d4df;font-size:13px}",
      ".cr-field{display:block;margin:10px 0}",
      ".cr-field span{display:block;margin-bottom:4px;color:var(--muted);font-size:12px}",
      ".cr-field input{width:100%;background:rgba(13,21,27,.7);border:1px solid var(--line);color:var(--text);border-radius:var(--radius);padding:9px 11px;font-size:14px;font-family:inherit}",
      ".cr-chips{display:flex;flex-wrap:wrap;gap:8px;justify-content:" + align + "}",
      ".chip-opt{border:1px solid var(--line);background:var(--card);color:#c3d4df;border-radius:12px;padding:7px 12px;font-size:13px;cursor:pointer}",
      ".chip-opt.sel{border-color:var(--accent);color:var(--accent);background:rgba(95,208,200,.12)}",
      ".cr-traits{display:flex;flex-wrap:wrap;gap:8px;margin-top:12px;justify-content:" + align + "}",
      ".trait{border:1px dashed var(--accent);color:var(--accent);border-radius:10px;padding:5px 10px;font-size:12px}",
      ".cr-summary{background:var(--card);border:1px solid var(--line);border-radius:var(--radius);padding:10px 12px;color:#c3d4df;font-size:13px}",
      ".cr-review{margin-top:14px}",
      "#crOpening{width:100%;min-height:120px;background:rgba(13,21,27,.7);border:1px solid var(--line);color:var(--text);border-radius:var(--radius);padding:10px 12px;font-size:13px;resize:vertical;font-family:inherit}",
      ".cr-foot{display:flex;gap:10px;margin-top:14px;justify-content:" + align + "}",
      ".btn{border:1px solid var(--line);background:var(--card);color:#c3d4df;border-radius:var(--radius);padding:8px 14px;font-size:13px;cursor:pointer}",
      ".btn.primary{" + btn + "}"
    ].join("\n");
  }

  function starterScript() {
    return [
      "function str(v){ return String(v==null?'':v); }",
      "function $(id){ return document.getElementById(id); }",
      "function safeText(v){ var d=document.createElement('div'); d.textContent=String(v==null?'':v); return d.innerHTML; }",
      "var STORE_KEY='diyai.card.starter.'+CFG.cardId+'.v1';",
      "function load(){ try{ var s=localStorage.getItem(STORE_KEY); return s?JSON.parse(s):null; }catch(e){ return null; } }",
      "function persist(){ try{ localStorage.setItem(STORE_KEY, JSON.stringify(state)); }catch(e){} }",
      "var saved=load();",
      "var state=Object.assign({ step:0, name:'', motive:'', role:'', companion:'', traits:[] }, saved||{});",
      "state.traits=Array.isArray(state.traits)?state.traits:[];",
      "function postSafe(msg){ try{ window.parent.postMessage(Object.assign({ source:'diyai-card-starter', cardId:CFG.cardId }, msg), '*'); }catch(e){} }",
      "function collectSummary(){ return { role:state.role, companion:state.companion, traits:state.traits.slice(), fields:state.name||state.motive?{ name:state.name, motive:state.motive }:{} }; }",
      "function buildOpeningText(){",
      "  var lines=[];",
      "  var roleLine=[state.role, state.name].filter(Boolean).join('，');",
      "  if(roleLine) lines.push('【人物】'+roleLine+(state.companion?'；同伴：'+state.companion:''));",
      "  if(state.traits.length) lines.push('【随身特质】'+state.traits.join('、'));",
      "  var text=(CFG.subtitle?'【开局情境】'+CFG.subtitle+'\\n':'')+lines.join('\\n');",
      "  if(CFG.resultNote) text+='\\n\\n'+CFG.resultNote;",
      "  return text;",
      "}",
      "function renderTabs(){",
      "  var el=$('crTabs'); el.innerHTML='';",
      "  CFG.steps.forEach(function(label,i){",
      "    var b=document.createElement('button'); b.type='button'; b.className='tab'+(i===state.step?' on':''); b.textContent=(i+1)+'. '+label;",
      "    b.onclick=function(){ if(i<=state.step){ state.step=i; render(); } };",
      "    el.appendChild(b);",
      "  });",
      "}",
      "function fieldInput(f){",
      "  var row=document.createElement('label'); row.className='cr-field';",
      "  var lab=document.createElement('span'); lab.textContent=f.label+(f.hint?'（'+f.hint+'）':'');",
      "  var inp=document.createElement('input'); inp.type='text'; inp.value=str(state[f.key]||''); inp.placeholder=f.hint||'';",
      "  inp.oninput=function(){ state[f.key]=inp.value; persist(); refreshOpening(); };",
      "  row.appendChild(lab); row.appendChild(inp); return row;",
      "}",
      "function chipRow(options, current, onPick){",
      "  var box=document.createElement('div'); box.className='cr-chips';",
      "  options.forEach(function(opt){",
      "    var c=document.createElement('button'); c.type='button'; c.className='chip-opt'+(current===opt?' sel':''); c.textContent=opt;",
      "    c.onclick=onPick; box.appendChild(c);",
      "  });",
      "  return box;",
      "}",
      "function renderStep0(){",
      "  var box=document.createElement('div'); box.className='cr-step';",
      "  CFG.fields.forEach(function(f){ box.appendChild(fieldInput(f)); });",
      "  return box;",
      "}",
      "function renderStep1(){",
      "  var box=document.createElement('div'); box.className='cr-step';",
      "  var t1=document.createElement('p'); t1.className='cr-sub'; t1.textContent='选择你的角色'; box.appendChild(t1);",
      "  box.appendChild(chipRow(CFG.roles, state.role, function(){ state.role=this.textContent; persist(); render(); refreshOpening(); }));",
      "  if(CFG.companions.length){ var t2=document.createElement('p'); t2.className='cr-sub'; t2.textContent='选择同伴'; box.appendChild(t2);",
      "    box.appendChild(chipRow(CFG.companions, state.companion, function(){ state.companion=this.textContent; persist(); render(); refreshOpening(); })); }",
      "  return box;",
      "}",
      "function renderStep2(){",
      "  var box=document.createElement('div'); box.className='cr-step';",
      "  var tip=document.createElement('p'); tip.className='cr-sub'; tip.textContent='抽取 '+CFG.traitCount+' 项随身特质（可重抽）'; box.appendChild(tip);",
      "  var draw=document.createElement('button'); draw.type='button'; draw.className='btn primary'; draw.textContent='抽取特质';",
      "  draw.onclick=function(){ var pool=CFG.traits.slice(); var picked=[];",
      "    while(pool.length && picked.length<CFG.traitCount){ picked.push(pool.splice(Math.floor(Math.random()*pool.length),1)[0]); }",
      "    state.traits=picked; persist(); render(); refreshOpening(); };",
      "  box.appendChild(draw);",
      "  var list=document.createElement('div'); list.className='cr-traits';",
      "  state.traits.forEach(function(t){ var c=document.createElement('span'); c.className='trait'; c.textContent=t; list.appendChild(c); });",
      "  box.appendChild(list); return box;",
      "}",
      "function renderStep3(){",
      "  var box=document.createElement('div'); box.className='cr-step';",
      "  var sum=document.createElement('div'); sum.className='cr-summary';",
      "  var s=collectSummary();",
      "  sum.textContent='角色：'+(s.role||'未选')+'　同伴：'+(s.companion||'无')+'　特质：'+(s.traits.join('、')||'无');",
      "  box.appendChild(sum); return box;",
      "}",
      "function render(){",
      "  $('crTitle').textContent=CFG.title;",
      "  $('crSub').textContent=CFG.subtitle;",
      "  renderTabs();",
      "  var body=$('crBody'); body.innerHTML='';",
      "  var steps=[renderStep0(), renderStep1(), renderStep2(), renderStep3()];",
      "  body.appendChild(steps[state.step] || steps[0]);",
      "  $('crPrev').disabled=state.step===0;",
      "  $('crNext').style.display=state.step===3?'none':'';",
      "  $('crSend').style.display=state.step===3?'':'none';",
      "  refreshOpening();",
      "}",
      "function refreshOpening(){ var t=buildOpeningText(); $('crOpening').value=t; postSafe({ type:'opening', text:t }); }",
      "$('crPrev').onclick=function(){ if(state.step>0){ state.step--; persist(); render(); } };",
      "$('crNext').onclick=function(){",
      "  if(state.step===1 && !state.role){ alert('请先选择角色'); return; }",
      "  if(state.step===2 && !state.traits.length){ alert('请先抽取特质'); return; }",
      "  if(state.step<3){ state.step++; persist(); render(); }",
      "};",
      "$('crSend').onclick=function(){",
      "  var text=buildOpeningText();",
      "  postSafe({ type:'result', text:text, summary:collectSummary() });",
      "};",
      "window.addEventListener('resize', function(){ postSafe({ type:'height', height:document.body.scrollHeight }); });",
      "render();",
      "postSafe({ type:'ready', cardId:CFG.cardId });",
      "/* ---- 自定义 JS（高级模式，可选） ---- */",
      "try{ if(CFG.customJs){ (new Function(CFG.customJs))(); } }catch(e){ postSafe({ type:'error', text:String(e&&e.message||e) }); }"
    ].join("\n");
  }

  function buildStarterHtml(cfg) {
    cfg = normalizeConfig(cfg);

    // 手写整页源码优先：原样保留，避免被表单重新生成静默覆盖。
    if (str(cfg.sourceHtml)) return str(cfg.sourceHtml);

    var island = JSON.stringify({
      cardId: str(cfg.cardId),
      title: str(cfg.title),
      subtitle: str(cfg.subtitle),
      accent: str(cfg.accent) || "#5fd0c8",
      fields: cfg.fields,
      roles: cfg.roles,
      companions: cfg.companions,
      traits: cfg.traits,
      traitCount: cfg.traitCount,
      resultNote: str(cfg.resultNote),
      steps: cfg.steps,
      design: cfg.design,
      customCss: str(cfg.customCss),
      customHtml: str(cfg.customHtml),
      customJs: str(cfg.customJs),
      customHead: str(cfg.customHead),
      bodyHtml: str(cfg.bodyHtml)
    }).replace(/<\/script>/gi, "<\\/script>");

    var css = buildDesignCss(cfg.design) + "\n" + str(cfg.customCss);
    var portrait = cfg.design.portraitUrl
      ? '<div class="cr-portrait"><img src="' + str(cfg.design.portraitUrl).replace(/"/g, "&quot;") + '" alt=""></div>'
      : "";
    // 分层覆盖层：自定义 HTML 区块 + 结构 HTML 片段，依次插入首屏 header 之后。
    var overlayBlocks = [str(cfg.customHtml), str(cfg.bodyHtml)]
      .filter(Boolean)
      .map(function (x) { return '<div class="custom-block">' + x + "</div>"; })
      .join("\n");

    return [
      "<!doctype html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">",
      "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
      "<style>" + css + "</style>",
      str(cfg.customHead),
      "</head><body>",
      "<div id=\"app\">",
      "<header class=\"cr-head\"><div class=\"cr-top-row\">" + portrait +
        "<div><h1 id=\"crTitle\"></h1><p id=\"crSub\"></p></div></div></header>",
      overlayBlocks,
      "<nav class=\"cr-tabs\" id=\"crTabs\"></nav>",
      "<main id=\"crBody\"></main>",
      "<section class=\"cr-review\"><textarea id=\"crOpening\" readonly></textarea></section>",
      "<footer class=\"cr-foot\">",
      "<button type=\"button\" id=\"crPrev\" class=\"btn\">上一步</button>",
      "<button type=\"button\" id=\"crNext\" class=\"btn\">下一步</button>",
      "<button type=\"button\" id=\"crSend\" class=\"btn primary\">送出开局结果</button>",
      "</footer>",
      "</div>",
      '<script id="diyai-starter-config" type="application/json">' + island + "<\/script>",
      "<script>var CFG = JSON.parse(document.getElementById('diyai-starter-config').textContent);\n" + starterScript() + "\n<\/script>",
      "</body></html>"
    ].join("\n");
  }

  /* 从生成页 HTML 内嵌配置岛回填；解析失败返回 null（调用方保留源码不覆盖）。 */
  function extractConfig(html) {
    if (!str(html)) return null;
    var m = str(html).match(/<script id="diyai-starter-config"[^>]*>([\s\S]*?)<\/script>/i);
    if (!m) return null;
    try {
      var parsed = JSON.parse(m[1].replace(/<\\\/script>/gi, "</script>"));
      return normalizeConfig(parsed);
    } catch (e) {
      return null;
    }
  }

  /* 供制作器预览：组装 mountStarter 需要的卡片视图。 */
  function buildCard(cfg, base) {
    cfg = normalizeConfig(cfg);
    base = base || {};
    var html = buildStarterHtml(cfg);
    return {
      id: str(cfg.cardId),
      name: str(base.name) || str(cfg.title),
      summary: str(base.summary) || "",
      tags: Array.isArray(base.tags) ? base.tags : [],
      character: {
        prompt: str(base.prompt) || "",
        worldbook: str(base.worldbook) || "",
        opening: str(base.opening) || "",
        greeting: "",
        systemPrompt: "",
        scenario: "",
        personality: "",
        exampleDialogues: "",
        postHistoryInstructions: ""
      },
      interactiveStarter: { enabled: true, title: str(cfg.title), html: html, url: "", mode: "html", config: cfg },
      capabilities: { hasInteractiveStarter: true }
    };
  }

  global.DIYAIStarterGenerator = {
    defaultConfig: defaultConfig,
    buildDesignCss: buildDesignCss,
    buildStarterHtml: buildStarterHtml,
    extractConfig: extractConfig,
    buildCard: buildCard
  };
})(window);
