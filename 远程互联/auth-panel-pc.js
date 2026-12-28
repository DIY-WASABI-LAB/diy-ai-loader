/*
 * auth-panel-pc.js — PC 侧「已授权手机」管理面板（4.8 第二轮/第四轮）。
 * 身份复用装载器配对时注册的 P-256 私钥：存于 IndexedDB diyai-id47/kv/identity，
 * 私钥 non-extractable，全程用 crypto.subtle.sign 直签，不导出、不新生成密钥。
 * 接口：
 *   POST /link/pair/pc-status  自查（签名串 pc_status|pc_id|ts|nonce）
 *   POST /link/pair/revoke     自撤销（签名串 revoke_self|pc_id|ts|nonce，body self:true）
 * 不依赖手机端 APK，不改装载器 ps1 核心逻辑。
 */
(function () {
  'use strict';

  var POLL_MS = 2500; // 2–3s 一次，不高频打服务端
  var API_BASE = 'https://jiemoai.work';

  var W = window.WasabiId47;
  var root = document.getElementById('authPanel');
  var elBody = document.getElementById('authBody');
  var elRes = document.getElementById('authRes');
  var elTitle = document.getElementById('authTitle');
  var elDot = document.getElementById('authDot');
  if (!root || !elBody) return;

  var state = {
    phase: 'loading',        // loading | unauth | auth
    info: null,              // 最近一次 pc-status 响应
    pendingCode: '',
    pendingTtl: 0,
    ttlTimer: null,
    busy: false,
    err: ''
  };

  function setErr(msg) { state.err = msg || ''; render(); }

  // 20261216（第八轮）：已授权后默认折叠成一行摘要（「已授权 · 点击展开」），点一下展开/收起。
  // 折叠状态存 localStorage（跨刷新/切页保持）；localStorage 不可用时退化到内存变量。
  var COLLAPSE_KEY = 'wasabi.auth.collapsed';
  var memCollapsed = null;

  function isCollapsed() {
    try {
      var v = window.localStorage.getItem(COLLAPSE_KEY);
      if (v === '0') return false;
      if (v === '1') return true;
    } catch (e) { if (memCollapsed !== null) return memCollapsed; }
    return true;
  }

  function setCollapsed(c) {
    memCollapsed = !!c;
    try { window.localStorage.setItem(COLLAPSE_KEY, c ? '1' : '0'); } catch (e) {}
  }

  function errMap(status, data) {
    var code = (data && (data.code || data.why)) || '';
    if (status === 401 && code === 'BAD_SIG') return '签名校验失败（BAD_SIG）：本机身份可能已被重置，请检查后重试';
    if (status === 404 && code === 'NOT_FOUND') return '本机不在授权表（NOT_FOUND）：尚未被手机授权';
    if (status === 409 && code === 'TS_EXPIRED') return '时间戳超出 ±120s 窗口（TS_EXPIRED），请校时后重试';
    if (status === 409 && code === 'REPLAY') return '重复请求（REPLAY）：nonce 已在 300s 内用过';
    if (status === 409) return '服务端拒绝（409 ' + code + '）';
    if (status >= 500) return '服务端错误（' + status + '），稍后重试';
    if (status === 0) return '网络失败：无法连接服务端';
    return 'HTTP ' + status + (code ? (' ' + code) : '');
  }

  // 组包 + 签名 + 发送。sigText 为已填好 {pc_id}|{ts}|{nonce} 的签名串前缀。
  function callApi(path, sigPrefix, extra) {
    return W.ensureIdentity().then(function (me) {
      var ts = Math.floor(Date.now() / 1000);
      var nonce = W.b64u(crypto.getRandomValues(new Uint8Array(12)));
      var sigText = sigPrefix + me.id + '|' + ts + '|' + nonce;
      return W.sign(sigText).then(function (sig) {
        var body = Object.assign({
          pc_pub: me.pub, pc_id: me.id, ts: ts, nonce: nonce, sig: sig
        }, extra || {});
        return fetch(API_BASE + path, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(body)
        }).then(function (r) {
          return r.json().catch(function () { return {}; }).then(function (data) {
            return { status: r.status, data: data, sent: body };
          });
        });
      });
    });
  }

  function fmtTs(sec) {
    if (!sec) return '—';
    try { return new Date(Number(sec) * 1000).toLocaleString(); } catch (e) { return String(sec); }
  }

  function render() {
    if (!elBody) return;
    elBody.innerHTML = '';

    if (state.phase === 'loading') {
      elTitle.textContent = '授权状态';
      elDot.className = '';
      elBody.innerHTML = '<div class="auth-row">正在查询本机授权状态…</div>';
      return;
    }

    if (state.phase === 'auth' && state.info) {
      var d = state.info;
      elTitle.textContent = '已授权';
      elDot.className = 'ok';
      var collapsed = isCollapsed();
      // 折叠时把面板底部的提示行一并收起，只留一行摘要
      var hintEl = (root.querySelector ? root.querySelector('.auth-hint') : null);
      if (hintEl) hintEl.style.display = collapsed ? 'none' : '';
      // 折叠/展开切换条（已授权默认折叠成一行摘要；状态持久化在 localStorage）
      var head = document.createElement('div');
      head.className = 'auth-toggle';
      head.style.cssText = 'cursor:pointer;user-select:none;display:flex;align-items:center;gap:6px;font-weight:600;padding:2px 0';
      head.setAttribute('role', 'button');
      head.setAttribute('tabindex', '0');
      head.setAttribute('aria-expanded', collapsed ? 'false' : 'true');
      var pair = document.createElement('span');
      pair.textContent = collapsed ? '已授权 · 点击展开' : '已授权 · 点击收起';
      head.appendChild(pair);
      var arrow = document.createElement('span');
      arrow.style.cssText = 'color:#5a606c';
      arrow.textContent = collapsed ? '▸' : '▾';
      head.appendChild(arrow);
      var onToggle = function () { setCollapsed(!collapsed); render(); };
      head.onclick = onToggle;
      head.onkeydown = function (ev) {
        if (ev && (ev.key === 'Enter' || ev.key === ' ')) { ev.preventDefault(); onToggle(); }
      };
      elBody.appendChild(head);

      if (collapsed) {
        if (elRes) { elRes.textContent = state.err || ''; elRes.className = 'auth-res' + (state.err ? ' err' : ''); }
        return;
      }

      var rows = [];
      rows.push('<div class="auth-row"><span class="k">授权手机</span><span class="v">' +
        (d.approver_prefix || '—') + '</span></div>');
      rows.push('<div class="auth-row"><span class="k">配对时间</span><span class="v">' + fmtTs(d.ts) + '</span></div>');
      rows.push('<div class="auth-row"><span class="k">最近在线</span><span class="v">' + fmtTs(d.last_seen) + '</span></div>');
      rows.push('<div class="auth-row"><span class="k">本机编号</span><span class="v mono">' + d.pc_id + '</span></div>');
      rows.push('<div class="auth-row"><span class="k">状态</span><span class="v">' +
        (d.revoked ? '已撤销' : '有效') + '</span></div>');
      var wrap = document.createElement('div');
      wrap.innerHTML = rows.join('');
      elBody.appendChild(wrap);

      var btn = document.createElement('button');
      btn.className = 'auth-btn danger';
      btn.textContent = state.busy ? '解除中…' : '解除本机授权';
      btn.disabled = state.busy;
      btn.onclick = onRevoke;
      elBody.appendChild(btn);
    } else {
      var hintEl2 = (root.querySelector ? root.querySelector('.auth-hint') : null);
      if (hintEl2) hintEl2.style.display = '';
      elTitle.textContent = '未授权';
      elDot.className = 'bad';
      var box = document.createElement('div');
      box.className = 'auth-row';
      box.textContent = state.phase === 'unauth'
        ? '本机尚未被任何手机授权；点下方按钮生成授权码，由手机在「管理电脑授权」里输入并确认。'
        : '授权状态未知，请稍后重试。';
      elBody.appendChild(box);

      var codeWrap = document.createElement('div');
      codeWrap.className = 'auth-code';
      if (state.pendingCode) {
        codeWrap.innerHTML = '<div class="auth-code-label">手机输入此授权码</div>' +
          '<div class="auth-code-value mono">' + state.pendingCode + '</div>' +
          '<div class="auth-code-ttl" id="authTtl">有效期 ' + Math.max(0, state.pendingTtl) + 's</div>';
      }
      elBody.appendChild(codeWrap);

      var gen = document.createElement('button');
      gen.className = 'auth-btn';
      gen.textContent = state.busy ? '请求中…' : '请求手机授权 / 生成授权码';
      gen.disabled = state.busy;
      gen.onclick = onRequestCode;
      elBody.appendChild(gen);
    }

    if (elRes) { elRes.textContent = state.err || ''; elRes.className = 'auth-res' + (state.err ? ' err' : ''); }
  }

  function startTtlCountdown() {
    if (state.ttlTimer) clearInterval(state.ttlTimer);
    state.ttlTimer = setInterval(function () {
      state.pendingTtl = Math.max(0, state.pendingTtl - 1);
      var t = document.getElementById('authTtl');
      if (t) t.textContent = '有效期 ' + state.pendingTtl + 's';
      if (state.pendingTtl <= 0) { clearInterval(state.ttlTimer); state.ttlTimer = null; }
    }, 1000);
  }

  function pollStatus() {
    if (!W) { setErr('身份模块缺失（WasabiId47）'); return; }
    callApi('/link/pair/pc-status', 'pc_status|', {}).then(function (r) {
      if (r.status === 200 && r.data && r.data.ok) {
        var wasAuth = state.phase === 'auth';
        state.info = r.data;
        state.phase = r.data.authorized ? 'auth' : 'unauth';
        if (r.data.authorized) {
          state.pendingCode = ''; state.pendingTtl = 0;
          // ③ 冗余信号：从未授权翻转为已授权时通知 PC 配对码弹窗收起
          if (!wasAuth) {
            try { window.dispatchEvent(new CustomEvent('wasabi-link-paired', { detail: r.data })); } catch (e) {}
          }
        }
        state.err = '';
      } else {
        // 自查失败不翻转已授权态，避免一次网络抖动把面板打回未授权
        state.err = errMap(r.status, r.data);
      }
      render();
    }).catch(function (e) {
      state.err = '网络失败：' + (e && e.message ? e.message : e);
      render();
    });
  }

  function onRequestCode() {
    // 复用既有信令流程：走页面内 boot（兜底上次房间），服务端未信任时回 NOT_PAIRED 帧带 pair_code。
    // 顶栏「重连」在 cfg 已清空时不动作，这里直接调全局 __boot({}) 触发一次重连取码。
    state.err = '';
    try {
      if (typeof window.__boot === 'function') { window.__boot({}); return; }
      var rejoin = document.getElementById('rejoin');
      if (rejoin) rejoin.click();
    } catch (e) { state.err = '重连失败：' + (e && e.message ? e.message : e); render(); }
  }

  function onRevoke() {
    if (state.busy) return;
    state.busy = true; state.err = ''; render();
    callApi('/link/pair/revoke', 'revoke_self|', { self: true }).then(function (r) {
      state.busy = false;
      if (r.status === 200 && r.data && r.data.ok) {
        // 撤销成功：等下一次自查确认 authorized:false / revoked:true
        state.err = '已解除本机授权（closed=' + (r.data.closed != null ? r.data.closed : '—') + '）';
        pollStatus();
      } else {
        state.err = errMap(r.status, r.data);
        render();
      }
    }).catch(function (e) {
      state.busy = false;
      state.err = '网络失败：' + (e && e.message ? e.message : e);
      render();
    });
  }

  // 服务端未信任回 NOT_PAIRED 帧（raw frame 经 wasabi-link-pc.js 派发）：带 8 位码 + ttl。
  window.addEventListener('wasabi-link-error', function (ev) {
    var m = ev.detail || {};
    if (m.code === 'NOT_PAIRED' || m.why === 'NOT_PAIRED') {
      if (m.pair_code) {
        state.pendingCode = m.pair_code;
        state.pendingTtl = Number(m.pair_ttl) || 300;
        startTtlCountdown();
      }
      if (state.phase === 'loading') state.phase = 'unauth';
      render();
    }
  });

  // 初次自查 + 周期轮询
  pollStatus();
  setInterval(pollStatus, POLL_MS);
})();
