# ---------- DSH 插件双向登记：装载器主动登记/心跳 ----------
# 20261228：按 R9C1 约定，装载器启动完成、槽位4启停/配置变化时立即 POST 登记，
# 运行期间后台线程每 10 秒重发一次（插件 TTL 30s）；任何失败静默忽略，不阻塞主流程、不放 API Key/token。
$script:DshRegistrarUrl = 'http://127.0.0.1:18780/v1/loader/register'
$script:DshRegistrarStarted = $false

function Get-DshLoaderVersion {
    $ver = '1.00'
    try {
        $vp = Join-Path $script:AppDir 'VERSION'
        if (Test-Path -LiteralPath $vp) {
            foreach ($ln in @(Get-Content -LiteralPath $vp -Encoding UTF8)) {
                $t = ([string]$ln).Trim()
                if ($t -and -not $t.StartsWith('#')) { $ver = $t; break }
            }
        }
    } catch { }
    return $ver
}

function Get-DshLoaderRegistrarPayload {
    try {
        $hubPort = 1237
        $controlPort = 0
        $phase = 'stop'
        $port = 1237
        $label = '模型4 · API转发（书库、P2P同用）'
        $enabled = $false

        try {
            if ($script:RuntimeStatePath -and (Test-Path -LiteralPath $script:RuntimeStatePath)) {
                $st = Get-Content -LiteralPath $script:RuntimeStatePath -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($st) {
                    if ($st.hubPort) { $hubPort = [int]$st.hubPort }
                    if ($st.controlPort) { $controlPort = [int]$st.controlPort }
                    $ss4 = @($st.slots | Where-Object { [int]$_.idx -eq 4 } | Select-Object -First 1)
                    if ($ss4) {
                        if ($ss4.phase) { $phase = [string]$ss4.phase }
                        if ($ss4.port) { $port = [int]$ss4.port }
                        if ($ss4.label) { $label = [string]$ss4.label }
                        $enabled = ($phase -eq 'run')
                    }
                }
            }
        } catch { }

        try { if ($script:CtlPort -and [int]$script:CtlPort -gt 0) { $controlPort = [int]$script:CtlPort } } catch { }

        try {
            if ($script:Slots -and $script:Slots.Count -ge 4) {
                $s4 = $script:Slots[3]
                if ($s4) {
                    $ph2 = ''
                    try { $ph2 = [string](Get-SlotPhase $s4) } catch { }
                    if ($ph2) { $phase = $ph2 }
                    try { $p2 = [int](Get-SlotPortOf $s4); if ($p2 -gt 0) { $port = $p2 } } catch { }
                    try {
                        $lb2 = ([string]$s4.Name + ' · ' + (Get-SlotKindLabel ([string]$s4.Kind))).Trim()
                        if ($lb2 -and $lb2 -ne '·') { $label = $lb2 }
                    } catch { }
                    $enabled = ($phase -eq 'run')
                }
            }
        } catch { }

        $models = New-Object System.Collections.ArrayList
        [void]$models.Add('dsh-screen')
        try {
            if ($script:Slots -and $script:Slots.Count -ge 4) {
                $s4m = $script:Slots[3]
                if ($s4m -and (Is-ApiHubSlot $s4m)) {
                    for ($i = 1; $i -le 3; $i++) {
                        $pn = 'API' + [string]$i
                        $en = [string](Get-SlotIni $s4m ($pn + '启用'))
                        if ($en -eq '1') {
                            $nm = [string](Get-SlotIni $s4m ($pn + '名称'))
                            if (-not $nm) { $nm = [string](Get-SlotIni $s4m ($pn + '模型')) }
                            if ($nm -and -not $models.Contains($nm)) { [void]$models.Add($nm) }
                        }
                    }
                }
            }
        } catch { }

        $obj = [ordered]@{
            name        = '模型装载器'
            version     = (Get-DshLoaderVersion)
            pid         = $PID
            hubPort     = [int]$hubPort
            controlPort = [int]$controlPort
            model       = 'dsh-screen'
            models      = [string[]]$models.ToArray()
            slot4       = [ordered]@{
                phase   = [string]$phase
                enabled = [bool]$enabled
                port    = [int]$port
                label   = [string]$label
            }
        }
        return ($obj | ConvertTo-Json -Depth 4 -Compress)
    } catch {
        return ''
    }
}

