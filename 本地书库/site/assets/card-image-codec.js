/*
 * 纯浏览器端 PNG 角色卡元数据编解码工具（无外部依赖，可离线 file:// 内联）。
 *
 * 契约（image-card-contract.md §1）：
 *  - PNG 内写 tEXt chunk：`chara`（Tavern V2 壳）、`ccv3`（Tavern V3 壳）、`diyai`（完整 DIY-AI schemaVersion:2 envelope）。
 *  - chara/ccv3 的 data.extensions.diyai 放置同一份完整 DIY envelope；diyai chunk 为第二份冗余保真通道。
 *  - value 一律为 UTF-8 JSON 的标准 Base64；关键词 ASCII，中文不进关键词。
 *  - 解析优先级：diyai chunk → extensions.diyai → chara/ccv3 Tavern 归一化。
 *
 * 对外暴露 window.DIYCardImage：
 *   encodePngCard({envelope, coverSrc, coverBlob, name}) -> Promise<Blob>
 *   parseCardBuffer(buffer) -> {envelope, source, tavern, rawJson}
 *   tavernV2(envelope) / tavernV3(envelope)（测试/复用）
 *   b64.encodeText / b64.decodeText
 */
(function (global) {
  "use strict";

  var DIY = {};

  /* ---------------- Base64（UTF-8 安全） ---------------- */

  function bytesToBinaryString(bytes) {
    var bin = "";
    var chunk = 0x8000;
    for (var i = 0; i < bytes.length; i += chunk) {
      bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return bin;
  }

  function b64ToBytes(b64) {
    var bin = atob(String(b64 || ""));
    var bytes = new Uint8Array(bin.length);
    for (var i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return bytes;
  }

  function b64EncodeText(text) {
    return btoa(bytesToBinaryString(new TextEncoder().encode(String(text == null ? "" : text))));
  }
  function b64DecodeText(b64) {
    return new TextDecoder().decode(b64ToBytes(b64));
  }
  DIY.b64 = { encodeText: b64EncodeText, decodeText: b64DecodeText };

  /* ---------------- CRC32 ---------------- */

  var CRC_TABLE = (function () {
    var t = new Uint32Array(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
      t[n] = c >>> 0;
    }
    return t;
  })();

  function crc32(bytes) {
    var crc = 0xffffffff;
    for (var i = 0; i < bytes.length; i++) {
      crc = CRC_TABLE[(crc ^ bytes[i]) & 0xff] ^ (crc >>> 8);
    }
    return (crc ^ 0xffffffff) >>> 0;
  }

  /* ---------------- PNG chunk 读写 ---------------- */

  var PNG_SIG = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

  function u32be(bytes, off) {
    return ((bytes[off] << 24) | (bytes[off + 1] << 16) | (bytes[off + 2] << 8) | bytes[off + 3]) >>> 0;
  }

  function parsePng(bytes) {
    for (var s = 0; s < 8; s++) {
      if (bytes[s] !== PNG_SIG[s]) throw new Error("不是合法 PNG 文件");
    }
    var chunks = [];
    var off = 8;
    while (off + 8 <= bytes.length) {
      var len = u32be(bytes, off);
      var type = String.fromCharCode(bytes[off + 4], bytes[off + 5], bytes[off + 6], bytes[off + 7]);
      var data = bytes.subarray(off + 8, off + 8 + len);
      chunks.push({ type: type, data: data });
      off += 12 + len;
    }
    return chunks;
  }

  function makeChunk(type, data) {
    var len = data.length;
    var out = new Uint8Array(12 + len);
    var dv = new DataView(out.buffer);
    dv.setUint32(0, len);
    for (var i = 0; i < 4; i++) out[4 + i] = type.charCodeAt(i);
    out.set(data, 8);
    var crc = crc32(out.subarray(4, 8 + len));
    dv.setUint32(8 + len, crc);
    return out;
  }

  function textChunk(keyword, value) {
    // tEXt: keyword \0 value（Latin-1/ASCII 关键词；value 为 base64 ASCII，安全）
    var kw = String(keyword || "");
    var bytes = new Uint8Array(kw.length + 1 + value.length);
    for (var i = 0; i < kw.length; i++) bytes[i] = kw.charCodeAt(i) & 0xff;
    bytes[kw.length] = 0;
    for (var j = 0; j < value.length; j++) bytes[kw.length + 1 + j] = value.charCodeAt(j) & 0xff;
    return makeChunk("tEXt", bytes);
  }

  function buildPngWithChunks(originalBytes, metaEntries) {
    var chunks = parsePng(originalBytes);
    var head = chunks[0] && chunks[0].type === "IHDR" ? [chunks.shift()] : [];
    var metaChunks = metaEntries.map(function (e) { return textChunk(e.keyword, e.value); });
    var out = [];
    var sig = new Uint8Array(PNG_SIG);
    out.push(sig);
    head.forEach(function (c) { out.push(makeChunk(c.type, c.data)); });
    metaChunks.forEach(function (c) { out.push(c); });
    chunks.forEach(function (c) { out.push(makeChunk(c.type, c.data)); });
    var total = out.reduce(function (n, x) { return n + x.length; }, 0);
    var merged = new Uint8Array(total);
    var p = 0;
    out.forEach(function (x) { merged.set(x, p); p += x.length; });
    return merged;
  }

  /* ---------------- 封面 / 默认图 ---------------- */

  var MAX_COVER = { w: 1024, h: 1536 };

  function loadImage(src) {
    return new Promise(function (resolve, reject) {
      var img = new Image();
      img.onload = function () { resolve(img); };
      img.onerror = function () { reject(new Error("封面图片加载失败")); };
      img.src = src;
    });
  }

  function firstChar(name) {
    var s = String(name || "").trim();
    return s ? s.charAt(0).toUpperCase() : "卡";
  }

  function defaultCoverCanvas(name) {
    var canvas = document.createElement("canvas");
    canvas.width = 768;
    canvas.height = 1024;
    var ctx = canvas.getContext("2d");
    var g = ctx.createLinearGradient(0, 0, 768, 1024);
    g.addColorStop(0, "#223344");
    g.addColorStop(1, "#0e161d");
    ctx.fillStyle = g;
    ctx.fillRect(0, 0, 768, 1024);
    // 几何装饰：不绘制任何 JSON / 提示词正文 / starter HTML 明文。
    ctx.globalAlpha = 0.12;
    ctx.fillStyle = "#5fd0c8";
    ctx.beginPath();
    ctx.arc(620, 180, 180, 0, Math.PI * 2);
    ctx.fill();
    ctx.beginPath();
    ctx.arc(120, 860, 220, 0, Math.PI * 2);
    ctx.fill();
    ctx.globalAlpha = 1;
    ctx.fillStyle = "#f3eee6";
    ctx.font = "bold 300px Georgia, 'Songti SC', serif";
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillText(firstChar(name), 384, 512);
    return canvas;
  }

  function drawCoverToCanvas(img) {
    var canvas = document.createElement("canvas");
    var iw = img.naturalWidth || img.width || 1;
    var ih = img.naturalHeight || img.height || 1;
    var scale = Math.min(MAX_COVER.w / iw, MAX_COVER.h / ih, 1);
    canvas.width = Math.max(1, Math.round(iw * scale));
    canvas.height = Math.max(1, Math.round(ih * scale));
    var ctx = canvas.getContext("2d");
    ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
    return canvas;
  }

  // 返回 {blob, usedDefault, tainted}
  async function renderCoverPng(mod, opts) {
    var coverSrc = opts && opts.coverSrc ? opts.coverSrc : (mod && (mod.image || mod.cover || ""));
    var usedDefault = false;
    var tainted = false;
    var canvas = null;
    if (coverSrc) {
      try {
        var img = await loadImage(coverSrc);
        canvas = drawCoverToCanvas(img);
      } catch (e) {
        canvas = null;
      }
    }
    if (!canvas) {
      usedDefault = true;
      canvas = defaultCoverCanvas(mod && mod.name);
    }
    var blob = await new Promise(function (resolve, reject) {
      try {
        canvas.toBlob(function (b) { b ? resolve(b) : reject(new Error("封面 PNG 编码失败")); }, "image/png");
      } catch (e) {
        // 跨域污染：toBlob 抛 SecurityError → 降级默认封面。
        tainted = true;
        canvas = defaultCoverCanvas(mod && mod.name);
        usedDefault = true;
        canvas.toBlob(function (b) { b ? resolve(b) : reject(new Error("默认封面 PNG 编码失败")); }, "image/png");
      }
    });
    return { blob: blob, usedDefault: usedDefault, tainted: tainted };
  }

  /* ---------------- Tavern V2 / V3 兼容壳 ---------------- */

  // 与 Android card-core.js normalizeGreetings 同口径：保序、去空、去重、排除首条，最多 100 条 / 30000 字。
  function greetingText(v) {
    if (v == null) return "";
    if (typeof v === "string") return v;
    if (Array.isArray(v)) return v.map(greetingText).filter(Boolean).join("\n");
    if (typeof v === "object") return greetingText(v.text || v.content || v.value || v.name || "");
    return String(v);
  }

  function splitGreetingText(text) {
    var out = [], current = [];
    var lines = greetingText(text).replace(/\r\n?/g, "\n").split("\n");
    function flush() {
      var item = current.join("\n").trim();
      if (item) out.push(item);
      current = [];
    }
    lines.forEach(function (line) {
      if (/^\s*(?:-{3,}|={3,}|_{3,}|—{3,})\s*$/.test(line)) flush();
      else current.push(line);
    });
    flush();
    return out;
  }

  function normalizeAlternateGreetings(value, primary) {
    var source = Array.isArray(value) ? value : (typeof value === "string" ? splitGreetingText(value) : []);
    var primaryText = greetingText(primary).slice(0, 30000).trim();
    var seen = new Set();
    if (primaryText) seen.add(primaryText);
    var out = [];
    for (var i = 0; i < source.length && out.length < 100; i++) {
      var item = greetingText(source[i]).slice(0, 30000).trim();
      if (!item || seen.has(item)) continue;
      seen.add(item);
      out.push(item);
    }
    return out;
  }

  function pickAlternateRaw(source) {
    if (!source || typeof source !== "object") return undefined;
    var keys = ["alternate_greetings", "alternateGreetings", "greetings"];
    for (var i = 0; i < keys.length; i++) {
      if (!Object.prototype.hasOwnProperty.call(source, keys[i])) continue;
      var v = source[keys[i]];
      if (v == null) continue;
      if (typeof v === "string" && !v.trim()) continue;
      if (Array.isArray(v) && !v.some(function (x) { return greetingText(x).trim(); })) continue;
      return v;
    }
    return undefined;
  }

  function alternateRawFromMod(mod) {
    mod = mod || {};
    var ch = mod.character || {};
    var rp = mod.rp || {};
    var st = mod.sourceTavern || {};
    var sd = st.data && typeof st.data === "object" ? st.data : st;
    var sources = [ch, rp, mod, sd];
    for (var i = 0; i < sources.length; i++) {
      var v = pickAlternateRaw(sources[i]);
      if (v !== undefined) return v;
    }
    return undefined;
  }

  function tavernWorldbookEntries(mod) {
    var wb = mod.worldbook;
    if (!Array.isArray(wb)) return [];
    return wb.filter(function (w) { return w && w.enabled !== false; }).map(function (w, i) {
      var keys = Array.isArray(w.keys) ? w.keys.join(" ") : (w.keys || "");
      return {
        keys: keys,
        content: w.content || "",
        extensions: {},
        enabled: w.enabled !== false,
        insertion_order: Number(w.priority) || 5,
        position: w.position === "after" ? 1 : w.position === "append" ? 2 : 0,
        case_sensitive: false,
        name: w.title || ("条目 " + (i + 1))
      };
    });
  }

  function tavernBase(envelope) {
    var mod = (envelope.mods && envelope.mods[0]) || {};
    var ch = mod.character || {};
    var firstMes = String(mod.opening || ch.opening || "");
    var alternateGreetings = normalizeAlternateGreetings(alternateRawFromMod(mod), firstMes);
    return {
      name: String(mod.name || ""),
      description: String(mod.content || ch.personality || mod.prompt || ""),
      personality: String(ch.personality || ""),
      scenario: String(ch.scenario || ""),
      first_mes: firstMes,
      alternate_greetings: alternateGreetings,
      mes_example: String(ch.exampleDialogues || ""),
      system_prompt: String(ch.systemPrompt || ""),
      post_history_instructions: String(ch.postHistoryInstructions || ""),
      tags: Array.isArray(mod.tags) ? mod.tags : [],
      creator: String(mod.author || "本地制作"),
      character_version: "1.0",
      character_book: { entries: tavernWorldbookEntries(mod) },
      extensions: { diyai: envelope }
    };
  }

  function tavernV2(envelope) {
    var base = tavernBase(envelope);
    return Object.assign({ spec: "chara_card_v2", spec_version: "2.0", data: base }, base);
  }

  function tavernV3(envelope) {
    var base = tavernBase(envelope);
    return {
      spec: "chara_card_v3",
      spec_version: "3.0",
      name: base.name,
      description: base.description,
      personality: base.personality,
      scenario: base.scenario,
      first_mes: base.first_mes,
      alternate_greetings: base.alternate_greetings,
      mes_example: base.mes_example,
      system_prompt: base.system_prompt,
      post_history_instructions: base.post_history_instructions,
      tags: base.tags,
      creator: base.creator,
      character_version: base.character_version,
      data: Object.assign({}, base, { extensions: { diyai: envelope } }),
      extensions: { diyai: envelope }
    };
  }

  /* ---------------- 导出：envelope → PNG ---------------- */

  DIY.encodePngCard = async function (opts) {
    opts = opts || {};
    var envelope = opts.envelope;
    if (!envelope || !Array.isArray(envelope.mods) || !envelope.mods[0]) {
      throw new Error("缺少完整 DIY-AI envelope（mods[0]）");
    }
    var v2 = tavernV2(envelope);
    var v3 = tavernV3(envelope);
    var cover = await renderCoverPng(envelope.mods[0], opts);
    var originalBytes = new Uint8Array(await cover.blob.arrayBuffer());
    var entries = [
      { keyword: "chara", value: b64EncodeText(JSON.stringify(v2)) },
      { keyword: "ccv3", value: b64EncodeText(JSON.stringify(v3)) },
      { keyword: "diyai", value: b64EncodeText(JSON.stringify(envelope)) }
    ];
    var png = buildPngWithChunks(originalBytes, entries);
    return {
      blob: new Blob([png], { type: "image/png" }),
      usedDefaultCover: cover.usedDefault,
      coverTainted: cover.tainted
    };
  };

  /* ---------------- 导入：PNG/JSON 字节 → DIY envelope ---------------- */

  // 标准 Tavern 卡（无 DIY envelope）投影为兼容 DIY 结构，原始 Tavern 对象挂 rawJson/sourceTavern。
  function envelopeFromTavern(tavern) {
    var data = tavern.data || tavern;
    var opening = String(data.first_mes || data.char_greeting || data.greeting || "");
    var alternateGreetings = normalizeAlternateGreetings(
      data.alternate_greetings || data.alternateGreetings || data.greetings,
      opening
    );
    var mod = {
      id: "",
      name: String(data.name || ""),
      author: String(data.creator || "本地制作"),
      layer: "prompt",
      mode: "roleplay",
      image: "",
      prompt: String(data.description || ""),
      opening: opening,
      character: {
        personality: String(data.personality || ""),
        scenario: String(data.scenario || ""),
        systemPrompt: String(data.system_prompt || ""),
        exampleDialogues: String(data.mes_example || ""),
        postHistoryInstructions: String(data.post_history_instructions || ""),
        opening: opening,
        alternateGreetings: alternateGreetings.slice()
      },
      worldbook: [],
      content: String(data.description || ""),
      rp: alternateGreetings.length ? { alternateGreetings: alternateGreetings.slice() } : {},
      dynamic: { enabled: false, stages: [] },
      regex_replaces: [],
      interactiveStarter: null,
      summary: "",
      tags: Array.isArray(data.tags) ? data.tags : [],
      sourceTavern: tavern
    };
    var book = data.character_book || (data.data && data.data.character_book);
    if (book && Array.isArray(book.entries)) {
      mod.worldbook = book.entries.map(function (e) {
        return {
          title: e.name || "",
          keys: Array.isArray(e.keys) ? e.keys.join(" ") : (e.keys || ""),
          content: e.content || "",
          enabled: e.enabled !== false,
          priority: e.insertion_order || 5,
          position: e.position === 1 ? "after" : e.position === 2 ? "append" : "before"
        };
      });
    }
    return { app: "DIY-AI", type: "mods", schemaVersion: 2, exportedAt: Date.now(), mods: [mod] };
  }

  DIY.parseCardBuffer = function (buffer) {
    var bytes = buffer instanceof Uint8Array ? buffer : new Uint8Array(buffer);
    var map = {};
    var isPng = bytes.length >= 8 && bytes[0] === PNG_SIG[0] && bytes[1] === PNG_SIG[1];
    var isWebp = bytes.length >= 12 &&
      String.fromCharCode(bytes[0], bytes[1], bytes[2], bytes[3]) === "RIFF" &&
      String.fromCharCode(bytes[8], bytes[9], bytes[10], bytes[11]) === "WEBP";

    if (isPng) {
      var chunks = parsePng(bytes);
      chunks.forEach(function (c) {
        if (c.type !== "tEXt") return;
        var sep = -1;
        for (var i = 0; i < c.data.length; i++) { if (c.data[i] === 0) { sep = i; break; } }
        if (sep < 0) return;
        var key = String.fromCharCode.apply(null, Array.prototype.slice.call(c.data.subarray(0, sep))).trim().toLowerCase();
        var val = String.fromCharCode.apply(null, Array.prototype.slice.call(c.data.subarray(sep + 1)));
        map[key] = val;
      });
    } else if (isWebp) {
      // WebP RIFF 块：fourcc + 小端长度，偶数字节对齐；chara/ccv3/diyai 直接作为块体存放 base64。
      var off = 12, n = bytes.length;
      while (off + 8 <= n) {
        var fourcc = String.fromCharCode(bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]);
        var wlen = (bytes[off + 4] | (bytes[off + 5] << 8) | (bytes[off + 6] << 16) | (bytes[off + 7] << 24)) >>> 0;
        var body = bytes.subarray(off + 8, off + 8 + wlen);
        var known = ["chara", "ccv3", "diyai"].filter(function (nm) { return nm.indexOf(fourcc) === 0 || fourcc.indexOf(nm) === 0; });
        if (known.length) { map[known[0]] = String.fromCharCode.apply(null, Array.prototype.slice.call(body)); }
        off += 8 + wlen + (wlen & 1);
      }
    } else {
      // JPEG / 其他位图：当前浏览器端不解析 EXIF/APP1 内嵌元数据，给出可读提示（PNG/WebP 走上面分支）。
      if (bytes.length >= 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
        throw new Error("JPG 图片暂不支持浏览器端解析内嵌元数据；请改用 PNG / WebP 角色卡，或提供 JSON 备份");
      }
      // 文本 JSON 直读（旧 DIY/catai/generic JSON 卡）
      var text = new TextDecoder().decode(bytes);
      var obj = JSON.parse(text);
      return { envelope: obj, source: "json", tavern: null, rawJson: obj };
    }

    var envelope = null, source = null, tavern = null;
    if (map.diyai) {
      envelope = JSON.parse(b64DecodeText(map.diyai));
      source = "diyai";
    }
    if (!envelope && (map.ccv3 || map.chara)) {
      tavern = JSON.parse(b64DecodeText(map.ccv3 || map.chara));
      var ext = (tavern.data && tavern.data.extensions) || tavern.extensions || {};
      if (ext && ext.diyai) {
        envelope = ext.diyai;
        source = source || "extensions.diyai";
      }
    }
    if (!envelope && tavern) {
      envelope = envelopeFromTavern(tavern);
      source = source || (map.ccv3 ? "ccv3" : "chara");
    }
    if (!envelope) throw new Error("图片内未找到 diyai / extensions.diyai / chara / ccv3 嵌入数据");
    return { envelope: envelope, source: source, tavern: tavern, rawJson: envelope };
  };

  DIY.tavernV2 = tavernV2;
  DIY.tavernV3 = tavernV3;
  DIY.normalizeAlternateGreetings = normalizeAlternateGreetings;
  DIY.defaultCoverCanvas = defaultCoverCanvas;

  global.DIYCardImage = DIY;
})(typeof window !== "undefined" ? window : globalThis);
