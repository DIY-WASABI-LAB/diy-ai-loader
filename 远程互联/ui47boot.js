/* 4.7 PC 装载器：未配对大字码 + 300s 倒计时 + 过期换码 + 配对成功自动入房 + 九码文案 */
(function () {
  if (!window.WasabiId47) { try { console.warn('[id47] module missing'); } catch (e) {} return; }

  var RETRY_MS = 5000;        // pending 期间主动重连节奏：5s 一次；pair 接口限流 10/min/IP，轮询另计
  var PAIR_POLL_MS = 6000;    // 授权状态兜底轮询节奏（比对列表条目 added_ts）
  var SUCCESS_SHOW_MS = 1500; // 「授权成功」文案展示时长，到点即收起，绝不卡在倒计时上
  var CURRENT = null;         // { code, expiresAt, sinceTs }
  var retryTimer = null, pollTimer = null, successTimer = null;
  var ctl = null, box = null, lastErr = null;

  function ensureBox() {
    if (box && document.body.contains(box)) return box;
    var exist = document.getElementById('id47-pcode');
    if (exist) { box = exist; box.innerHTML = ''; return box; }
    box = document.createElement('div');
    box.id = 'id47-pcode';
    box.style.cssText = 'position:fixed;left:50%;top:10%;transform:translateX(-50%);z-index:99998;background:#0e1219;border:1px solid #2a3242;border-radius:16px;padding:18px 24px;min-width:340px;max-width:520px;color:#e8ecf3;font:14px/1.6 -apple-system,"Microsoft YaHei",sans-serif;display:none;box-shadow:0 12px 40px rgba(0,0,0,.5)';
    document.body.appendChild(box);
    return box;
  }

  function showCode(code, ttl) {
    var b = ensureBox();
    b.style.display = 'block';
    if (!ctl) ctl = window.WasabiId47.mountPcCode(b, {
      onExpired: function () {
        // 倒计时归零只作超时兜底：换新码，不再是唯一关闭路径
        CURRENT = null;
        doRetry(true);
      }
    });
    ctl.show(code, ttl || 300);
    CURRENT = { code: code, expiresAt: Date.now() + (Number(ttl) || 300) * 1000, sinceTs: Math.floor(Date.now() / 1000) };
    startRetry();
    startPairPoll();
  }

  function showFatal(code, detail) {
    var b = ensureBox();
    b.style.display = 'block';
    ctl = null;
    var d = detail || {};
    if (code === 'CLIENT_OUTDATED') {
      b.innerHTML = '<div style="font-size:17px;font-weight:700">客户端版本过旧</div>' +
        '<div style="color:#8b96a8;margin:8px 0 12px">当前版本低于 ' + (d.minVersion || '5.0.0') + '，无法接入</div>' +
        '<a href="' + (d.download || 'https://jiemoai.work/download') + '" style="display:block;text-align:center;background:#3b82f6;color:#fff;border-radius:10px;padding:12px;text-decoration:none;font-weight:600">下载最新装载器</a>' +
        '<div style="color:#5f6b7d;margin-top:8px;font-size:12px;word-break:break-all">' + (d.download || 'https://jiemoai.work/download') + '</div>';
      return;
    }
    b.innerHTML = '<div style="font-size:17px;font-weight:700;margin-bottom:6px">无法接入信令</div>' +
      '<div style="color:#e8ecf3">' + window.WasabiId47.errText(code) + '</div>' +
      '<div style="color:#5f6b7d;margin-top:6px;font-size:12px">错误码：' + code + '</div>';
  }

  function doRetry(force) {
    // 主动重连：审批通过后靠这次新 socket 拿到 joined 帧；
    // __link47Reconnect 由 wasabi-link-pc.js 注册到当前链路实例（reconnect() 会清零退避计数）
    try { if (window.__link47Reconnect) window.__link47Reconnect(); } catch (e) {}
  }

  function startRetry() {
    if (retryTimer) return;
    retryTimer = setInterval(function () {
      if (!CURRENT) return;                  // 没有待配对状态就不打扰
      if (Date.now() >= CURRENT.expiresAt) { CURRENT = null; doRetry(true); return; }
      doRetry(false);
    }, RETRY_MS);
  }

  function stopRetry() {
    if (retryTimer) { clearInterval(retryTimer); retryTimer = null; }
    if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
    if (successTimer) { clearTimeout(successTimer); successTimer = null; }
  }

  // ③ 兜底信号：轮询授权列表，出现「晚于本码生成时间」的未撤销条目即视为已审批。
  // 与 ① wasabi-link-joined 互为冗余；任一路先到都走同一套收起流程。
  function startPairPoll() {
    if (pollTimer) return;
    pollTimer = setInterval(function () {
      if (!CURRENT) return;
      var W = window.WasabiId47;
      if (!W || !W.list) return;
      W.list('https://jiemoai.work').then(function (res) {
        if (!CURRENT) return;
        var items = ((res && res.data) || {}).items || [];
        var since = CURRENT.sinceTs - 30; // 30s 时钟/落表宽限
        var hit = items.some(function (it) {
          return it && !it.revoked && Number(it.added_ts) >= since;
        });
        if (hit) onPaired('pair-list');
      }).catch(function () { /* 单次轮询失败不打断，下轮再试 */ });
    }, PAIR_POLL_MS);
  }

  // 配对成功统一入口：立刻停掉倒计时/重试/轮询，短暂展示「配对成功」后整窗收起。
  function onPaired(source) {
    if (!CURRENT) return;
    stopRetry();
    CURRENT = null;
    try {
      if (ctl) ctl.markSuccess('授权成功');
      else if (box) box.innerHTML = '<div style="font-size:17px;font-weight:700;color:#22c55e;text-align:center">授权成功</div>';
    } catch (e) {}
    // 审批通过后主动补一次 join，确保拿到 joined 帧（① 信号）；补连失败也不影响本窗收起
    doRetry(false);
    successTimer = setTimeout(function () {
      successTimer = null;
      if (ctl) { try { ctl.hide(); } catch (e) {} }
      if (box) box.style.display = 'none';
    }, SUCCESS_SHOW_MS);
  }

  function stopAll() {
    stopRetry();
    CURRENT = null;
    if (ctl) { try { ctl.hide(); } catch (e) {} }
    if (box) box.style.display = 'none';
  }

  window.addEventListener('wasabi-link-error', function (ev) {
    var m = (ev && ev.detail) || {};
    var code = m.code || m.why || '';
    if (!code) return;
    lastErr = m;
    if (code === 'NOT_PAIRED') {
      var pc = String(m.pair_code || '').toUpperCase();
      var ttl = Number(m.pair_ttl) || 300;
      if (!CURRENT || Date.now() >= CURRENT.expiresAt || String(CURRENT.code) !== pc) {
        if (!CURRENT || Date.now() >= CURRENT.expiresAt) showCode(pc, ttl);
      }
      startRetry();
      return;
    }
    if (code === 'CLIENT_OUTDATED' || code === 'ID_INVALID' || code === 'BAD_SIG' || code === 'PAIR_LIMIT') {
      stopAll();
      showFatal(code, m);
      return;
    }
    // 其余错误码一律出文案，不写“连接失败”
    showFatal(code, m);
  });

  // ① 信令 joined 帧：服务端确认本机已凭已授权身份入房
  window.addEventListener('wasabi-link-joined', function () {
    onPaired('joined');
  });

  // ③ 冗余信号：授权面板自查到 authorized:true 时补发的事件
  window.addEventListener('wasabi-link-paired', function () {
    onPaired('panel');
  });

  window.__id47PcState = function () {
    return { code: CURRENT && CURRENT.code, expiresAt: CURRENT && CURRENT.expiresAt, lastErr: lastErr && (lastErr.code || null) };
  };
})();