function Ensure-DshLoaderRegistrarType {
    try {
        if ('DshLoaderRegistrar' -as [type]) { return $true }
        $code = @'
using System;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;

public class DshLoaderRegistrar {
    private static readonly object SyncRoot = new object();
    private static string _url = "http://127.0.0.1:18780/v1/loader/register";
    private static string _payload = "";
    private static Thread _thread = null;
    private static AutoResetEvent _wake = new AutoResetEvent(false);
    private static volatile bool _stop = false;
    public static long LastAttemptTicks = 0;
    public static long LastOkTicks = 0;
    public static int LastStatus = 0;
    public static string LastError = "";

    public static void Start(string url, string payload) {
        lock (SyncRoot) {
            if (!string.IsNullOrEmpty(url)) { _url = url; }
            _payload = payload ?? "";
            if (_thread != null && _thread.IsAlive) {
                _wake.Set();
                return;
            }
            _stop = false;
            _thread = new Thread(Loop);
            _thread.IsBackground = true;
            _thread.Start();
        }
    }

    public static void Update(string payload) {
        lock (SyncRoot) { _payload = payload ?? ""; }
        try { _wake.Set(); } catch { }
    }

    public static void Stop() {
        _stop = true;
        try { _wake.Set(); } catch { }
        Thread t;
        lock (SyncRoot) { t = _thread; _thread = null; }
        if (t != null && t.IsAlive) { try { t.Join(500); } catch { } }
    }

    private static void Loop() {
        while (!_stop) {
            SendOnce();
            try { _wake.WaitOne(10000); } catch { Thread.Sleep(1000); }
        }
    }

    private static string ReadToken() {
        try {
            string path = Environment.GetEnvironmentVariable("DSH_PHONE_CAST_TOKEN_FILE");
            if (string.IsNullOrEmpty(path) || path.Trim().Length == 0) {
                string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                if (string.IsNullOrEmpty(local)) {
                    local = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "AppData", "Local");
                }
                path = Path.Combine(local, "DiyGoSync", "dsh-phone-cast.token");
            }
            if (!File.Exists(path)) { return ""; }
            string token = File.ReadAllText(path, Encoding.UTF8).Trim(new char[] { '\uFEFF', ' ', '\t', '\r', '\n' });
            if (token.Length < 16 || token.Length > 256) { return ""; }
            for (int i = 0; i < token.Length; i++) {
                char c = token[i];
                bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                          (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '~' || c == '-';
                if (!ok) { return ""; }
            }
            return token;
        } catch {
            return "";
        }
    }

    private static void SendOnce() {
        string payload;
        lock (SyncRoot) { payload = _payload; }
        if (string.IsNullOrEmpty(payload)) { return; }
        try {
            LastAttemptTicks = DateTime.UtcNow.Ticks;
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(_url);
            req.Method = "POST";
            req.ContentType = "application/json; charset=utf-8";
            req.Timeout = 1500;
            req.ReadWriteTimeout = 1500;
            req.KeepAlive = false;
            string token = ReadToken();
            if (!string.IsNullOrEmpty(token)) {
                req.Headers[HttpRequestHeader.Authorization] = "Bearer " + token;
            }
            byte[] body = Encoding.UTF8.GetBytes(payload);
            req.ContentLength = body.Length;
            using (Stream rs = req.GetRequestStream()) { rs.Write(body, 0, body.Length); }
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse()) {
                LastStatus = (int)resp.StatusCode;
                using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) { sr.ReadToEnd(); }
                if (LastStatus >= 200 && LastStatus < 300) {
                    LastOkTicks = DateTime.UtcNow.Ticks;
                    LastError = "";
                } else {
                    LastError = "HTTP " + LastStatus;
                }
            }
        } catch (Exception ex) {
            LastStatus = 0;
            LastError = ex.GetType().Name + ": " + ex.Message;
        }
    }
}
'@
        Add-Type -TypeDefinition $code -Language CSharp -ErrorAction Stop
        return $true
    } catch {
        return $false
    }
}

function Start-DshLoaderRegistrar {
    try {
        if (-not (Ensure-DshLoaderRegistrarType)) { return }
        $payload = Get-DshLoaderRegistrarPayload
        if (-not $payload) { $payload = '{"name":"模型装载器"}' }
        [DshLoaderRegistrar]::Start($script:DshRegistrarUrl, $payload)
        $script:DshRegistrarStarted = $true
    } catch { }
}

function Update-DshLoaderRegistrar {
    try {
        if (-not ('DshLoaderRegistrar' -as [type])) {
            if (-not (Ensure-DshLoaderRegistrarType)) { return }
        }
        $payload = Get-DshLoaderRegistrarPayload
        if (-not $payload) { return }
        if (-not $script:DshRegistrarStarted) {
            [DshLoaderRegistrar]::Start($script:DshRegistrarUrl, $payload)
            $script:DshRegistrarStarted = $true
            return
        }
        [DshLoaderRegistrar]::Update($payload)
    } catch { }
}

function Stop-DshLoaderRegistrar {
    try {
        if ('DshLoaderRegistrar' -as [type]) { [DshLoaderRegistrar]::Stop() }
        $script:DshRegistrarStarted = $false
    } catch { }
}