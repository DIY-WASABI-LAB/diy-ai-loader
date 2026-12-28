# ==================== 本机 /control/v1 控制面 ====================
# 设计边界：
# - 只监听 127.0.0.1 的随机端口；端口与随机 token 写入本机「运行状态.json」。
# - token 只进本机状态文件，不进入广播给 P2P 页面的 Get-RemoteStatusObj 对象。
# - 请求由后台 C# TcpListener 收下并排队，由 WinForms UI 线程的定时器处理，
#   避免从 HTTP 线程直接操作槽位/INI/UI。VC 采用 A 方案：本机引擎在变音器，
#   装载器只管理模型清单、槽位代次、租约和受信本机请求的 modelPath。
Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;

public sealed class ModelLoaderControlRequest
{
    public string Method;
    public string Path;
    public string Query;
    public string Body;
    public long Id;

    private readonly object _sync = new object();
    private readonly ManualResetEventSlim _done = new ManualResetEventSlim(false);
    private int _status = 500;
    private string _responseBody = "";

    public void Respond(int status, string body)
    {
        lock (_sync)
        {
            if (_done.IsSet) { return; }
            _status = status;
            _responseBody = body ?? "";
            _done.Set();
        }
    }

    public bool WaitForResponse(int milliseconds)
    {
        return _done.Wait(milliseconds);
    }

    public bool HasResponse
    {
        get { return _done.IsSet; }
    }

    public int ResponseStatus
    {
        get { return _status; }
    }

    public string ResponseBody
    {
        get { return _responseBody; }
    }
}

public sealed class ModelLoaderControlServer
{
    private readonly string _token;
    private readonly ConcurrentQueue<ModelLoaderControlRequest> _queue = new ConcurrentQueue<ModelLoaderControlRequest>();
    private TcpListener _listener;
    private Thread _acceptThread;
    private volatile bool _running;
    private long _nextId;

    public int Port { get; private set; }

    public ModelLoaderControlServer(string token)
    {
        _token = token ?? "";
    }

    public int Start()
    {
        _listener = new TcpListener(IPAddress.Loopback, 0);
        _listener.Start(64);
        Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
        _running = true;
        _acceptThread = new Thread(AcceptLoop);
        _acceptThread.IsBackground = true;
        _acceptThread.Name = "ModelLoaderControlAccept";
        _acceptThread.Start();
        return Port;
    }

    public void Stop()
    {
        _running = false;
        try { if (_listener != null) { _listener.Stop(); } } catch { }
        ModelLoaderControlRequest remaining;
        while (_queue.TryDequeue(out remaining))
        {
            try
            {
                remaining.Respond(503, "{\"result\":\"error\",\"code\":\"loader_offline\",\"message\":\"control server stopping\",\"retryable\":true}");
            }
            catch { }
        }
    }

    public ModelLoaderControlRequest[] Drain()
    {
        List<ModelLoaderControlRequest> list = new List<ModelLoaderControlRequest>();
        ModelLoaderControlRequest r;
        while (_queue.TryDequeue(out r)) { list.Add(r); }
        return list.ToArray();
    }

    private void AcceptLoop()
    {
        while (_running)
        {
            TcpClient client = null;
            try
            {
                client = _listener.AcceptTcpClient();
            }
            catch
            {
                if (!_running) { break; }
                continue;
            }

            try
            {
                ThreadPool.QueueUserWorkItem(delegate(object state)
                {
                    HandleClient((TcpClient)state);
                }, client);
            }
            catch
            {
                try { client.Close(); } catch { }
            }
        }
    }

    private static int FindHeaderEnd(byte[] data, int count)
    {
        for (int i = 3; i < count; i++)
        {
            if (data[i - 3] == 13 && data[i - 2] == 10 && data[i - 1] == 13 && data[i] == 10)
            {
                return i - 3;
            }
        }
        return -1;
    }

    private static string ReadHeaderLine(byte[] data, int limit, ref int pos, out bool ok)
    {
        ok = false;
        int start = pos;
        for (int i = start; i + 1 < limit; i++)
        {
            if (data[i] == 13 && data[i + 1] == 10)
            {
                pos = i + 2;
                ok = true;
                return Encoding.UTF8.GetString(data, start, i - start);
            }
        }
        return "";
    }

    private void HandleClient(TcpClient client)
    {
        using (client)
        {
            NetworkStream stream = null;
            try
            {
                client.ReceiveTimeout = 10000;
                client.SendTimeout = 10000;
                stream = client.GetStream();

                byte[] headerBuf = new byte[32768];
                int used = 0;
                int headerEnd = -1;
                while (used < headerBuf.Length)
                {
                    int read = stream.Read(headerBuf, used, Math.Min(1024, headerBuf.Length - used));
                    if (read <= 0) { return; }
                    used += read;
                    headerEnd = FindHeaderEnd(headerBuf, used);
                    if (headerEnd >= 0) { break; }
                }

                if (headerEnd < 0)
                {
                    Send(stream, 400, "{\"result\":\"error\",\"code\":\"invalid_request\",\"message\":\"incomplete HTTP headers\",\"retryable\":false}");
                    return;
                }

                int pos = 0;
                bool ok;
                string requestLine = ReadHeaderLine(headerBuf, headerEnd + 2, ref pos, out ok);
                if (!ok)
                {
                    Send(stream, 400, "{\"result\":\"error\",\"code\":\"invalid_request\",\"message\":\"missing request line\",\"retryable\":false}");
                    return;
                }

                string[] parts = requestLine.Split(' ');
                if (parts.Length < 3)
                {
                    Send(stream, 400, "{\"result\":\"error\",\"code\":\"invalid_request\",\"message\":\"malformed request line\",\"retryable\":false}");
                    return;
                }

                string method = parts[0].ToUpperInvariant();
                string target = parts[1];
                Dictionary<string, string> headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                while (pos < headerEnd)
                {
                    string line = ReadHeaderLine(headerBuf, headerEnd + 2, ref pos, out ok);
                    if (!ok) { break; }
                    int colon = line.IndexOf(':');
                    if (colon > 0)
                    {
                        headers[line.Substring(0, colon).Trim()] = line.Substring(colon + 1).Trim();
                    }
                }

                int contentLength = 0;
                string lengthText;
                if (headers.TryGetValue("Content-Length", out lengthText))
                {
                    int.TryParse(lengthText, out contentLength);
                }
                if (contentLength < 0 || contentLength > 1048576)
                {
                    Send(stream, 413, "{\"result\":\"error\",\"code\":\"invalid_request\",\"message\":\"request body too large\",\"retryable\":false}");
                    return;
                }

                int headerLength = headerEnd + 4;
                MemoryStream bodyStream = new MemoryStream();
                int already = used - headerLength;
                if (already > 0)
                {
                    bodyStream.Write(headerBuf, headerLength, Math.Min(already, contentLength));
                }
                byte[] rest = new byte[8192];
                while (bodyStream.Length < contentLength)
                {
                    int need = contentLength - (int)bodyStream.Length;
                    int read = stream.Read(rest, 0, Math.Min(rest.Length, need));
                    if (read <= 0) { break; }
                    bodyStream.Write(rest, 0, read);
                }
                byte[] bodyBytes = bodyStream.ToArray();
                string bodyText = Encoding.UTF8.GetString(bodyBytes, 0, Math.Min(bodyBytes.Length, contentLength));

                string auth = "";
                string value;
                if (headers.TryGetValue("Authorization", out value)) { auth = value ?? ""; }
                string presented = "";
                if (auth.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
                {
                    presented = auth.Substring(7).Trim();
                }
                if (presented.Length == 0 && headers.TryGetValue("X-Control-Token", out value))
                {
                    presented = (value ?? "").Trim();
                }
                if (_token.Length == 0 || presented != _token)
                {
                    Send(stream, 401, "{\"result\":\"error\",\"code\":\"unauthorized\",\"message\":\"invalid control token\",\"retryable\":false}");
                    return;
                }

                string requestPath = target;
                string requestQuery = "";
                int q = target.IndexOf('?');
                if (q >= 0)
                {
                    requestPath = target.Substring(0, q);
                    requestQuery = target.Substring(q + 1);
                }

                ModelLoaderControlRequest req = new ModelLoaderControlRequest();
                req.Method = method;
                req.Path = requestPath;
                req.Query = requestQuery;
                req.Body = bodyText;
                req.Id = Interlocked.Increment(ref _nextId);
                _queue.Enqueue(req);

                if (!req.WaitForResponse(300000))
                {
                    Send(stream, 504, "{\"result\":\"error\",\"code\":\"timeout\",\"message\":\"control request timed out\",\"retryable\":true}");
                    return;
                }
                Send(stream, req.ResponseStatus, req.ResponseBody);
            }
            catch (Exception ex)
            {
                try
                {
                    if (stream != null)
                    {
                        Send(stream, 500, "{\"result\":\"error\",\"code\":\"internal_error\",\"message\":\"" + EscapeJson(ex.Message) + "\",\"retryable\":true}");
                    }
                }
                catch { }
            }
        }
    }

    private static string EscapeJson(string s)
    {
        if (s == null) { return ""; }
        return s.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\r", "\\r").Replace("\n", "\\n");
    }

    private static void Send(NetworkStream stream, int status, string body)
    {
        byte[] bodyBytes = Encoding.UTF8.GetBytes(body ?? "");
        string head = "HTTP/1.1 " + status + " " + Reason(status) + "\r\n" +
                      "Content-Type: application/json; charset=utf-8\r\n" +
                      "Content-Length: " + bodyBytes.Length + "\r\n" +
                      "Cache-Control: no-store\r\n" +
                      "Connection: close\r\n\r\n";
        byte[] headBytes = Encoding.ASCII.GetBytes(head);
        stream.Write(headBytes, 0, headBytes.Length);
        stream.Write(bodyBytes, 0, bodyBytes.Length);
        stream.Flush();
    }

    private static string Reason(int status)
    {
        switch (status)
        {
            case 200: return "OK";
            case 400: return "Bad Request";
            case 401: return "Unauthorized";
            case 403: return "Forbidden";
            case 404: return "Not Found";
            case 405: return "Method Not Allowed";
            case 409: return "Conflict";
            case 413: return "Payload Too Large";
            case 500: return "Internal Server Error";
            case 503: return "Service Unavailable";
            case 504: return "Gateway Timeout";
            default: return "OK";
        }
    }
}
'@

$script:CtlToken = ''
$script:CtlPort = 0
$script:CtlServer = $null
$script:CtlTimer = $null
$script:CtlLoads = @{}
$script:CtlLoadsByLoadId = @{}
$script:CtlLeases = @{}
$script:CtlWaiters = New-Object System.Collections.ArrayList
$script:CtlSnapshot = 1
$script:CtlSlotGen = @{ 1 = 1; 2 = 1; 3 = 1 }
$script:CtlVcCache = @()
$script:CtlVcCacheAt = [DateTime]::MinValue
$script:CtlAsrCache = @()
$script:CtlAsrCacheAt = [DateTime]::MinValue
$script:CtlDraining = $false

function New-CtlToken {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { try { $rng.Dispose() } catch { } }
    return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function New-CtlId([string]$Prefix) {
    return ([string]$Prefix + [Guid]::NewGuid().ToString('N'))
}

function Get-CtlCanonicalPath([string]$Path) {
    if (-not $Path) { return '' }
    $full = [string]$Path
    try { $full = [IO.Path]::GetFullPath($full) } catch { }
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    return $full.ToLowerInvariant()
}

function Get-CtlModelId([string]$Kind, [string]$Path) {
    $canon = Get-CtlCanonicalPath $Path
    $text = ([string]$Kind).ToLowerInvariant() + '|' + $canon
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $hash = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))
            $hex = ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
            return $hex.Substring(0, 16)
        } finally {
            try { $sha.Dispose() } catch { }
        }
    } catch { return '' }
}

function ConvertTo-CtlJson($Obj) {
    try { return (ConvertTo-Json -InputObject $Obj -Depth 10 -Compress) }
    catch { return '{"result":"error","code":"internal_error","message":"json serialization failed","retryable":false}' }
}

function Send-CtlResponse($Req, [int]$Status, $Obj) {
    if ($Obj -is [System.Collections.IDictionary]) {
        try {
            if (-not $Obj.Contains('loaderInstanceId') -and $script:CtlLoaderInstanceId) {
                $Obj['loaderInstanceId'] = [string]$script:CtlLoaderInstanceId
            }
        } catch { }
    }
    $json = ''
    if ($Obj -is [string]) { $json = $Obj } else { $json = ConvertTo-CtlJson $Obj }
    try { $Req.Respond($Status, $json) } catch { }
}

function New-CtlError([string]$Code, [string]$Message, [bool]$Retryable = $false) {
    $o = [ordered]@{}
    $o.result = 'error'
    $o.code = $Code
    $o.message = $Message
    $o.retryable = $Retryable
    return $o
}

function Get-CtlQueryValue([string]$Query, [string]$Key) {
    if (-not $Query) { return '' }
    foreach ($pair in ($Query -split '&')) {
        if (-not $pair) { continue }
        $eq = $pair.IndexOf('=')
        if ($eq -lt 0) { $k = $pair; $v = '' }
        else { $k = $pair.Substring(0, $eq); $v = $pair.Substring($eq + 1) }
        try {
            $k = [Uri]::UnescapeDataString($k)
            $v = [Uri]::UnescapeDataString($v)
        } catch { }
        if ($k -eq $Key) { return $v }
    }
    return ''
}

function Get-CtlBody($Req) {
    $text = [string]$Req.Body
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return ($text | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
}

function Get-CtlPath([string]$Path) {
    $p = [string]$Path
    if ($p.Length -gt 1) { $p = $p.TrimEnd('/') }
    try { $p = [Uri]::UnescapeDataString($p) } catch { }
    return $p
}

function Get-CtlKindCapabilities([string]$Kind) {
    switch (([string]$Kind).ToLowerInvariant()) {
        'llm'    { return @('text') }
        'asr'    { return @('asr') }
        'tts'    { return @('audio') }
        'image'  { return @('image_gen') }
        'video'  { return @('video_gen') }
        'ocr'    { return @('ocr') }
        'music'  { return @('music', 'audio_gen') }
        'vc'     { return @('vc', 'realtime-vc') }
        'apihub' { return @('text') }
        default  { return @() }
    }
}

function Get-CtlKindDisplay([string]$Kind) {
    switch (([string]$Kind).ToLowerInvariant()) {
        'vc'    { return 'VC' }
        'asr'   { return 'ASR' }
        'llm'   { return '大语言' }
        'tts'   { return '语音合成' }
        'image' { return '图像' }
        'video' { return '视频' }
        'ocr'   { return 'OCR' }
        'music' { return '音乐' }
        default { return ([string]$Kind).ToUpperInvariant() }
    }
}

function Get-CtlEngineForKind([string]$Kind) {
    switch (([string]$Kind).ToLowerInvariant()) {
        'asr'    { return $AsrEnginePath }
        'tts'    { return $TtsEnginePath }
        'image'  { return $SdEnginePath }
        'video'  { return $SdEnginePath }
        'ocr'    { return $OcrEnginePath }
        'music'  { return $MusicEnginePath }
        'apihub' { return $HubEnginePath }
        'vc'     { return $VcEnginePath }
        default  { return $EnginePath }
    }
}

function ConvertTo-CtlModelState([string]$Phase) {
    switch ([string]$Phase) {
        'run'  { return 'running' }
        'load' { return 'loading' }
        default { return 'stopped' }
    }
}

function Format-CtlUtc([DateTime]$Time) {
    return $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Get-CtlModelDisplayName([string]$Path, [string]$Alias) {
    if ($Alias) { return $Alias }
    if (-not $Path) { return '' }
    $leaf = ''
    try { $leaf = Split-Path -Leaf $Path } catch { $leaf = $Path }
    if ($leaf -ieq 'int8' -or $leaf -ieq 'fp16') {
        try {
            $parent = Split-Path -Parent $Path
            if ($parent) {
                $parentLeaf = Split-Path -Leaf $parent
                if ($parentLeaf) { $leaf = $parentLeaf }
            }
        } catch { }
    }
    if ($leaf -match '(?i)meanvc2') { return 'MeanVC2 ONNX' }
    return $leaf
}

function Get-CtlSlotGeneration([int]$Slot) {
    if (-not $script:CtlSlotGen.ContainsKey($Slot)) { $script:CtlSlotGen[$Slot] = 1 }
    return [int]$script:CtlSlotGen[$Slot]
}

function Add-CtlSlotGeneration([int]$Slot) {
    if (-not $script:CtlSlotGen.ContainsKey($Slot)) { $script:CtlSlotGen[$Slot] = 1 }
    $script:CtlSlotGen[$Slot] = [int]$script:CtlSlotGen[$Slot] + 1
    $script:CtlSnapshot = [int]$script:CtlSnapshot + 1
    return [int]$script:CtlSlotGen[$Slot]
}

function Set-CtlSnapshotNext {
    $script:CtlSnapshot = [int]$script:CtlSnapshot + 1
}

function Get-CtlSlotByIndex([int]$Index) {
    try {
        if ($Index -ge 1 -and $Index -le $script:Slots.Count) { return $script:Slots[$Index - 1] }
    } catch { }
    return $null
}

function Get-CtlLeaseForSlot([int]$SlotIdx) {
    $now = [DateTime]::UtcNow
    foreach ($l in @($script:CtlLeases.Values)) {
        if (-not $l) { continue }
        if ([int]$l.Slot -ne $SlotIdx) { continue }
        if ([bool]$l.Revoked) { continue }
        if ($l.ExpiresAt -le $now) { continue }
        return $l
    }
    return $null
}

function Get-CtlLeaseForModel([string]$ModelId) {
    $now = [DateTime]::UtcNow
    foreach ($l in @($script:CtlLeases.Values)) {
        if (-not $l) { continue }
        if ([bool]$l.Revoked) { continue }
        if ($l.ExpiresAt -le $now) { continue }
        if ([string]$l.Kind -ne 'vc') { continue }
        if ([string]$l.ModelId -ne $ModelId) { continue }
        return $l
    }
    return $null
}

function Get-CtlActiveLeaseCountForSlot([int]$SlotIdx) {
    $now = [DateTime]::UtcNow
    $n = 0
    foreach ($l in @($script:CtlLeases.Values)) {
        if (-not $l) { continue }
        if ([int]$l.Slot -ne $SlotIdx) { continue }
        if ([bool]$l.Revoked) { continue }
        if ($l.ExpiresAt -le $now) { continue }
        $n++
    }
    return $n
}

function Get-CtlVcLeaseForSlot([int]$SlotIdx) {
    $now = [DateTime]::UtcNow
    foreach ($l in @($script:CtlLeases.Values)) {
        if (-not $l) { continue }
        if ([int]$l.Slot -ne $SlotIdx) { continue }
        if ([bool]$l.Revoked) { continue }
        if ($l.ExpiresAt -le $now) { continue }
        if ([string]$l.Kind -ne 'vc') { continue }
        return $l
    }
    return $null
}

function Test-CtlMeanVcDir([string]$Dir) {
    try {
        if (-not (Test-Path -LiteralPath (Join-Path $Dir 'pipeline.py') -PathType Leaf)) { return $false }
        if (-not (Test-Path -LiteralPath (Join-Path $Dir 'speaker.onnx') -PathType Leaf)) { return $false }
        if (-not (Test-Path -LiteralPath (Join-Path $Dir 'vocoder.onnx') -PathType Leaf)) { return $false }
        $dit120 = Join-Path $Dir 'dit_120ms.onnx'
        $dit40 = Join-Path $Dir 'dit_40ms.onnx'
        if ((Test-Path -LiteralPath $dit120 -PathType Leaf) -or (Test-Path -LiteralPath $dit40 -PathType Leaf)) { return $true }
    } catch { }
    return $false
}

function Get-CtlVcCatalog([bool]$Force = $false) {
    $now = Get-Date
    if (-not $Force -and $script:CtlVcCacheAt -and (($now - $script:CtlVcCacheAt).TotalSeconds -lt 15)) {
        return $script:CtlVcCache
    }
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($r in @($VcModelDir)) {
        if ($r -and (Test-Path -LiteralPath $r -PathType Container)) {
            if (-not $roots.Contains([string]$r)) { [void]$roots.Add([string]$r) }
        }
    }
    try {
        foreach ($r in @(Get-ModelRoots)) {
            if ($r -and (Test-Path -LiteralPath $r -PathType Container)) {
                if (-not $roots.Contains([string]$r)) { [void]$roots.Add([string]$r) }
            }
        }
    } catch { }
    foreach ($sl in @($script:Slots)) {
        try {
            if ([int]$sl.Idx -ge 1 -and [int]$sl.Idx -le 3 -and [string]$sl.Kind -eq 'vc') {
                $mp = [string](Get-SlotIni $sl '模型路径')
                if ($mp -and (Test-Path -LiteralPath $mp -PathType Container)) {
                    $rp = Split-Path -Parent $mp
                    if ($rp -and -not $roots.Contains([string]$rp)) { [void]$roots.Add([string]$rp) }
                }
            }
        } catch { }
    }
    $seen = @{}
    $models = New-Object System.Collections.ArrayList
    foreach ($root in $roots) {
        $queue = New-Object System.Collections.Queue
        $queue.Enqueue(@([string]$root, 0))
        $visited = 0
        while ($queue.Count -gt 0 -and $visited -lt 350) {
            $item = $queue.Dequeue()
            $dir = [string]$item[0]
            $depth = [int]$item[1]
            $visited++
            $full = $dir
            try { $full = [IO.Path]::GetFullPath($dir) } catch { }
            if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
            $key = $full.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            if (Test-CtlMeanVcDir $full) {
                $name = Get-CtlModelDisplayName $full ''
                $mid = Get-CtlModelId 'vc' $full
                [void]$models.Add((New-Object PSObject -Property @{
                    ModelId = $mid
                    Name = $name
                    Kind = 'vc'
                    Path = $full
                    EngineMode = 'local-client'
                    Capabilities = @('vc', 'realtime-vc')
                }))
                continue
            }
            if ($depth -lt 3) {
                $children = @()
                try { $children = @(Get-ChildItem -LiteralPath $full -Directory -Force -ErrorAction SilentlyContinue) } catch { $children = @() }
                foreach ($child in $children) {
                    $nm = [string]$child.Name
                    if ($nm -match '^(\.|__pycache__|node_modules|\.git|vendor|uvr)$') { continue }
                    $queue.Enqueue(@([string]$child.FullName, $depth + 1))
                }
            }
        }
    }
    $script:CtlVcCache = @($models.ToArray())
    $script:CtlVcCacheAt = $now
    return $script:CtlVcCache
}

function Get-CtlVcModelItem($Model) {
    $lease = Get-CtlLeaseForModel ([string]$Model.ModelId)
    $state = 'stopped'
    $slot = 0
    $generation = 0
    $progress = $null
    $inUse = $false
    if ($lease) {
        $state = [string]$lease.State
        $slot = [int]$lease.Slot
        $generation = Get-CtlSlotGeneration $slot
        $progress = $lease.Progress
        $inUse = $true
    } elseif ($Model.Path) {
        $candidate = Get-CtlCanonicalPath ([string]$Model.Path)
        foreach ($s in @($script:Slots)) {
            if ([int]$s.Idx -lt 1 -or [int]$s.Idx -gt 3) { continue }
            try {
                if ([string]$s.Kind -ne 'vc') { continue }
                $mp = [string](Get-SlotIni $s '模型路径')
                if ($mp -and ((Get-CtlCanonicalPath $mp) -eq $candidate)) {
                    $slot = [int]$s.Idx
                    $generation = Get-CtlSlotGeneration $slot
                    $phase = ''
                    try { $phase = [string](Get-SlotPhase $s) } catch { }
                    $state = ConvertTo-CtlModelState $phase
                    break
                }
            } catch { }
        }
    }
    $item = [ordered]@{}
    $item.modelId = [string]$Model.ModelId
    $item.name = [string]$Model.Name
    $item.kind = 'vc'
    $item.state = $state
    $item.capabilities = @('vc', 'realtime-vc')
    $item.engineMode = 'local-client'
    $item.modelPath = [string]$Model.Path
    $item.inUse = $inUse
    if ($slot -gt 0) {
        $item.slot = $slot
        $item.generation = $generation
    }
    if ($null -ne $progress) { $item.progress = $progress }
    return $item
}

function Get-CtlSlotView($Slot) {
    if (-not $Slot) { return $null }
    $idx = [int]$Slot.Idx
    $gen = Get-CtlSlotGeneration $idx
    $vcLease = Get-CtlVcLeaseForSlot $idx
    $llmLease = Get-CtlLlmLeaseForSlot $idx
    $llmPending = Get-CtlActiveLlmPendingLoad '' $idx
    $activeLeases = Get-CtlActiveLeaseCountForSlot $idx
    $state = 'stopped'
    $modelId = ''
    $modelName = ''
    $kind = [string]$Slot.Kind
    $modelPath = ''
    $endpoint = ''
    if ($llmPending) {
        $kind = 'llm'
        $state = 'loading'
        $modelId = [string]$llmPending.ModelId
        $modelName = [string]$llmPending.ModelName
        $modelPath = [string]$llmPending.ModelPath
    } elseif ($llmLease) {
        $kind = 'llm'
        $state = [string]$llmLease.State
        $modelId = [string]$llmLease.ModelId
        $modelName = [string]$llmLease.ModelName
        $modelPath = [string]$llmLease.ModelPath
        if ($state -eq 'running' -and (Get-SlotPhase $Slot) -eq 'run') {
            $endpoint = ('http://127.0.0.1:' + [string](Get-SlotPortOf $Slot) + '/v1')
        }
    } elseif ($vcLease) {
        $kind = 'vc'
        $state = [string]$vcLease.State
        $modelId = [string]$vcLease.ModelId
        $modelName = [string]$vcLease.ModelName
        $modelPath = [string]$vcLease.ModelPath
    } else {
        try { $modelPath = [string](Get-SlotIni $Slot '模型路径') } catch { }
        if ($modelPath) {
            $modelId = Get-CtlModelId $kind $modelPath
            $alias = ''
            try { $alias = [string](Get-SlotIni $Slot '装载源名') } catch { }
            $modelName = Get-CtlModelDisplayName $modelPath $alias
        }
        $phase = ''
        try { $phase = [string](Get-SlotPhase $Slot) } catch { }
        if (Get-CtlActiveAsrPendingLoad '' $idx) {
            $state = 'loading'
        } else {
            $state = ConvertTo-CtlModelState $phase
            if ($kind -eq 'asr' -and $phase -eq 'run') {
                $endpoint = ('http://127.0.0.1:' + [string][int]$Slot.Port)
            } elseif ($kind -eq 'llm' -and $phase -eq 'run') {
                $endpoint = ('http://127.0.0.1:' + [string](Get-SlotPortOf $Slot) + '/v1')
            }
        }
    }
    $inUse = ($activeLeases -gt 0)
    $occupied = [bool]($llmPending -or $llmLease -or $vcLease -or $modelPath -or $state -eq 'running' -or $state -eq 'loading')
    $waiters = 0
    $v = [ordered]@{}
    $v.slot = $idx
    $v.kind = $kind
    $v.capabilities = @(Get-CtlKindCapabilities $kind)
    $v.model = $modelName
    $v.modelId = $modelId
    $v.state = $state
    $v.port = [int]$Slot.Port
    $v.inUse = $inUse
    $v.activeLeases = $activeLeases
    $v.waiters = $waiters
    $v.generation = $gen
    $v.occupied = $occupied
    $v.replaceable = $true
    if ($endpoint) { $v.endpoint = $endpoint }
    return $v
}

function Get-CtlSlotsSnapshot {
    $arr = @()
    foreach ($s in @($script:Slots)) {
        if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) {
            $arr += (Get-CtlSlotView $s)
        }
    }
    $hubPort = 1237
    $hubState = 'stopped'
    $hubInUse = $false
    try {
        $hubSl = Get-CtlSlotByIndex 4
        if ($hubSl) {
            $hubPort = [int](Get-SlotPortOf $hubSl)
            $hubState = ConvertTo-CtlModelState ([string](Get-SlotPhase $hubSl))
            $hubInUse = ((Get-CtlActiveLeaseCountForSlot 4) -gt 0)
        }
    } catch { }
    if ($hubPort -lt 1 -or $hubPort -gt 65535) { $hubPort = 1237 }
    $forwarding = [ordered]@{ slot = 4; port = $hubPort; role = 'forwarding'; state = $hubState; inUse = [bool]$hubInUse; capabilities = @('text') }
    $o = [ordered]@{}
    $o.result = 'slots'
    $o.slots = @($arr)
    $o.forwarding = $forwarding
    $o.replaceable = @(1, 2, 3)
    $o.snapshotId = [int]$script:CtlSnapshot
    return $o
}

function Get-CtlFreeSlot {
    foreach ($s in @($script:Slots)) {
        if ([int]$s.Idx -lt 1 -or [int]$s.Idx -gt 3) { continue }
        if (Get-CtlLeaseForSlot ([int]$s.Idx)) { continue }
        if (Get-CtlActiveAsrPendingLoad '' ([int]$s.Idx)) { continue }
        if (Get-CtlActiveLlmPendingLoad '' ([int]$s.Idx)) { continue }
        $mp = ''
        try { $mp = [string](Get-SlotIni $s '模型路径') } catch { }
        if ($mp) { continue }
        $phase = ''
        try { $phase = [string](Get-SlotPhase $s) } catch { }
        if ($phase -eq 'stop') { return $s }
    }
    return $null
}

function Test-CtlSlotBusy($Slot) {
    if (-not $Slot) { return $false }
    if (Get-CtlLeaseForSlot ([int]$Slot.Idx)) { return $true }
    if (Get-CtlActiveAsrPendingLoad '' ([int]$Slot.Idx)) { return $true }
    if (Get-CtlActiveLlmPendingLoad '' ([int]$Slot.Idx)) { return $true }
    $phase = ''
    try { $phase = [string](Get-SlotPhase $Slot) } catch { }
    if ($phase -eq 'load') { return $true }
    return $false
}

function Stop-CtlSlotForReplacement($Slot) {
    if (-not $Slot) { return $false }
    if (Get-CtlLeaseForSlot ([int]$Slot.Idx)) { return $false }
    $phase = ''
    try { $phase = [string](Get-SlotPhase $Slot) } catch { }
    if ($phase -eq 'load') { return $false }
    if ($phase -eq 'run') {
        try { [void](Stop-SlotEngine $Slot) } catch { }
        Start-Sleep -Milliseconds 150
        try { $phase = [string](Get-SlotPhase $Slot) } catch { $phase = '' }
        if ($phase -eq 'run') { return $false }
    }
    return $true
}

function Test-CtlModelAlreadyInSlot([string]$ModelPath, [string]$Kind) {
    $canon = Get-CtlCanonicalPath $ModelPath
    foreach ($s in @($script:Slots)) {
        if ([int]$s.Idx -lt 1 -or [int]$s.Idx -gt 3) { continue }
        try {
            $hit = ([string]$s.Kind -eq $Kind)
            if (-not $hit -and $Kind -eq 'vc') {
                # 20261227：兼容“槽位类型仍是 llm/tts、但模型路径·vc 已是该 VC 模型”的旧配置；
                # 以路径命中为准，避免同一 VC 模型被再占用一个空闲槽位。
                $vcPath = ''
                try { $vcPath = [string](Get-SlotIni $s '模型路径·vc') } catch { }
                if ($vcPath -and ((Get-CtlCanonicalPath $vcPath) -eq $canon)) { $hit = $true }
            }
            if (-not $hit) { continue }
            $mp = [string](Get-SlotIni $s '模型路径')
            $mpHit = ($mp -and ((Get-CtlCanonicalPath $mp) -eq $canon))
            if (-not $mpHit -and $Kind -eq 'vc') {
                $vp2 = ''
                try { $vp2 = [string](Get-SlotIni $s '模型路径·vc') } catch { }
                $mpHit = ($vp2 -and ((Get-CtlCanonicalPath $vp2) -eq $canon))
            }
            if ($mpHit) {
                if (-not (Get-CtlLeaseForSlot ([int]$s.Idx))) {
                    $phase = ''
                    try { $phase = [string](Get-SlotPhase $s) } catch { }
                    if ($phase -eq 'stop') { return $s }
                }
            }
        } catch { }
    }
    return $null
}
function New-CtlVcLease([string]$ClientId, $Model, [int]$SlotIdx, [int]$Generation, [string]$OriginalKind) {
    $lease = New-Object PSObject -Property @{
        LeaseId = (New-CtlId 'l-')
        ClientId = [string]$ClientId
        Kind = 'vc'
        ModelId = [string]$Model.ModelId
        ModelName = [string]$Model.Name
        ModelPath = [string]$Model.Path
        Slot = [int]$SlotIdx
        Generation = [int]$Generation
        State = 'loading'
        Progress = $null
        WasReady = $false
        TtlSec = 60
        ExpiresAt = [DateTime]::UtcNow.AddSeconds(60)
        CreatedAt = [DateTime]::UtcNow
        Revoked = $false
        RevokeReason = ''
        RevokedAt = $null
        OriginalKind = [string]$OriginalKind
        OriginalPath = ''
        OriginalAlias = ''
        OriginalVcPath = ''
        OriginalKindPath = ''
        Scope = 'local-vc-reservation'
    }
    return $lease
}

function Set-CtlVcReservation($Slot, $Lease) {
    if (-not $Slot -or -not $Lease) { return }
    $Slot.Kind = 'vc'
    $Slot.Engine = $VcEnginePath
    try { $Slot.NameLabel = ([string]$Slot.BaseName + ' · ' + (Get-SlotKindLabel 'vc')) } catch { }
    Set-SlotIni $Slot '槽位类型' 'vc'
    Set-SlotIni $Slot '模型路径' ([string]$Lease.ModelPath)
    Set-SlotIni $Slot '装载源名' ([string]$Lease.ModelName)
    Set-SlotIni $Slot '模型路径·vc' ([string]$Lease.ModelPath)
    try { Update-SlotUI } catch { }
}

function Restore-CtlSlotFromLease($Lease) {
    if (-not $Lease) { return }
    $slot = Get-CtlSlotByIndex ([int]$Lease.Slot)
    if (-not $slot) { return }
    # 只回收仍由本租约占用的槽位，避免并发/人工改配置后被误清
    $current = ''
    try { $current = [string](Get-SlotIni $slot '模型路径') } catch { }
    if ($current -and ((Get-CtlCanonicalPath $current) -ne (Get-CtlCanonicalPath ([string]$Lease.ModelPath)))) {
        return
    }
    if ([string]$slot.Kind -ne 'vc') { return }
    $orig = [string]$Lease.OriginalKind
    if (-not $orig -or $orig -eq 'apihub') { $orig = 'llm' }
    $origPath = ''; $origAlias = ''; $origVcPath = ''; $origKindPath = ''
    try { if ($Lease.PSObject.Properties['OriginalPath']) { $origPath = [string]$Lease.OriginalPath } } catch { }
    try { if ($Lease.PSObject.Properties['OriginalAlias']) { $origAlias = [string]$Lease.OriginalAlias } } catch { }
    try { if ($Lease.PSObject.Properties['OriginalVcPath']) { $origVcPath = [string]$Lease.OriginalVcPath } } catch { }
    try { if ($Lease.PSObject.Properties['OriginalKindPath']) { $origKindPath = [string]$Lease.OriginalKindPath } } catch { }
    $slot.Kind = $orig
    $slot.Engine = Get-CtlEngineForKind $orig
    try { $slot.NameLabel = ([string]$slot.BaseName + ' · ' + (Get-SlotKindLabel $orig)) } catch { }
    Set-SlotIni $slot '槽位类型' $orig
    # 20261227：按租用前快照原样恢复（尤其槽位1本来就是 VC 模型时，释放后不能把模型路径清空）
    Set-SlotIni $slot '模型路径' $origPath
    Set-SlotIni $slot '装载源名' $origAlias
    Set-SlotIni $slot '模型路径·vc' $origVcPath
    Set-SlotIni $slot ('模型路径·' + $orig) $origKindPath
    try { Update-SlotUI } catch { }
}
function New-CtlLoadResponse($Lease, [string]$RequestId, [int]$Slot, [int]$Generation) {
    $r = [ordered]@{}
    $res = 'loading'
    if ([string]$Lease.State -eq 'error') { $res = 'error' }
    elseif ([bool]$Lease.WasReady) { $res = 'ready' }
    elseif ([string]$Lease.State -eq 'running') { $res = 'ready' }
    $r.result = $res
    $r.requestId = [string]$RequestId
    $r.slot = [int]$Slot
    $r.generation = [int]$Generation
    $r.leaseId = [string]$Lease.LeaseId
    $r.leaseTtlSec = [int]$Lease.TtlSec
    $r.engineMode = 'local-client'
    $r.modelPath = [string]$Lease.ModelPath
    $r.capabilities = @('vc', 'realtime-vc')
    $r.snapshotId = [int]$script:CtlSnapshot
    $m = [ordered]@{}
    $m.modelId = [string]$Lease.ModelId
    $m.name = [string]$Lease.ModelName
    $m.kind = 'vc'
    $m.state = [string]$Lease.State
    $m.capabilities = @('vc', 'realtime-vc')
    $r.model = $m
    if ($null -ne $Lease.Progress) { $r.progress = $Lease.Progress }
    if ($res -eq 'error') {
        $r.code = 'load_failed'
        $r.message = 'VC 本机引擎加载失败'
        $r.retryable = $true
    }
    return $r
}

function Add-CtlLoadRecord($Lease, [string]$RequestId, [string]$ClientId) {
    $loadId = New-CtlId 'ld-'
    while ($script:CtlLoads.ContainsKey($loadId) -or $script:CtlLoadsByLoadId.ContainsKey($loadId)) {
        $loadId = New-CtlId 'ld-'
    }
    $resp = New-CtlLoadResponse $Lease $RequestId ([int]$Lease.Slot) ([int]$Lease.Generation)
    $resp['loadId'] = [string]$loadId
    $resp['pollPath'] = ('/control/v1/loads/' + [string]$loadId)
    $resp['retryAfterMs'] = 500
    $rec = New-Object PSObject -Property @{
        LoadId = [string]$loadId
        RequestId = [string]$RequestId
        LeaseId = [string]$Lease.LeaseId
        ClientId = [string]$ClientId
        Slot = [int]$Lease.Slot
        Kind = 'vc'
        ModelId = [string]$Lease.ModelId
        CreatedAt = [DateTime]::UtcNow
        Response = $resp
    }
    $script:CtlLoads[[string]$RequestId] = $rec
    $script:CtlLoadsByLoadId[[string]$loadId] = $rec
    return $rec
}

function Sync-CtlLoadRecords($Lease, [string]$TerminalCode = '', [string]$TerminalMessage = '', [bool]$Retryable = $false) {
    if (-not $Lease) { return }
    if ([string]$Lease.Scope -ne 'local-vc-reservation') { return }
    foreach ($rec in @($script:CtlLoads.Values)) {
        if (-not $rec) { continue }
        if ([string]$rec.LeaseId -ne [string]$Lease.LeaseId) { continue }
        $r = $rec.Response
        if (-not $r) { continue }
        if ($TerminalCode) {
            if ([string]$r.result -eq 'loading') {
                $r.result = 'error'
                $r.code = [string]$TerminalCode
                $r.message = [string]$TerminalMessage
                $r.retryable = [bool]$Retryable
            }
        } else {
            $ls = [string]$Lease.State
            if ($ls -eq 'running') {
                $r.result = 'ready'
                if ($r.Contains('code')) { try { $r.Remove('code') } catch { } }
                if ($r.Contains('message')) { try { $r.Remove('message') } catch { } }
                if ($r.Contains('retryable')) { try { $r.Remove('retryable') } catch { } }
            } elseif ($ls -eq 'loading') {
                if ([string]$r.result -ne 'ready') { $r.result = 'loading' }
            } elseif ($ls -eq 'error') {
                $r.result = 'error'
                $r.code = 'load_failed'
                $r.message = 'VC 本机引擎加载失败'
                $r.retryable = $true
            }
        }
        if ($null -ne $Lease.Progress) { $r.progress = $Lease.Progress }
        $r.snapshotId = [int]$script:CtlSnapshot
        if ($r.Contains('model') -and $r.model) { $r.model.state = [string]$Lease.State }
    }
}

function Remove-CtlLease([string]$LeaseId, [string]$Reason, [string]$LoadErrorCode = '', [string]$LoadErrorMessage = '') {
    if (-not $script:CtlLeases.ContainsKey($LeaseId)) { return $false }
    $lease = $script:CtlLeases[$LeaseId]
    if (-not $lease) { return $false }
    if ([bool]$lease.Revoked) { return $true }
    $scope = [string]$lease.Scope
    $lease.Revoked = $true
    $lease.RevokeReason = [string]$Reason
    $lease.RevokedAt = [DateTime]::UtcNow
    if ($scope -eq 'local-vc-reservation') {
        Restore-CtlSlotFromLease $lease
        Add-CtlSlotGeneration ([int]$lease.Slot) | Out-Null
        $errCode = [string]$LoadErrorCode
        if (-not $errCode) {
            if ($Reason -eq 'lease_expired') { $errCode = 'timeout' }
            elseif ($Reason -eq 'released') { $errCode = 'cancelled' }
            elseif ($Reason -eq 'slot_replaced') { $errCode = 'slot_replaced' }
        }
        if ($errCode) {
            $msg = $LoadErrorMessage
            if (-not $msg) {
                if ($errCode -eq 'timeout') { $msg = '租约已过期，槽位已释放' }
                elseif ($errCode -eq 'cancelled') { $msg = '租约已由请求端释放' }
                else { $msg = '槽位已被替换' }
            }
            Sync-CtlLoadRecords $lease $errCode $msg ($errCode -eq 'timeout' -or $errCode -eq 'slot_replaced')
        } else {
            Sync-CtlLoadRecords $lease
        }
    } else {
        # ASR 等 loader-hosted 使用租约只表示 inUse/active，租约结束不卸载模型、不释放槽位。
        Set-CtlSnapshotNext
    }
    return $true
}

function Get-CtlLeaseView($Lease) {
    if (-not $Lease) { return $null }
    $o = [ordered]@{}
    $o.result = 'lease'
    $o.leaseId = [string]$Lease.LeaseId
    $o.clientId = [string]$Lease.ClientId
    $o.kind = [string]$Lease.Kind
    $o.scope = [string]$Lease.Scope
    $o.modelId = [string]$Lease.ModelId
    $o.modelName = [string]$Lease.ModelName
    if ([string]$Lease.Scope -eq 'local-vc-reservation') {
        $o.modelPath = [string]$Lease.ModelPath
    }
    $o.slot = [int]$Lease.Slot
    $o.generation = [int]$Lease.Generation
    $o.state = [string]$Lease.State
    $leaseState = 'active'
    if ([bool]$Lease.Revoked) {
        if ([string]$Lease.RevokeReason -eq 'released') { $leaseState = 'released' }
        elseif ([string]$Lease.RevokeReason -eq 'lease_expired') { $leaseState = 'expired' }
        else { $leaseState = 'revoked' }
    } elseif ([DateTime]$Lease.ExpiresAt -le [DateTime]::UtcNow) {
        $leaseState = 'expired'
    }
    $o.leaseState = $leaseState
    $o.progress = $Lease.Progress
    $o.ttlSec = [int]$Lease.TtlSec
    $o.expiresAt = (Format-CtlUtc ([DateTime]$Lease.ExpiresAt))
    $o.revoked = [bool]$Lease.Revoked
    $o.revokeReason = [string]$Lease.RevokeReason
    $o.snapshotId = [int]$script:CtlSnapshot
    return $o
}

function Invoke-CtlLeaseCleanup {
    $now = [DateTime]::UtcNow
    $expired = @()
    foreach ($l in @($script:CtlLeases.Values)) {
        if ($l -and -not [bool]$l.Revoked -and $l.ExpiresAt -le $now) { $expired += $l }
    }
    foreach ($l in $expired) {
        try { [void](Remove-CtlLease ([string]$l.LeaseId) 'lease_expired') } catch { }
    }
}

function Get-CtlAsrModelName([string]$Path) {
    if (-not $Path) { return '' }
    try {
        $p = [string]$Path
        if ($p.Length -gt 3) { $p = $p.TrimEnd('\') }
        return [IO.Path]::GetFileName($p)
    } catch { return [string]$Path }
}

function Get-CtlAsrCatalog([bool]$Force = $false) {
    $now = Get-Date
    if (-not $Force -and $script:CtlAsrCacheAt -and (($now - $script:CtlAsrCacheAt).TotalSeconds -lt 20)) {
        return $script:CtlAsrCache
    }
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($r in @($AsrModelDir)) {
        if ($r -and (Test-Path -LiteralPath $r -PathType Container)) {
            if (-not $roots.Contains([string]$r)) { [void]$roots.Add([string]$r) }
        }
    }
    try {
        foreach ($r in @(Get-ModelRoots)) {
            if ($r -and (Test-Path -LiteralPath $r -PathType Container)) {
                if (-not $roots.Contains([string]$r)) { [void]$roots.Add([string]$r) }
            }
        }
    } catch { }
    $direct = New-Object System.Collections.ArrayList
    foreach ($sl in @($script:Slots)) {
        if ([int]$sl.Idx -lt 1 -or [int]$sl.Idx -gt 3) { continue }
        if ([string]$sl.Kind -ne 'asr') { continue }
        $mp = ''
        try { $mp = [string](Get-SlotIni $sl '模型路径') } catch { }
        if ($mp -and (Test-Path -LiteralPath $mp -PathType Container)) {
            [void]$direct.Add([string]$mp)
            $parent = Split-Path -Parent $mp
            if ($parent -and -not $roots.Contains([string]$parent)) { [void]$roots.Add([string]$parent) }
        }
    }
    $seen = @{}
    $models = New-Object System.Collections.ArrayList
    foreach ($p in @($direct)) {
        $full = ''
        try { $full = [IO.Path]::GetFullPath([string]$p) } catch { $full = [string]$p }
        if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
        $key = $full.ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        try {
            $info = Get-AsrModelInfo $full
            if ($info -and [string]$info.Family -ne 'asr-funasr') {
                [void]$models.Add((New-Object PSObject -Property @{
                    ModelId = (Get-CtlModelId 'asr' $full)
                    Name = (Get-CtlAsrModelName $full)
                    Kind = 'asr'
                    Path = $full
                    Family = [string]$info.Family
                    Capabilities = @('asr')
                }))
            }
        } catch { }
    }
    foreach ($root in $roots) {
        $queue = New-Object System.Collections.Queue
        $queue.Enqueue(@([string]$root, 0))
        $visited = 0
        while ($queue.Count -gt 0 -and $visited -lt 350) {
            $item = $queue.Dequeue()
            $dir = [string]$item[0]
            $depth = [int]$item[1]
            $visited++
            $full = $dir
            try { $full = [IO.Path]::GetFullPath($dir) } catch { }
            if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
            $key = $full.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $info = $null
            try { $info = Get-AsrModelInfo $full } catch { $info = $null }
            if ($info) {
                if ([string]$info.Family -ne 'asr-funasr') {
                    [void]$models.Add((New-Object PSObject -Property @{
                        ModelId = (Get-CtlModelId 'asr' $full)
                        Name = (Get-CtlAsrModelName $full)
                        Kind = 'asr'
                        Path = $full
                        Family = [string]$info.Family
                        Capabilities = @('asr')
                    }))
                }
                continue
            }
            if ($depth -lt 3) {
                $children = @()
                try { $children = @(Get-ChildItem -LiteralPath $full -Directory -Force -ErrorAction SilentlyContinue) } catch { $children = @() }
                foreach ($child in $children) {
                    $nm = [string]$child.Name
                    if ($nm -match '^(\.|__pycache__|node_modules|\.git|vendor)$') { continue }
                    $queue.Enqueue(@([string]$child.FullName, $depth + 1))
                }
            }
        }
    }
    $script:CtlAsrCache = @($models.ToArray())
    $script:CtlAsrCacheAt = $now
    return $script:CtlAsrCache
}

function Get-CtlAsrModelItem($Model) {
    $state = 'stopped'
    $slotIdx = 0
    $generation = 0
    $inUse = $false
    $endpoint = ''
    $slot = $null
    foreach ($s in @($script:Slots)) {
        if ([int]$s.Idx -lt 1 -or [int]$s.Idx -gt 3) { continue }
        try {
            if ([string]$s.Kind -ne 'asr') { continue }
            $mp = [string](Get-SlotIni $s '模型路径')
            if ($mp -and ((Get-CtlCanonicalPath $mp) -eq (Get-CtlCanonicalPath ([string]$Model.Path)))) { $slot = $s; break }
        } catch { }
    }
    if ($slot) {
        $slotIdx = [int]$slot.Idx
        $generation = Get-CtlSlotGeneration $slotIdx
        $phase = ''
        try { $phase = [string](Get-SlotPhase $slot) } catch { }
        if (Get-CtlActiveAsrPendingLoad ([string]$Model.ModelId) 0) {
            $state = 'loading'
            $inUse = $false
        } else {
            $state = ConvertTo-CtlModelState $phase
            $inUse = ((Get-CtlActiveLeaseCountForSlot $slotIdx) -gt 0)
            if ($phase -eq 'run') { $endpoint = ('http://127.0.0.1:' + [string][int]$slot.Port) }
        }
    }
    $item = [ordered]@{}
    $item.modelId = [string]$Model.ModelId
    $item.name = [string]$Model.Name
    $item.kind = 'asr'
    $item.state = $state
    $item.capabilities = @('asr')
    $item.inUse = $inUse
    if ($slotIdx -gt 0) {
        $item.slot = $slotIdx
        $item.generation = $generation
    }
    if ($endpoint) { $item.endpoint = $endpoint }
    return $item
}

function New-CtlAsrLease([string]$ClientId, $Model, [int]$SlotIdx, [int]$Generation) {
    $lease = New-Object PSObject -Property @{
        LeaseId = (New-CtlId 'l-')
        ClientId = [string]$ClientId
        Kind = 'asr'
        ModelId = [string]$Model.ModelId
        ModelName = [string]$Model.Name
        ModelPath = [string]$Model.Path
        Slot = [int]$SlotIdx
        Generation = [int]$Generation
        State = 'running'
        Progress = $null
        WasReady = $true
        TtlSec = 60
        ExpiresAt = [DateTime]::UtcNow.AddSeconds(60)
        CreatedAt = [DateTime]::UtcNow
        Revoked = $false
        RevokeReason = ''
        RevokedAt = $null
        OriginalKind = ''
        Scope = 'usage-asr'
    }
    return $lease
}

function New-CtlAsrReadyResponse($Lease, [string]$RequestId, [int]$Slot, [int]$Generation, [string]$Endpoint, [string]$ApiKey) {
    $r = [ordered]@{}
    $r.result = 'ready'
    $r.requestId = [string]$RequestId
    $r.kind = 'asr'
    $r.slot = [int]$Slot
    $r.generation = [int]$Generation
    $r.leaseId = [string]$Lease.LeaseId
    $r.leaseTtlSec = [int]$Lease.TtlSec
    $r.endpoint = [string]$Endpoint
    $r.apiKey = [string]$ApiKey
    $r.capabilities = @('asr')
    $r.snapshotId = [int]$script:CtlSnapshot
    $m = [ordered]@{}
    $m.modelId = [string]$Lease.ModelId
    $m.name = [string]$Lease.ModelName
    $m.kind = 'asr'
    $m.state = 'running'
    $m.capabilities = @('asr')
    $r.model = $m
    return $r
}

function Add-CtlAsrReadyRecord($Lease, [string]$RequestId, [string]$ClientId, [string]$Endpoint, [string]$ApiKey) {
    $loadId = New-CtlId 'ld-'
    while ($script:CtlLoads.ContainsKey($loadId) -or $script:CtlLoadsByLoadId.ContainsKey($loadId)) {
        $loadId = New-CtlId 'ld-'
    }
    $resp = New-CtlAsrReadyResponse $Lease $RequestId ([int]$Lease.Slot) ([int]$Lease.Generation) $Endpoint $ApiKey
    $resp['loadId'] = [string]$loadId
    $resp['pollPath'] = ('/control/v1/loads/' + [string]$loadId)
    $resp['retryAfterMs'] = 500
    $rec = New-Object PSObject -Property @{
        LoadId = [string]$loadId
        RequestId = [string]$RequestId
        LeaseId = [string]$Lease.LeaseId
        ClientId = [string]$ClientId
        Slot = [int]$Lease.Slot
        Kind = 'asr'
        ModelId = [string]$Lease.ModelId
        CreatedAt = [DateTime]::UtcNow
        Response = $resp
    }
    $script:CtlLoads[[string]$RequestId] = $rec
    $script:CtlLoadsByLoadId[[string]$loadId] = $rec
    return $rec
}

function Get-CtlActiveAsrPendingLoad([string]$ModelId, [int]$SlotIdx) {
    foreach ($rr in @($script:CtlLoads.Values)) {
        if (-not $rr) { continue }
        if (-not $rr.PSObject.Properties['PendingAsr'] -or -not [bool]$rr.PendingAsr) { continue }
        if ([string]$rr.Kind -ne 'asr') { continue }
        if (-not $rr.Response -or [string]$rr.Response.result -ne 'loading') { continue }
        if ($ModelId -and ([string]$rr.ModelId -ne $ModelId)) { continue }
        if ($SlotIdx -gt 0 -and ([int]$rr.Slot -ne $SlotIdx)) { continue }
        return $rr
    }
    return $null
}

function New-CtlAsrPendingResponse([string]$RequestId, [string]$LoadId, $Model, [int]$Slot, [int]$Generation) {
    $r = [ordered]@{}
    $r.result = 'loading'
    $r.requestId = [string]$RequestId
    $r.loadId = [string]$LoadId
    $r.kind = 'asr'
    $r.slot = [int]$Slot
    $r.generation = [int]$Generation
    $r.capabilities = @('asr')
    $r.retryAfterMs = 500
    $r.pollPath = ('/control/v1/loads/' + [string]$LoadId)
    $r.snapshotId = [int]$script:CtlSnapshot
    $m = [ordered]@{}
    $m.modelId = [string]$Model.ModelId
    $m.name = [string]$Model.Name
    $m.kind = 'asr'
    $m.state = 'loading'
    $m.capabilities = @('asr')
    $r.model = $m
    return $r
}

function Add-CtlAsrPendingRecord([string]$RequestId, [string]$ClientId, $Model, [int]$Slot, [int]$Generation, [string]$OriginalKind, [string]$OriginalPath, [string]$OriginalAlias, [string]$OriginalKindPath, [string]$OriginalAsrPath, [bool]$SameModel) {
    $loadId = New-CtlId 'ld-'
    while ($script:CtlLoads.ContainsKey($loadId) -or $script:CtlLoadsByLoadId.ContainsKey($loadId)) {
        $loadId = New-CtlId 'ld-'
    }
    $resp = New-CtlAsrPendingResponse $RequestId $loadId $Model $Slot $Generation
    $rec = New-Object PSObject -Property @{
        LoadId = [string]$loadId
        RequestId = [string]$RequestId
        LeaseId = ''
        ClientId = [string]$ClientId
        Slot = [int]$Slot
        Generation = [int]$Generation
        Kind = 'asr'
        ModelId = [string]$Model.ModelId
        ModelName = [string]$Model.Name
        ModelPath = [string]$Model.Path
        CreatedAt = [DateTime]::UtcNow
        Response = $resp
        PendingAsr = $true
        OriginalKind = [string]$OriginalKind
        OriginalPath = [string]$OriginalPath
        OriginalAlias = [string]$OriginalAlias
        OriginalKindPath = [string]$OriginalKindPath
        OriginalAsrPath = [string]$OriginalAsrPath
        SameModel = [bool]$SameModel
    }
    $script:CtlLoads[[string]$RequestId] = $rec
    $script:CtlLoadsByLoadId[[string]$loadId] = $rec
    return $rec
}

function Set-CtlAsrPendingReady($Rec, $Target) {
    if (-not $Rec -or -not $Target) { return }
    $model = New-Object PSObject -Property @{
        ModelId = [string]$Rec.ModelId
        Name = [string]$Rec.ModelName
        Path = [string]$Rec.ModelPath
    }
    $lease = New-CtlAsrLease ([string]$Rec.ClientId) $model ([int]$Rec.Slot) ([int]$Rec.Generation)
    $script:CtlLeases[$lease.LeaseId] = $lease
    $ep = ('http://127.0.0.1:' + [string](Get-SlotPortOf $Target))
    $apiKey = [string]$Target.ApiKey
    if (-not $apiKey) { try { $apiKey = [string](Get-SlotIni $Target 'API密钥') } catch { } }
    $ready = New-CtlAsrReadyResponse $lease ([string]$Rec.RequestId) ([int]$Rec.Slot) ([int]$Rec.Generation) $ep $apiKey
    $ready['loadId'] = [string]$Rec.LoadId
    $Rec.LeaseId = [string]$lease.LeaseId
    $Rec.Response = $ready
    $Rec.PendingAsr = $false
    if ([string]$Rec.OriginalKind -ne 'asr') { try { Set-SlotIni $Target ('模型路径·' + [string]$Rec.OriginalKind) '' } catch { } }
    Set-CtlSnapshotNext
}

function Set-CtlAsrPendingError($Rec, $Target, [string]$Message) {
    if (-not $Rec) { return }
    try { if ($Target) { [void](Stop-SlotEngine $Target) } } catch { }
    if ($Target) {
        try { Restore-CtlAsrFailureSlot ([int]$Rec.Slot) ([string]$Rec.OriginalKind) ([string]$Rec.OriginalPath) ([string]$Rec.OriginalAlias) ([string]$Rec.OriginalKindPath) ([string]$Rec.OriginalAsrPath) ([bool]$Rec.SameModel) } catch { }
        try { Add-CtlSlotGeneration ([int]$Rec.Slot) | Out-Null } catch { }
    }
    $o = New-CtlError 'load_failed' ('ASR 模型加载失败：' + [string]$Message) $true
    $o.kind = 'asr'
    $o.requestId = [string]$Rec.RequestId
    $o.loadId = [string]$Rec.LoadId
    $o.slot = [int]$Rec.Slot
    $o.generation = [int]$Rec.Generation
    $o.snapshotId = [int]$script:CtlSnapshot
    $Rec.Response = $o
    $Rec.PendingAsr = $false
    $Rec.LeaseId = ''
    Set-CtlSnapshotNext
}

function Find-CtlAsrSlotForModel($Model) {
    if (-not $Model) { return $null }
    $canon = Get-CtlCanonicalPath ([string]$Model.Path)
    foreach ($s in @($script:Slots)) {
        if ([int]$s.Idx -lt 1 -or [int]$s.Idx -gt 3) { continue }
        try {
            if ([string]$s.Kind -ne 'asr') { continue }
            $mp = [string](Get-SlotIni $s '模型路径')
            if ($mp -and ((Get-CtlCanonicalPath $mp) -eq $canon)) { return $s }
        } catch { }
    }
    return $null
}

function Find-CtlLlmSlotForModel($Model) {
    if (-not $Model) { return $null }
    $cloudId = ''
    try { if ($Model.PSObject.Properties['CloudId']) { $cloudId = [string]$Model.CloudId } } catch { }
    if ($cloudId) {
        $hubSl = Get-CtlSlotByIndex 4
        if ($hubSl -and [string]$hubSl.Kind -eq 'apihub') { return $hubSl }
        return $null
    }
    $canon = Get-CtlCanonicalPath ([string]$Model.Path)
    foreach ($s in @($script:Slots)) {
        if ([int]$s.Idx -lt 1 -or [int]$s.Idx -gt 3) { continue }
        try {
            if ([string]$s.Kind -ne 'llm') { continue }
            $mp = [string](Get-SlotIni $s '模型路径')
            if ($mp -and ((Get-CtlCanonicalPath $mp) -eq $canon)) { return $s }
        } catch { }
    }
    return $null
}

function Get-CtlActiveLlmPendingLoad([string]$ModelId, [int]$SlotIdx) {
    foreach ($rr in @($script:CtlLoads.Values)) {
        if (-not $rr) { continue }
        if (-not $rr.PSObject.Properties['PendingLlm'] -or -not [bool]$rr.PendingLlm) { continue }
        if ([string]$rr.Kind -ne 'llm') { continue }
        if (-not $rr.Response -or [string]$rr.Response.result -ne 'loading') { continue }
        if ($ModelId -and ([string]$rr.ModelId -ne $ModelId)) { continue }
        if ($SlotIdx -gt 0 -and ([int]$rr.Slot -ne $SlotIdx)) { continue }
        return $rr
    }
    return $null
}

function Get-CtlLlmLeaseForSlot([int]$SlotIdx) {
    $now = [DateTime]::UtcNow
    foreach ($l in @($script:CtlLeases.Values)) {
        if (-not $l) { continue }
        if ([int]$l.Slot -ne $SlotIdx) { continue }
        if ([bool]$l.Revoked) { continue }
        if ($l.ExpiresAt -le $now) { continue }
        if ([string]$l.Kind -ne 'llm' -or [string]$l.Scope -ne 'usage-llm') { continue }
        return $l
    }
    return $null
}

function Get-CtlLlmLeaseForModel([string]$ModelId) {
    $now = [DateTime]::UtcNow
    foreach ($l in @($script:CtlLeases.Values)) {
        if (-not $l) { continue }
        if ([bool]$l.Revoked) { continue }
        if ($l.ExpiresAt -le $now) { continue }
        if ([string]$l.Kind -ne 'llm' -or [string]$l.Scope -ne 'usage-llm') { continue }
        if ([string]$l.ModelId -ne $ModelId) { continue }
        return $l
    }
    return $null
}

function Get-CtlLlmCatalog([bool]$Force = $false) {
    $now = Get-Date
    if (-not $Force -and $script:CtlLlmCacheAt -and (($now - $script:CtlLlmCacheAt).TotalSeconds -lt 15)) {
        return $script:CtlLlmCache
    }
    $roots = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($r in @(Get-ModelRoots)) {
            if ($r -and (Test-Path -LiteralPath $r -PathType Container)) {
                if (-not $roots.Contains([string]$r)) { [void]$roots.Add([string]$r) }
            }
        }
    } catch { }
    foreach ($sl in @($script:Slots)) {
        if ([int]$sl.Idx -lt 1 -or [int]$sl.Idx -gt 3) { continue }
        try {
            if ([string]$sl.Kind -ne 'llm') { continue }
            $mp = [string](Get-SlotIni $sl '模型路径')
            if ($mp -and (Test-Path -LiteralPath $mp -PathType Leaf)) {
                $parent = Split-Path -Parent $mp
                if ($parent -and -not $roots.Contains([string]$parent)) { [void]$roots.Add([string]$parent) }
            }
        } catch { }
    }
    $seen = @{}
    $models = New-Object System.Collections.ArrayList
    foreach ($root in $roots) {
        $queue = New-Object System.Collections.Queue
        $queue.Enqueue(@([string]$root, 0))
        $visited = 0
        while ($queue.Count -gt 0 -and $visited -lt 450) {
            $item = $queue.Dequeue()
            $dir = [string]$item[0]; $depth = [int]$item[1]
            $visited++
            $files = @()
            try { $files = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue) } catch { $files = @() }
            foreach ($f in $files) {
                if ($f.Extension -ne '.gguf') { continue }
                $full = [string]$f.FullName
                if ($full -match '(?i)\\引擎\\|\\runtime\\|\\node_modules\\') { continue }
                $leaf = [string]$f.Name
                if ($leaf -match '(?i)mmproj') { continue }
                $mod = ''
                try {
                    $d = Get-DetectCached $full
                    if ($d -and $d.PSObject.Properties['Modality']) { $mod = [string]$d.Modality }
                } catch { $mod = '' }
                if ($mod -and $mod -notin @('llm', 'multimodal', 'unknown')) { continue }
                $canon = Get-CtlCanonicalPath $full
                if (-not $canon -or $seen.ContainsKey($canon)) { continue }
                $seen[$canon] = $true
                $mid = Get-CtlModelId 'llm' $full
                $nm = [IO.Path]::GetFileNameWithoutExtension($leaf)
                if (-not $nm) { $nm = $leaf }
                [void]$models.Add((New-Object PSObject -Property @{ ModelId = [string]$mid; Name = [string]$nm; Path = [string]$full; CloudId = '' }))
                if ($models.Count -ge 200) { break }
            }
            if ($models.Count -ge 200) { break }
            if ($depth -ge 3) { continue }
            $subs = @()
            try { $subs = @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue) } catch { $subs = @() }
            foreach ($sd in $subs) {
                $nmD = [string]$sd.Name
                if ($nmD -match '^(\.git|__pycache__|node_modules|runtime)$') { continue }
                $queue.Enqueue(@([string]$sd.FullName, ($depth + 1)))
            }
        }
        if ($models.Count -ge 200) { break }
    }
    # 云端/API 转发槽位（4 号 apihub）当前对外提供的 LLM 模型也纳入 llm 目录，避免“本机无 GGUF 就无模型可用”。
    $cloudNow = New-Object System.Collections.ArrayList
    try {
        $hubSl = Get-CtlSlotByIndex 4
        $hubPort = 1237
        if ($hubSl) { try { $hubPort = [int](Get-SlotPortOf $hubSl) } catch { } }
        if ($hubPort -ge 1 -and $hubPort -le 65535) {
            $hm = Invoke-RestMethod -Uri ('http://127.0.0.1:' + [string]$hubPort + '/v1/models') -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop
            foreach ($hd in @($hm.data)) {
                $cid = ''
                try { $cid = ([string]$hd.id).Trim() } catch { $cid = '' }
                if (-not $cid) { continue }
                [void]$cloudNow.Add($cid)
            }
        }
    } catch { }
    if ($cloudNow.Count -gt 0) {
        $script:CtlLlmCloudLast = @($cloudNow.ToArray())
    } elseif ($script:CtlLlmCloudLast) {
        foreach ($cidL in @($script:CtlLlmCloudLast)) { [void]$cloudNow.Add([string]$cidL) }
    }
    foreach ($cid in @($cloudNow)) {
        if (-not $cid -or $seen.ContainsKey(('apihub:' + $cid))) { continue }
        $seen[('apihub:' + $cid)] = $true
        $mid = Get-CtlModelId 'llm' ('apihub:' + $cid)
        [void]$models.Add((New-Object PSObject -Property @{ ModelId = [string]$mid; Name = [string]$cid; Path = ('apihub:' + $cid); CloudId = [string]$cid }))
    }
    $script:CtlLlmCache = @($models.ToArray())
    $script:CtlLlmCacheAt = $now
    return $script:CtlLlmCache
}

function Get-CtlLlmModelItem($Model) {
    $slotRef = Find-CtlLlmSlotForModel $Model
    $isCloud = $false
    try { if ($Model.PSObject.Properties['CloudId'] -and [string]$Model.CloudId) { $isCloud = $true } } catch { }
    $phase = ''
    $slotIdx = 0
    $gen = 1
    $state = 'stopped'
    $inUse = $false
    $endpoint = ''
    $lease = Get-CtlLlmLeaseForModel ([string]$Model.ModelId)
    $pend = Get-CtlActiveLlmPendingLoad ([string]$Model.ModelId) 0
    if ($pend) {
        $slotIdx = [int]$pend.Slot; $gen = [int]$pend.Generation; $state = 'loading'
    } elseif ($lease) {
        $slotIdx = [int]$lease.Slot; $gen = [int]$lease.Generation; $state = [string]$lease.State; $inUse = $true
        if ($state -eq 'running') {
            $sl = Get-CtlSlotByIndex $slotIdx
            if ($sl) {
                try { $phase = [string](Get-SlotPhase $sl) } catch { $phase = '' }
                if ($phase -eq 'run') {
                    $endpoint = $(if ($isCloud) { 'http://127.0.0.1:' + [string](Get-SlotPortOf $sl) + '/v1' } else { 'http://127.0.0.1:' + [string](Get-SlotPortOf $sl) + '/v1' })
                }
            }
        }
    } elseif ($slotRef) {
        $slotIdx = [int]$slotRef.Idx
        $gen = Get-CtlSlotGeneration $slotIdx
        try { $phase = [string](Get-SlotPhase $slotRef) } catch { $phase = '' }
        $state = ConvertTo-CtlModelState $phase
        if ($phase -eq 'run') { $endpoint = ('http://127.0.0.1:' + [string](Get-SlotPortOf $slotRef) + '/v1') }
        $inUse = ((Get-CtlActiveLeaseCountForSlot $slotIdx) -gt 0)
    }
    if ($isCloud -and $slotRef) { $slotIdx = [int]$slotRef.Idx; $gen = Get-CtlSlotGeneration $slotIdx }
    $item = [ordered]@{}
    $item.modelId = [string]$Model.ModelId
    $item.name = [string]$Model.Name
    $item.kind = 'llm'
    $item.capabilities = @('text')
    $item.state = $state
    $item.inUse = [bool]$inUse
    if ($slotIdx -gt 0) {
        $item.slot = $slotIdx; $item.generation = [int]$gen
        # 手机/远端经 P2P 网关发聊天请求时使用的模型名（页面按 sN: 前缀选槽并摘掉前缀）
        $item.p2pModel = ('s' + [string]$slotIdx + ':' + [string]$Model.Name)
    }
    if ($endpoint) { $item.endpoint = $endpoint }
    return $item
}

function New-CtlLlmLease([string]$ClientId, $Model, [int]$SlotIdx, [int]$Generation) {
    $lease = New-Object PSObject -Property @{
        LeaseId = (New-CtlId 'l-')
        ClientId = [string]$ClientId
        Kind = 'llm'
        ModelId = [string]$Model.ModelId
        ModelName = [string]$Model.Name
        ModelPath = [string]$Model.Path
        Slot = [int]$SlotIdx
        Generation = [int]$Generation
        State = 'running'
        Progress = $null
        WasReady = $true
        TtlSec = 120
        ExpiresAt = [DateTime]::UtcNow.AddSeconds(120)
        CreatedAt = [DateTime]::UtcNow
        Revoked = $false
        RevokeReason = ''
        RevokedAt = $null
        OriginalKind = ''
        Scope = 'usage-llm'
    }
    return $lease
}

function New-CtlLlmReadyResponse($Lease, [string]$RequestId, [int]$Slot, [int]$Generation, [string]$Endpoint) {
    $r = [ordered]@{}
    $r.result = 'ready'
    $r.requestId = [string]$RequestId
    $r.kind = 'llm'
    $r.slot = [int]$Slot
    $r.generation = [int]$Generation
    $r.leaseId = [string]$Lease.LeaseId
    $r.leaseTtlSec = [int]$Lease.TtlSec
    $r.endpoint = [string]$Endpoint
    $r.p2pModel = ('s' + [string]$Slot + ':' + [string]$Lease.ModelName)
    $r.capabilities = @('text')
    $r.snapshotId = [int]$script:CtlSnapshot
    $m = [ordered]@{}
    $m.modelId = [string]$Lease.ModelId
    $m.name = [string]$Lease.ModelName
    $m.kind = 'llm'
    $m.state = 'running'
    $m.capabilities = @('text')
    $r.model = $m
    return $r
}

function Add-CtlLlmReadyRecord($Lease, [string]$RequestId, [string]$ClientId, [string]$Endpoint) {
    $loadId = New-CtlId 'ld-'
    while ($script:CtlLoads.ContainsKey($loadId) -or $script:CtlLoadsByLoadId.ContainsKey($loadId)) { $loadId = New-CtlId 'ld-' }
    $resp = New-CtlLlmReadyResponse $Lease $RequestId ([int]$Lease.Slot) ([int]$Lease.Generation) $Endpoint
    $resp['loadId'] = [string]$loadId
    $resp['pollPath'] = ('/control/v1/loads/' + [string]$loadId)
    $resp['retryAfterMs'] = 500
    $rec = New-Object PSObject -Property @{
        LoadId = [string]$loadId
        RequestId = [string]$RequestId
        LeaseId = [string]$Lease.LeaseId
        ClientId = [string]$ClientId
        Slot = [int]$Lease.Slot
        Generation = [int]$Lease.Generation
        Kind = 'llm'
        ModelId = [string]$Lease.ModelId
        CreatedAt = [DateTime]::UtcNow
        Response = $resp
        PendingLlm = $false
    }
    $script:CtlLoads[[string]$RequestId] = $rec
    $script:CtlLoadsByLoadId[[string]$loadId] = $rec
    return $rec
}

function New-CtlLlmPendingResponse([string]$RequestId, [string]$LoadId, $Model, [int]$Slot, [int]$Generation) {
    $r = [ordered]@{}
    $r.result = 'loading'
    $r.kind = 'llm'
    $r.requestId = [string]$RequestId
    $r.loadId = [string]$LoadId
    $r.slot = [int]$Slot
    $r.generation = [int]$Generation
    $r.p2pModel = ('s' + [string]$Slot + ':' + [string]$Model.Name)
    $r.capabilities = @('text')
    $r.retryAfterMs = 500
    $r.pollPath = ('/control/v1/loads/' + [string]$LoadId)
    $r.snapshotId = [int]$script:CtlSnapshot
    $m = [ordered]@{}
    $m.modelId = [string]$Model.ModelId
    $m.name = [string]$Model.Name
    $m.kind = 'llm'
    $m.state = 'loading'
    $m.capabilities = @('text')
    $r.model = $m
    return $r
}

function Add-CtlLlmPendingRecord([string]$RequestId, [string]$ClientId, $Model, [int]$Slot, [int]$Generation, [string]$OriginalKind, [string]$OriginalPath, [string]$OriginalAlias, [string]$OriginalKindPath, [string]$OriginalLlmPath, [bool]$SameModel) {
    $loadId = New-CtlId 'ld-'
    while ($script:CtlLoads.ContainsKey($loadId) -or $script:CtlLoadsByLoadId.ContainsKey($loadId)) { $loadId = New-CtlId 'ld-' }
    $resp = New-CtlLlmPendingResponse $RequestId $loadId $Model $Slot $Generation
    $rec = New-Object PSObject -Property @{
        LoadId = [string]$loadId
        RequestId = [string]$RequestId
        LeaseId = ''
        ClientId = [string]$ClientId
        Slot = [int]$Slot
        Generation = [int]$Generation
        Kind = 'llm'
        ModelId = [string]$Model.ModelId
        ModelName = [string]$Model.Name
        ModelPath = [string]$Model.Path
        CreatedAt = [DateTime]::UtcNow
        Response = $resp
        PendingLlm = $true
        StartReturned = $false
        OriginalKind = [string]$OriginalKind
        OriginalPath = [string]$OriginalPath
        OriginalAlias = [string]$OriginalAlias
        OriginalKindPath = [string]$OriginalKindPath
        OriginalLlmPath = [string]$OriginalLlmPath
        SameModel = [bool]$SameModel
        CloudModel = $false
    }
    $script:CtlLoads[[string]$RequestId] = $rec
    $script:CtlLoadsByLoadId[[string]$loadId] = $rec
    return $rec
}

function Set-CtlLlmPendingReady($Rec, $Target) {
    if (-not $Rec -or -not $Target) { return }
    $model = New-Object PSObject -Property @{ ModelId = [string]$Rec.ModelId; Name = [string]$Rec.ModelName; Path = [string]$Rec.ModelPath }
    $lease = New-CtlLlmLease ([string]$Rec.ClientId) $model ([int]$Rec.Slot) ([int]$Rec.Generation)
    $script:CtlLeases[$lease.LeaseId] = $lease
    $ep = ('http://127.0.0.1:' + [string](Get-SlotPortOf $Target) + '/v1')
    $ready = New-CtlLlmReadyResponse $lease ([string]$Rec.RequestId) ([int]$Rec.Slot) ([int]$Rec.Generation) $ep
    $ready['loadId'] = [string]$Rec.LoadId
    $ready['pollPath'] = ('/control/v1/loads/' + [string]$Rec.LoadId)
    $ready['retryAfterMs'] = 500
    $Rec.LeaseId = [string]$lease.LeaseId
    $Rec.Response = $ready
    $Rec.PendingLlm = $false
    $Rec.StartReturned = $false
    Set-CtlSnapshotNext
}

function Restore-CtlLlmFailureSlot([int]$SlotIdx, [string]$OriginalKind, [string]$OriginalPath, [string]$OriginalAlias, [string]$OriginalKindPath, [string]$OriginalLlmPath, [bool]$PreserveOriginal) {
    $slot = Get-CtlSlotByIndex $SlotIdx
    if (-not $slot) { return }
    $kind = [string]$OriginalKind
    if (-not $kind -or $kind -eq 'apihub') { $kind = 'llm' }
    $slot.Kind = $kind
    $slot.Engine = Get-CtlEngineForKind $kind
    try { $slot.NameLabel = ([string]$slot.BaseName + ' · ' + (Get-SlotKindLabel $kind)) } catch { }
    Set-SlotIni $slot '槽位类型' $kind
    if ($PreserveOriginal) {
        Set-SlotIni $slot '模型路径' ([string]$OriginalPath)
        Set-SlotIni $slot '装载源名' ([string]$OriginalAlias)
        Set-SlotIni $slot ('模型路径·' + $kind) ([string]$OriginalKindPath)
        Set-SlotIni $slot '模型路径·llm' ([string]$OriginalLlmPath)
    } else {
        Set-SlotIni $slot '模型路径' ''
        Set-SlotIni $slot '装载源名' ''
        Set-SlotIni $slot ('模型路径·' + $kind) ''
        Set-SlotIni $slot '模型路径·llm' ''
    }
    try { Update-SlotUI } catch { }
}

function Set-CtlLlmPendingError($Rec, $Target, [string]$Message) {
    if (-not $Rec) { return }
    $isCloud = $false
    try { if ($Rec.PSObject.Properties['CloudModel']) { $isCloud = [bool]$Rec.CloudModel } } catch { }
    if (-not $isCloud) {
        try { if ($Target) { [void](Stop-SlotEngine $Target) } } catch { }
        if ($Target) {
            try { Restore-CtlLlmFailureSlot ([int]$Rec.Slot) ([string]$Rec.OriginalKind) ([string]$Rec.OriginalPath) ([string]$Rec.OriginalAlias) ([string]$Rec.OriginalKindPath) ([string]$Rec.OriginalLlmPath) ([bool]$Rec.SameModel) } catch { }
            try { Add-CtlSlotGeneration ([int]$Rec.Slot) | Out-Null } catch { }
        }
    }
    $o = New-CtlError 'load_failed' ('LLM 模型加载失败：' + [string]$Message) $true
    $o.kind = 'llm'
    $o.requestId = [string]$Rec.RequestId
    $o.loadId = [string]$Rec.LoadId
    $o.slot = [int]$Rec.Slot
    $o.generation = [int]$Rec.Generation
    $o.snapshotId = [int]$script:CtlSnapshot
    $Rec.Response = $o
    $Rec.PendingLlm = $false
    $Rec.StartReturned = $false
    $Rec.LeaseId = ''
    Set-CtlSnapshotNext
}

function Set-CtlLlmReservation($Slot, $Model) {
    if (-not $Slot -or -not $Model) { return }
    $Slot.Kind = 'llm'
    try { $Slot.Engine = (Get-CtlEngineForKind 'llm') } catch { }
    try { $Slot.NameLabel = ([string]$Slot.BaseName + ' · ' + (Get-SlotKindLabel 'llm')) } catch { }
    Set-SlotIni $Slot '槽位类型' 'llm'
    Set-SlotIni $Slot '模型路径' ([string]$Model.Path)
    Set-SlotIni $Slot '装载源名' ([string]$Model.Name)
    Set-SlotIni $Slot '模型路径·llm' ([string]$Model.Path)
    try { Update-SlotUI } catch { }
}

function Invoke-CtlLlmLoadRequest($Req, $Body, [string]$RequestId, [string]$ClientId, [string]$ModelId) {
    $reqLoaderId = ''
    $hasReqLoaderId = $false
    if ($Body.PSObject.Properties['loaderInstanceId']) {
        $hasReqLoaderId = $true
        try { $reqLoaderId = ([string]$Body.loaderInstanceId).Trim() } catch { $reqLoaderId = '' }
    }
    if ($hasReqLoaderId -and $reqLoaderId -and ([string]$reqLoaderId -ne [string]$script:CtlLoaderInstanceId)) {
        $o = New-CtlError 'stale' '装载器实例已变化，请重新读取模型/槽位最新快照' $true
        $o.snapshotId = [int]$script:CtlSnapshot
        $tmpReplace = 0
        try { if ($Body.PSObject.Properties['replaceSlot']) { $tmpReplace = [int]$Body.replaceSlot } } catch { $tmpReplace = 0 }
        if ($tmpReplace -ge 1 -and $tmpReplace -le 3) { $o.slot = $tmpReplace; $o.generation = Get-CtlSlotGeneration $tmpReplace }
        $o.slots = @()
        foreach ($s in @($script:Slots)) { if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) { $o.slots += (Get-CtlSlotView $s) } }
        Send-CtlResponse $Req 200 $o
        return
    }
    if ($script:CtlLoads.ContainsKey($RequestId)) {
        $existing = $script:CtlLoads[$RequestId]
        if ($existing -and $existing.Response) { Send-CtlResponse $Req 200 $existing.Response }
        else { Send-CtlResponse $Req 200 (New-CtlError 'invalid_request' 'requestId 状态异常' $false) }
        return
    }
    if ($script:IsBusy) {
        $o = New-CtlError 'slot_busy' '装载器正在装载/停止，请稍后重试' $true
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $replaceFlag = $false; $replaceSlot = 0
    if ($Body.PSObject.Properties['replaceSlot'] -and $Body.replaceSlot -ne $null -and [string]$Body.replaceSlot -ne '') {
        try { $replaceSlot = [int]$Body.replaceSlot } catch { $replaceSlot = 0 }
        if ($replaceSlot -le 0) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'replaceSlot 非法' $false); return }
        if ($replaceSlot -eq 4) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '4 号槽位为固定 API 转发，不参与模型替换' $false); return }
        if ($replaceSlot -gt 3) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'replaceSlot 只能是 1-3' $false); return }
        $replaceFlag = $true
    }
    $expectedModelId = ''; $expectedGeneration = -1
    if ($replaceFlag) {
        $hasModel = $Body.PSObject.Properties['expectedSlotModelId']
        $hasGen = $Body.PSObject.Properties['expectedGeneration']
        $hasLoader = $Body.PSObject.Properties['loaderInstanceId']
        if (-not ($hasGen -and $hasLoader)) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '替换槽位必须提供 expectedGeneration 和 loaderInstanceId（expectedSlotModelId 可选，提供则校验）' $false); return }
        if (-not $reqLoaderId) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'loaderInstanceId 不能为空' $false); return }
        $expectedModelId = [string]$Body.expectedSlotModelId
        try { $expectedGeneration = [int]$Body.expectedGeneration } catch { $expectedGeneration = -1 }
        if ($expectedGeneration -lt 0) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'expectedGeneration 非法' $false); return }
    }
    $models = @(Get-CtlLlmCatalog $false)
    if ($models.Count -eq 0) {
        $o = [ordered]@{}
        $o.result = 'no_type_models'; $o.kind = 'llm'; $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'llm') + ' 类型模型'); $o.requestId = $RequestId; $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $model = $null
    foreach ($m in $models) { if ([string]$m.ModelId -eq $modelId) { $model = $m; break } }
    if (-not $model) {
        $models = @(Get-CtlLlmCatalog $true)
        foreach ($m in $models) { if ([string]$m.ModelId -eq $modelId) { $model = $m; break } }
    }
    if (-not $model) {
        $o = New-CtlError 'model_not_found' '指定模型不存在' $false
        $o.modelId = $modelId; $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 404 $o
        return
    }
    $pendLlm = Get-CtlActiveLlmPendingLoad ([string]$model.ModelId) 0
    if ($pendLlm) {
        $o = New-CtlError 'slot_busy' '该 LLM 模型正在加载中，请使用返回的 loadId 查询状态' $true
        $o.kind = 'llm'; $o.slot = [int]$pendLlm.Slot; $o.loadId = [string]$pendLlm.LoadId; $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $activeLease = Get-CtlLlmLeaseForModel ([string]$model.ModelId)
    if ($activeLease) {
        if ([string]$activeLease.ClientId -and [string]$activeLease.ClientId -ne $clientId) {
            $o = New-CtlError 'slot_busy' '该 LLM 模型已被其他调用方占用，请稍后重试' $true
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        $rec = Add-CtlLlmReadyRecord $activeLease $RequestId $clientId ('http://127.0.0.1:' + [string](Get-SlotPortOf (Get-CtlSlotByIndex ([int]$activeLease.Slot))) + '/v1')
        Send-CtlResponse $Req 200 $rec.Response
        return
    }
    $target = $null; $sameModel = $false
    $configured = Find-CtlLlmSlotForModel $model
    if ($configured) {
        $phaseC = ''
        try { $phaseC = [string](Get-SlotPhase $configured) } catch { }
        if ($phaseC -eq 'run') {
            $genNow = Get-CtlSlotGeneration ([int]$configured.Idx)
            $lease = New-CtlLlmLease $ClientId $model ([int]$configured.Idx) $genNow
            $script:CtlLeases[$lease.LeaseId] = $lease
            Set-CtlSnapshotNext
            $ep = ('http://127.0.0.1:' + [string](Get-SlotPortOf $configured) + '/v1')
            $rec = Add-CtlLlmReadyRecord $lease $RequestId $ClientId $ep
            Send-CtlResponse $Req 200 $rec.Response
            return
        }
        if ($phaseC -eq 'load') {
            $o = New-CtlError 'slot_busy' 'LLM 模型正在加载中，请稍后重试' $true
            $o.slot = [int]$configured.Idx; $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        $target = $configured; $sameModel = $true
    } elseif ($replaceFlag) {
        $target = Get-CtlSlotByIndex $replaceSlot
        if (-not $target) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '槽位不存在' $false); return }
        $view = Get-CtlSlotView $target
        $genNow = Get-CtlSlotGeneration $replaceSlot
        $idNow = [string]$view.modelId
        if (($hasModel -and $idNow -ne $expectedModelId) -or $genNow -ne $expectedGeneration) {
            $o = New-CtlError 'stale' '槽位当前模型/代次已变化，请以最新快照重新确认' $true
            $o.slot = $replaceSlot; $o.generation = $genNow; $o.snapshotId = [int]$script:CtlSnapshot; $o.slots = @()
            foreach ($s in @($script:Slots)) { if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) { $o.slots += (Get-CtlSlotView $s) } }
            Send-CtlResponse $Req 200 $o
            return
        }
        if (Test-CtlSlotBusy $target) {
            $o = New-CtlError 'slot_busy' '目标槽位正在加载或被活跃租约占用' $true
            $o.slot = $replaceSlot; $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
    } else {
        $target = Get-CtlFreeSlot
        if (-not $target) {
            $o = [ordered]@{}
            $o.result = 'slots_full'; $o.kind = 'llm'; $o.requestId = $RequestId; $o.modelId = [string]$model.ModelId
            $o.model = ([ordered]@{ modelId = [string]$model.ModelId; name = [string]$model.Name; kind = 'llm'; capabilities = @('text') })
            $occ = @()
            foreach ($s in @($script:Slots)) {
                if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) { $sv = Get-CtlSlotView $s; if ($sv.occupied) { $occ += $sv } }
            }
            $o.occupied = @($occ); $o.replaceable = @(1, 2, 3); $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
    }
    if (-not $target) { Send-CtlResponse $Req 500 (New-CtlError 'internal_error' '未确定目标槽位' $true); return }
    if (Get-CtlActiveLlmPendingLoad '' ([int]$target.Idx)) {
        $o = New-CtlError 'slot_busy' '目标槽位正在加载' $true
        $o.slot = [int]$target.Idx; $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $phaseT = ''
    try { $phaseT = [string](Get-SlotPhase $target) } catch { }
    if ($phaseT -eq 'load') {
        $o = New-CtlError 'slot_busy' '目标槽位正在加载' $true
        $o.slot = [int]$target.Idx; $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    if ($phaseT -eq 'run') {
        if (Get-CtlLeaseForSlot ([int]$target.Idx)) {
            $o = New-CtlError 'slot_busy' '目标槽位有活跃租约' $true
            $o.slot = [int]$target.Idx; $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        if (-not (Stop-CtlSlotForReplacement $target)) {
            $o = New-CtlError 'slot_busy' '目标槽位正在运行且无法停止' $true
            $o.slot = [int]$target.Idx; $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
    } elseif (Get-CtlLeaseForSlot ([int]$target.Idx)) {
        $o = New-CtlError 'slot_busy' '目标槽位有活跃租约' $true
        $o.slot = [int]$target.Idx; $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $origKind = [string]$target.Kind
    if (-not $origKind -or $origKind -eq 'apihub') { $origKind = 'llm' }
    $isCloud = $false
    try { if ($model.PSObject.Properties['CloudId'] -and [string]$model.CloudId) { $isCloud = $true } } catch { }
    $origPath = ''; $origAlias = ''; $origKindPath = ''; $origLlmPath = ''
    try { $origPath = [string](Get-SlotIni $target '模型路径') } catch { }
    try { $origAlias = [string](Get-SlotIni $target '装载源名') } catch { }
    try { $origKindPath = [string](Get-SlotIni $target ('模型路径·' + $origKind)) } catch { }
    try { $origLlmPath = [string](Get-SlotIni $target '模型路径·llm') } catch { }
    $gen = Add-CtlSlotGeneration ([int]$target.Idx)
    if (-not $isCloud) { Set-CtlLlmReservation $target $model }
    $rec = Add-CtlLlmPendingRecord $RequestId $ClientId $model ([int]$target.Idx) $gen $origKind $origPath $origAlias $origKindPath $origLlmPath $sameModel
    if ($rec.PSObject.Properties['CloudModel']) { $rec.CloudModel = $isCloud } else { $rec | Add-Member -NotePropertyName CloudModel -NotePropertyValue $isCloud -Force }
    Send-CtlResponse $Req 200 $rec.Response
    if ($script:CtlDeferStart) {
        if (-not $script:CtlStartQueue) { $script:CtlStartQueue = New-Object System.Collections.ArrayList }
        [void]$script:CtlStartQueue.Add((New-Object PSObject -Property @{ Kind = 'llm'; Target = $target; Rec = $rec }))
        return
    }
    $script:CtlDraining = $false
    try {
        $startErr = ''
        try { $startErr = [string](Start-SlotQuick $target) } catch { $startErr = $_.Exception.Message }
        if ($startErr) {
            if ($startErr -match '仍在|正在.*加载|进程还活着' -and (Test-SlotAlive $target)) {
                $rec.StartReturned = $true
                try { Write-StartLog ('LLM 控制面加载仍在进行：槽位 ' + [string]$rec.Slot + '；' + $startErr) } catch { }
                return
            }
            Set-CtlLlmPendingError $rec $target $startErr
            return
        }
        Set-CtlLlmPendingReady $rec $target
    } catch {
        try { Set-CtlLlmPendingError $rec $target $_.Exception.Message } catch { }
    }
}

function Get-CtlModelsResponse([string]$Kind) {
    $kindKey = ([string]$Kind).ToLowerInvariant()
    if ($kindKey -eq 'llm') {
        $models = @(Get-CtlLlmCatalog $false)
        if ($models.Count -eq 0) {
            $o = [ordered]@{}
            $o.result = 'no_type_models'
            $o.kind = 'llm'
            $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'llm') + ' 类型模型')
            $o.snapshotId = [int]$script:CtlSnapshot
            return $o
        }
        $items = @()
        foreach ($m in $models) { $items += (Get-CtlLlmModelItem $m) }
        $o = [ordered]@{}
        $o.result = 'models'
        $o.kind = 'llm'
        $o.items = @($items)
        $o.snapshotId = [int]$script:CtlSnapshot
        return $o
    }
    if ($kindKey -eq 'vc') {
        $models = @(Get-CtlVcCatalog $false)
        if ($models.Count -eq 0) {
            $o = [ordered]@{}
            $o.result = 'no_type_models'
            $o.kind = 'vc'
            $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'vc') + ' 类型模型')
            $o.snapshotId = [int]$script:CtlSnapshot
            return $o
        }
        $items = @()
        foreach ($m in $models) { $items += (Get-CtlVcModelItem $m) }
        $o = [ordered]@{}
        $o.result = 'models'
        $o.kind = 'vc'
        $o.items = @($items)
        $o.snapshotId = [int]$script:CtlSnapshot
        return $o
    }
    if ($kindKey -eq 'asr') {
        $models = @(Get-CtlAsrCatalog $false)
        if ($models.Count -eq 0) {
            $o = [ordered]@{}
            $o.result = 'no_type_models'
            $o.kind = 'asr'
            $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'asr') + ' 类型模型')
            $o.snapshotId = [int]$script:CtlSnapshot
            return $o
        }
        $items = @()
        foreach ($m in $models) { $items += (Get-CtlAsrModelItem $m) }
        $o = [ordered]@{}
        $o.result = 'models'
        $o.kind = 'asr'
        $o.items = @($items)
        $o.snapshotId = [int]$script:CtlSnapshot
        return $o
    }
    $e = New-CtlError 'unsupported_kind' ('当前版本尚未实现该模型类型：' + [string]$Kind) $false
    return $e
}

function Find-CtlModelSlotTarget($Model) {
    $slot = Test-CtlModelAlreadyInSlot ([string]$Model.Path) 'vc'
    if ($slot) { return $slot }
    return (Get-CtlFreeSlot)
}

function Set-CtlAsrReservation($Slot, $Model) {
    if (-not $Slot -or -not $Model) { return }
    $Slot.Kind = 'asr'
    $Slot.Engine = $AsrEnginePath
    try { $Slot.NameLabel = ([string]$Slot.BaseName + ' · ' + (Get-SlotKindLabel 'asr')) } catch { }
    Set-SlotIni $Slot '槽位类型' 'asr'
    Set-SlotIni $Slot '模型路径' ([string]$Model.Path)
    Set-SlotIni $Slot '装载源名' ([string]$Model.Name)
    Set-SlotIni $Slot '模型路径·asr' ([string]$Model.Path)
    try { Update-SlotUI } catch { }
}

function Restore-CtlAsrFailureSlot([int]$SlotIdx, [string]$OriginalKind, [string]$OriginalPath, [string]$OriginalAlias, [string]$OriginalKindPath, [string]$OriginalAsrPath, [bool]$PreserveOriginal) {
    $slot = Get-CtlSlotByIndex $SlotIdx
    if (-not $slot) { return }
    $kind = [string]$OriginalKind
    if (-not $kind -or $kind -eq 'apihub') { $kind = 'llm' }
    $slot.Kind = $kind
    $slot.Engine = Get-CtlEngineForKind $kind
    try { $slot.NameLabel = ([string]$slot.BaseName + ' · ' + (Get-SlotKindLabel $kind)) } catch { }
    Set-SlotIni $slot '槽位类型' $kind
    if ($PreserveOriginal) {
        Set-SlotIni $slot '模型路径' ([string]$OriginalPath)
        Set-SlotIni $slot '装载源名' ([string]$OriginalAlias)
        Set-SlotIni $slot ('模型路径·' + $kind) ([string]$OriginalKindPath)
        Set-SlotIni $slot '模型路径·asr' ([string]$OriginalAsrPath)
    } else {
        Set-SlotIni $slot '模型路径' ''
        Set-SlotIni $slot '装载源名' ''
        Set-SlotIni $slot ('模型路径·' + $kind) ''
        Set-SlotIni $slot '模型路径·asr' ''
        if ($kind -ne 'vc') { Set-SlotIni $slot '模型路径·vc' '' }
    }
    try { Update-SlotUI } catch { }
}

function Invoke-CtlAsrLoadRequest($Req, $Body, [string]$RequestId, [string]$ClientId, [string]$ModelId) {
    $reqLoaderId = ''
    $hasReqLoaderId = $false
    if ($Body.PSObject.Properties['loaderInstanceId']) {
        $hasReqLoaderId = $true
        try { $reqLoaderId = ([string]$Body.loaderInstanceId).Trim() } catch { $reqLoaderId = '' }
    }
    if ($hasReqLoaderId -and $reqLoaderId -and ([string]$reqLoaderId -ne [string]$script:CtlLoaderInstanceId)) {
        $o = New-CtlError 'stale' '装载器实例已变化，请重新读取模型/槽位最新快照' $true
        $o.snapshotId = [int]$script:CtlSnapshot
        $tmpReplace = 0
        try { if ($Body.PSObject.Properties['replaceSlot']) { $tmpReplace = [int]$Body.replaceSlot } } catch { $tmpReplace = 0 }
        if ($tmpReplace -ge 1 -and $tmpReplace -le 3) {
            $o.slot = $tmpReplace
            $o.generation = Get-CtlSlotGeneration $tmpReplace
        }
        $o.slots = @()
        foreach ($s in @($script:Slots)) { if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) { $o.slots += (Get-CtlSlotView $s) } }
        Send-CtlResponse $Req 200 $o
        return
    }
    if ($script:CtlLoads.ContainsKey($RequestId)) {
        $existing = $script:CtlLoads[$RequestId]
        if ($existing -and $existing.Response) { Send-CtlResponse $Req 200 $existing.Response }
        else { Send-CtlResponse $Req 200 (New-CtlError 'invalid_request' 'requestId 状态异常' $false) }
        return
    }
    if ($script:IsBusy) {
        $o = New-CtlError 'slot_busy' '装载器正在装载/停止，请稍后重试' $true
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }

    $replaceFlag = $false
    $replaceSlot = 0
    if ($Body.PSObject.Properties['replaceSlot'] -and $Body.replaceSlot -ne $null -and [string]$Body.replaceSlot -ne '') {
        try { $replaceSlot = [int]$Body.replaceSlot } catch { $replaceSlot = 0 }
        if ($replaceSlot -le 0) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'replaceSlot 非法' $false); return }
        if ($replaceSlot -eq 4) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '4 号槽位为固定 API 转发，不参与模型替换' $false); return }
        if ($replaceSlot -gt 3) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'replaceSlot 只能是 1-3' $false); return }
        $replaceFlag = $true
    }
    $expectedModelId = ''
    $expectedGeneration = -1
    if ($replaceFlag) {
        $hasModel = $Body.PSObject.Properties['expectedSlotModelId']
        $hasGen = $Body.PSObject.Properties['expectedGeneration']
        $hasLoader = $Body.PSObject.Properties['loaderInstanceId']
        if (-not ($hasGen -and $hasLoader)) {
            Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '替换槽位必须提供 expectedGeneration 和 loaderInstanceId（expectedSlotModelId 可选，提供则校验）' $false)
            return
        }
        if (-not $reqLoaderId) {
            Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'loaderInstanceId 不能为空' $false)
            return
        }
        $expectedModelId = [string]$Body.expectedSlotModelId
        try { $expectedGeneration = [int]$Body.expectedGeneration } catch { $expectedGeneration = -1 }
        if ($expectedGeneration -lt 0) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'expectedGeneration 非法' $false); return }
    }

    $models = @(Get-CtlAsrCatalog $false)
    if ($models.Count -eq 0) {
        $o = [ordered]@{}
        $o.result = 'no_type_models'
        $o.kind = 'asr'
        $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'asr') + ' 类型模型')
        $o.requestId = $RequestId
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $model = $null
    foreach ($m in $models) { if ([string]$m.ModelId -eq $modelId) { $model = $m; break } }
    if (-not $model) {
        $models = @(Get-CtlAsrCatalog $true)
        if ($models.Count -eq 0) {
            $o = [ordered]@{}
            $o.result = 'no_type_models'
            $o.kind = 'asr'
            $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'asr') + ' 类型模型')
            $o.requestId = $RequestId
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        foreach ($m in $models) { if ([string]$m.ModelId -eq $modelId) { $model = $m; break } }
    }
    if (-not $model) {
        $o = New-CtlError 'model_not_found' '指定模型不存在' $false
        $o.modelId = $modelId
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 404 $o
        return
    }
    $pendAsr = Get-CtlActiveAsrPendingLoad ([string]$model.ModelId) 0
    if ($pendAsr) {
        $o = New-CtlError 'slot_busy' '该 ASR 模型正在加载中，请使用返回的 loadId 查询状态' $true
        $o.kind = 'asr'
        $o.slot = [int]$pendAsr.Slot
        $o.loadId = [string]$pendAsr.LoadId
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }

    $target = $null
    $sameModel = $false
    $configured = Find-CtlAsrSlotForModel $model
    if ($configured) {
        $phaseC = ''
        try { $phaseC = [string](Get-SlotPhase $configured) } catch { }
        if ($phaseC -eq 'run') {
            $genNow = Get-CtlSlotGeneration ([int]$configured.Idx)
            $lease = New-CtlAsrLease $ClientId $model ([int]$configured.Idx) $genNow
            $script:CtlLeases[$lease.LeaseId] = $lease
            Set-CtlSnapshotNext
            $ep = ('http://127.0.0.1:' + [string](Get-SlotPortOf $configured))
            $apiKey = [string]$configured.ApiKey
            if (-not $apiKey) { try { $apiKey = [string](Get-SlotIni $configured 'API密钥') } catch { } }
            $rec = Add-CtlAsrReadyRecord $lease $RequestId $ClientId $ep $apiKey
            Send-CtlResponse $Req 200 $rec.Response
            return
        }
        if ($phaseC -eq 'load') {
            $o = New-CtlError 'slot_busy' 'ASR 模型正在加载中，请稍后重试' $true
            $o.slot = [int]$configured.Idx
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        $target = $configured
        $sameModel = $true
    } else {
        if ($replaceFlag) {
            $target = Get-CtlSlotByIndex $replaceSlot
            if (-not $target) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '槽位不存在' $false); return }
            $view = Get-CtlSlotView $target
            $genNow = Get-CtlSlotGeneration $replaceSlot
            $idNow = [string]$view.modelId
            if (($hasModel -and $idNow -ne $expectedModelId) -or $genNow -ne $expectedGeneration) {
                $o = New-CtlError 'stale' '槽位当前模型/代次已变化，请以最新快照重新确认' $true
                $o.slot = $replaceSlot
                $o.generation = $genNow
                $o.snapshotId = [int]$script:CtlSnapshot
                $o.slots = @()
                foreach ($s in @($script:Slots)) { if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) { $o.slots += (Get-CtlSlotView $s) } }
                Send-CtlResponse $Req 200 $o
                return
            }
            if (Test-CtlSlotBusy $target) {
                $o = New-CtlError 'slot_busy' '目标槽位正在加载或被活跃租约占用' $true
                $o.slot = $replaceSlot
                $o.snapshotId = [int]$script:CtlSnapshot
                Send-CtlResponse $Req 200 $o
                return
            }
        } else {
            $target = Get-CtlFreeSlot
            if (-not $target) {
                $o = [ordered]@{}
                $o.result = 'slots_full'
                $o.kind = 'asr'
                $o.requestId = $RequestId
                $o.modelId = [string]$model.ModelId
                $o.model = ([ordered]@{ modelId = [string]$model.ModelId; name = [string]$model.Name; kind = 'asr'; capabilities = @('asr') })
                $occ = @()
                foreach ($s in @($script:Slots)) {
                    if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) {
                        $sv = Get-CtlSlotView $s
                        if ($sv.occupied) { $occ += $sv }
                    }
                }
                $o.occupied = @($occ)
                $o.replaceable = @(1, 2, 3)
                $o.snapshotId = [int]$script:CtlSnapshot
                Send-CtlResponse $Req 200 $o
                return
            }
        }
    }
    if (-not $target) { Send-CtlResponse $Req 500 (New-CtlError 'internal_error' '未确定目标槽位' $true); return }
    if (Get-CtlActiveAsrPendingLoad '' ([int]$target.Idx)) {
        $o = New-CtlError 'slot_busy' '目标槽位正在加载' $true
        $o.slot = [int]$target.Idx
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }

    $phaseT = ''
    try { $phaseT = [string](Get-SlotPhase $target) } catch { }
    if ($phaseT -eq 'load') {
        $o = New-CtlError 'slot_busy' '目标槽位正在加载' $true
        $o.slot = [int]$target.Idx
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    if ($phaseT -eq 'run') {
        if (Get-CtlLeaseForSlot ([int]$target.Idx)) {
            $o = New-CtlError 'slot_busy' '目标槽位有活跃租约' $true
            $o.slot = [int]$target.Idx
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        if (-not (Stop-CtlSlotForReplacement $target)) {
            $o = New-CtlError 'slot_busy' '目标槽位正在运行且无法停止' $true
            $o.slot = [int]$target.Idx
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
    } elseif (Get-CtlLeaseForSlot ([int]$target.Idx)) {
        $o = New-CtlError 'slot_busy' '目标槽位有活跃租约' $true
        $o.slot = [int]$target.Idx
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }

    $origKind = [string]$target.Kind
    if (-not $origKind -or $origKind -eq 'apihub') { $origKind = 'llm' }
    $origPath = ''
    $origAlias = ''
    $origKindPath = ''
    $origAsrPath = ''
    try { $origPath = [string](Get-SlotIni $target '模型路径') } catch { }
    try { $origAlias = [string](Get-SlotIni $target '装载源名') } catch { }
    try { $origKindPath = [string](Get-SlotIni $target ('模型路径·' + $origKind)) } catch { }
    try { $origAsrPath = [string](Get-SlotIni $target '模型路径·asr') } catch { }

    $gen = Add-CtlSlotGeneration ([int]$target.Idx)
    Set-CtlAsrReservation $target $model
    $rec = Add-CtlAsrPendingRecord $RequestId $ClientId $model ([int]$target.Idx) $gen $origKind $origPath $origAlias $origKindPath $origAsrPath $sameModel
    Send-CtlResponse $Req 200 $rec.Response
    if ($script:CtlDeferStart) {
        if (-not $script:CtlStartQueue) { $script:CtlStartQueue = New-Object System.Collections.ArrayList }
        [void]$script:CtlStartQueue.Add((New-Object PSObject -Property @{ Kind = 'asr'; Target = $target; Rec = $rec }))
        return
    }
    # 先回 pending，再进入同步等待；Wait-Engine 的 DoEvents 期间放行控制泵，客户端可轮询 /loads 与 /slots
    $script:CtlDraining = $false
    try {
        $startErr = ''
        try { $startErr = [string](Start-SlotQuick $target) } catch { $startErr = $_.Exception.Message }
        if ($startErr) {
            Set-CtlAsrPendingError $rec $target $startErr
            return
        }
        Set-CtlAsrPendingReady $rec $target
    } catch {
        try { Set-CtlAsrPendingError $rec $target $_.Exception.Message } catch { }
    }
}

function Invoke-CtlLoadRequest($Req, $Body) {
    if ($null -eq $Body) {
        Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '请求体不是合法 JSON' $false)
        return
    }
    $kind = ([string]$Body.kind).Trim().ToLowerInvariant()
    $modelId = ([string]$Body.modelId).Trim()
    $requestId = ([string]$Body.requestId).Trim()
    $clientId = ([string]$Body.clientId).Trim()
    if (-not $kind) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '缺少 kind' $false); return }
    if (-not $modelId) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '缺少 modelId' $false); return }
    if ($kind -ne 'vc' -and $kind -ne 'asr' -and $kind -ne 'llm') {
        Send-CtlResponse $Req 400 (New-CtlError 'unsupported_kind' ('当前版本尚未实现该模型加载：' + $kind) $false)
        return
    }
    if ($requestId) {
        if ($requestId.Length -gt 128) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'requestId 过长' $false); return }
    } else {
        $requestId = New-CtlId 'r-'
        while ($script:CtlLoads.ContainsKey($requestId)) { $requestId = New-CtlId 'r-' }
    }
    if (-not $clientId) { $clientId = 'local' }
    if ($clientId.Length -gt 128) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'clientId 过长' $false); return }

    if ($kind -eq 'asr') {
        Invoke-CtlAsrLoadRequest $Req $Body $requestId $clientId $modelId
        return
    }
    if ($kind -eq 'llm') {
        Invoke-CtlLlmLoadRequest $Req $Body $requestId $clientId $modelId
        return
    }

    $reqLoaderId = ''
    $hasReqLoaderId = $false
    if ($Body.PSObject.Properties['loaderInstanceId']) {
        $hasReqLoaderId = $true
        try { $reqLoaderId = ([string]$Body.loaderInstanceId).Trim() } catch { $reqLoaderId = '' }
    }
    if ($hasReqLoaderId -and $reqLoaderId -and ([string]$reqLoaderId -ne [string]$script:CtlLoaderInstanceId)) {
        $o = New-CtlError 'stale' '装载器实例已变化，请重新读取模型/槽位最新快照' $true
        $o.snapshotId = [int]$script:CtlSnapshot
        $tmpReplace = 0
        try { if ($Body.PSObject.Properties['replaceSlot']) { $tmpReplace = [int]$Body.replaceSlot } } catch { $tmpReplace = 0 }
        if ($tmpReplace -ge 1 -and $tmpReplace -le 3) {
            $o.slot = $tmpReplace
            $o.generation = Get-CtlSlotGeneration $tmpReplace
        }
        $o.slots = @()
        foreach ($s in @($script:Slots)) { if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) { $o.slots += (Get-CtlSlotView $s) } }
        Send-CtlResponse $Req 200 $o
        return
    }

    if ($script:CtlLoads.ContainsKey($requestId)) {
        $existing = $script:CtlLoads[$requestId]
        if ($existing -and $existing.Response) { Send-CtlResponse $Req 200 $existing.Response }
        else { Send-CtlResponse $Req 200 (New-CtlError 'invalid_request' 'requestId 状态异常' $false) }
        return
    }

    $models = @(Get-CtlVcCatalog $false)
    if ($models.Count -eq 0) {
        $o = [ordered]@{}
        $o.result = 'no_type_models'
        $o.kind = 'vc'
        $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'vc') + ' 类型模型')
        $o.requestId = $requestId
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $model = $null
    foreach ($m in $models) { if ([string]$m.ModelId -eq $modelId) { $model = $m; break } }
    if (-not $model) {
        $models = @(Get-CtlVcCatalog $true)
        if ($models.Count -eq 0) {
            $o = [ordered]@{}
            $o.result = 'no_type_models'
            $o.kind = 'vc'
            $o.hint = ('装载器未找到 ' + (Get-CtlKindDisplay 'vc') + ' 类型模型')
            $o.requestId = $requestId
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        foreach ($m in $models) { if ([string]$m.ModelId -eq $modelId) { $model = $m; break } }
    }
    if (-not $model) {
        $o = New-CtlError 'model_not_found' '指定模型不存在' $false
        $o.modelId = $modelId
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 404 $o
        return
    }

    # 同一模型已有活跃 VC 租约：同一本机调用方可直接复用；只允许同一 clientId。
    $active = Get-CtlLeaseForModel ([string]$model.ModelId)
    if ($active) {
        if ([string]$active.ClientId -and [string]$active.ClientId -ne $clientId) {
            $o = New-CtlError 'slot_busy' '该 VC 模型已被其他本机调用方占用' $true
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
        $rec = Add-CtlLoadRecord $active $requestId $clientId
        Send-CtlResponse $Req 200 $rec.Response
        return
    }

    $replaceFlag = $false
    $replaceSlot = 0
    if ($Body.PSObject.Properties['replaceSlot'] -and $Body.replaceSlot -ne $null -and [string]$Body.replaceSlot -ne '') {
        try { $replaceSlot = [int]$Body.replaceSlot } catch { $replaceSlot = 0 }
        if ($replaceSlot -le 0) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'replaceSlot 非法' $false); return }
        if ($replaceSlot -eq 4) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '4 号槽位为固定 API 转发，不参与模型替换' $false); return }
        if ($replaceSlot -gt 3) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'replaceSlot 只能是 1-3' $false); return }
        $replaceFlag = $true
    }

    $expectedModelId = ''
    $expectedGeneration = -1
    if ($replaceFlag) {
        $hasModel = $Body.PSObject.Properties['expectedSlotModelId']
        $hasGen = $Body.PSObject.Properties['expectedGeneration']
        $hasLoader = $Body.PSObject.Properties['loaderInstanceId']
        if (-not ($hasGen -and $hasLoader)) {
            Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '替换槽位必须提供 expectedGeneration 和 loaderInstanceId（expectedSlotModelId 可选，提供则校验）' $false)
            return
        }
        if (-not $reqLoaderId) {
            Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'loaderInstanceId 不能为空' $false)
            return
        }
        $expectedModelId = [string]$Body.expectedSlotModelId
        try { $expectedGeneration = [int]$Body.expectedGeneration } catch { $expectedGeneration = -1 }
        if ($expectedGeneration -lt 0) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' 'expectedGeneration 非法' $false); return }
    }

    $target = $null
    if ($replaceFlag) {
        $target = Get-CtlSlotByIndex $replaceSlot
        if (-not $target) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '槽位不存在' $false); return }
        $view = Get-CtlSlotView $target
        $genNow = Get-CtlSlotGeneration $replaceSlot
        $idNow = [string]$view.modelId
        if (($hasModel -and $idNow -ne $expectedModelId) -or $genNow -ne $expectedGeneration) {
            $o = New-CtlError 'stale' '槽位当前模型/代次已变化，请以最新快照重新确认' $true
            $o.slot = $replaceSlot
            $o.generation = $genNow
            $o.snapshotId = [int]$script:CtlSnapshot
            $o.slots = @()
            foreach ($s in @($script:Slots)) { if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) { $o.slots += (Get-CtlSlotView $s) } }
            Send-CtlResponse $Req 200 $o
            return
        }
        if (Test-CtlSlotBusy $target) {
            $o = New-CtlError 'slot_busy' '目标槽位正在加载或被活跃租约占用，不能替换' $true
            $o.slot = $replaceSlot
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
    } else {
        $target = Find-CtlModelSlotTarget $model
        if (-not $target) {
            $o = [ordered]@{}
            $o.result = 'slots_full'
            $o.kind = 'vc'
            $o.requestId = $requestId
            $o.modelId = [string]$model.ModelId
            $o.model = ([ordered]@{ modelId = [string]$model.ModelId; name = [string]$model.Name; kind = 'vc'; capabilities = @('vc', 'realtime-vc') })
            $occ = @()
            foreach ($s in @($script:Slots)) {
                if ([int]$s.Idx -ge 1 -and [int]$s.Idx -le 3) {
                    $sv = Get-CtlSlotView $s
                    if ($sv.occupied) { $occ += $sv }
                }
            }
            $o.occupied = @($occ)
            $o.replaceable = @(1, 2, 3)
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
    }

    if (Test-CtlSlotBusy $target) {
        $o = New-CtlError 'slot_busy' '目标槽位正在加载或被活跃租约占用' $true
        $o.slot = [int]$target.Idx
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    if ((Get-SlotPhase $target) -eq 'run') {
        if (-not (Stop-CtlSlotForReplacement $target)) {
            $o = New-CtlError 'slot_busy' '目标槽位正在运行且无法停止' $true
            $o.slot = [int]$target.Idx
            $o.snapshotId = [int]$script:CtlSnapshot
            Send-CtlResponse $Req 200 $o
            return
        }
    }

    $originalKind = [string]$target.Kind
    if (-not $originalKind -or $originalKind -eq 'apihub') { $originalKind = 'llm' }
    $gen = Add-CtlSlotGeneration ([int]$target.Idx)
    $lease = New-CtlVcLease $clientId $model ([int]$target.Idx) $gen $originalKind
    # 20261227：租用前快照槽位原配置，释放/失败时原样恢复，防止把原本就是 VC 的槽位清空
    $lease.OriginalPath = [string](Get-SlotIni $target '模型路径')
    $lease.OriginalAlias = [string](Get-SlotIni $target '装载源名')
    $lease.OriginalVcPath = [string](Get-SlotIni $target '模型路径·vc')
    $lease.OriginalKindPath = [string](Get-SlotIni $target ('模型路径·' + $originalKind))
    Set-CtlVcReservation $target $lease
    $script:CtlLeases[$lease.LeaseId] = $lease
    $rec = Add-CtlLoadRecord $lease $requestId $clientId
    Send-CtlResponse $Req 200 $rec.Response
}

function Get-CtlLoadRecordById([string]$Id) {
    if (-not $Id) { return $null }
    if ($script:CtlLoadsByLoadId.ContainsKey($Id)) { return $script:CtlLoadsByLoadId[$Id] }
    if ($script:CtlLoads.ContainsKey($Id)) { return $script:CtlLoads[$Id] }
    return $null
}

function Invoke-CtlLoadsGet($Req, [string]$LoadId, [string]$Query) {
    $rec = Get-CtlLoadRecordById ([string]$LoadId)
    if (-not $rec) {
        Send-CtlResponse $Req 404 (New-CtlError 'not_found' '未知的 loadId' $false)
        return
    }
    $wait = 0
    try { $wait = [int](Get-CtlQueryValue $Query 'wait') } catch { $wait = 0 }
    if ($wait -gt 20) { $wait = 20 }
    if ($wait -gt 0 -and $rec.Response -and [string]$rec.Response.result -eq 'loading') {
        $waitId = [string]$LoadId
        if ($rec.LoadId) { $waitId = [string]$rec.LoadId }
        [void]$script:CtlWaiters.Add((New-Object PSObject -Property @{
            Request = $Req
            LoadId = $waitId
            Deadline = [DateTime]::UtcNow.AddSeconds($wait)
        }))
        return
    }
    if ($rec.Response) { Send-CtlResponse $Req 200 $rec.Response }
    else { Send-CtlResponse $Req 404 (New-CtlError 'not_found' 'loadId 状态不存在' $false) }
}

function Invoke-CtlLoadCancel($Req, [string]$LoadId) {
    $rec = Get-CtlLoadRecordById ([string]$LoadId)
    if (-not $rec) {
        Send-CtlResponse $Req 404 (New-CtlError 'not_found' '未知的 loadId' $false)
        return
    }
    $o = [ordered]@{}
    $o.result = 'cancelled'
    $o.requestId = [string]$rec.RequestId
    $o.loadId = [string]$rec.LoadId
    $o.message = '已取消本次等待；装载/租约不会被强制终止'
    $o.snapshotId = [int]$script:CtlSnapshot
    Send-CtlResponse $Req 200 $o
}

function Invoke-CtlLeaseHeartbeat($Req, [string]$LeaseId, $Body) {
    if (-not $script:CtlLeases.ContainsKey($LeaseId)) {
        Send-CtlResponse $Req 404 (New-CtlError 'not_found' '未知的 leaseId' $false)
        return
    }
    $lease = $script:CtlLeases[$LeaseId]
    if (-not $lease) { Send-CtlResponse $Req 404 (New-CtlError 'not_found' 'lease 不存在' $false); return }
    if (-not $Body) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '心跳体不是合法 JSON' $false); return }
    $clientId = ''
    if ($Body.PSObject.Properties['clientId']) { $clientId = ([string]$Body.clientId).Trim() }
    if ($clientId -and [string]$lease.ClientId -and $clientId -ne [string]$lease.ClientId) {
        Send-CtlResponse $Req 403 (New-CtlError 'invalid_request' 'clientId 与租约不匹配' $false)
        return
    }
    if ([bool]$lease.Revoked) {
        $code = 'cancelled'
        if ([string]$lease.RevokeReason -eq 'lease_expired') { $code = 'timeout' }
        $o = New-CtlError $code '租约已失效' ($code -eq 'timeout')
        $o.leaseId = $LeaseId
        $o.revoked = $true
        $o.revokeReason = [string]$lease.RevokeReason
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    if ($lease.ExpiresAt -le [DateTime]::UtcNow) {
        try { [void](Remove-CtlLease $LeaseId 'lease_expired') } catch { }
        $o = New-CtlError 'timeout' '租约已过期' $true
        $o.leaseId = $LeaseId
        $o.revoked = $true
        $o.snapshotId = [int]$script:CtlSnapshot
        Send-CtlResponse $Req 200 $o
        return
    }
    $changed = $false
    if ($Body.PSObject.Properties['state'] -and $null -ne $Body.state -and [string]$Body.state -ne '') {
        $s = ([string]$Body.state).Trim().ToLowerInvariant()
        if ($s -eq 'ready') { $s = 'running' }
        if ($s -in @('loading', 'running', 'stopped', 'error')) {
            if ($s -ne [string]$lease.State) { $lease.State = $s; $changed = $true }
            if ($s -eq 'running') { $lease.WasReady = $true }
        } else {
            Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '心跳 state 只能是 loading/running/stopped/error' $false)
            return
        }
    }
    if ($Body.PSObject.Properties['progress'] -and $null -ne $Body.progress -and [string]$Body.progress -ne '') {
        try {
            $p = [double]$Body.progress
            if ($p -lt 0) { $p = 0 }
            if ($p -gt 1) { $p = 1 }
            $lease.Progress = $p
        } catch { }
    }
    if ($Body.PSObject.Properties['ttlSec'] -and $null -ne $Body.ttlSec -and [string]$Body.ttlSec -ne '') {
        try {
            $ttl = [int]$Body.ttlSec
            if ($ttl -lt 10) { $ttl = 10 }
            if ($ttl -gt 300) { $ttl = 300 }
            $lease.TtlSec = $ttl
        } catch { }
    }
    $lease.ExpiresAt = [DateTime]::UtcNow.AddSeconds([int]$lease.TtlSec)
    if ($changed) { Set-CtlSnapshotNext }
    Sync-CtlLoadRecords $lease
    $o = [ordered]@{}
    $o.result = 'ok'
    $o.leaseId = [string]$lease.LeaseId
    $o.state = [string]$lease.State
    $o.progress = $lease.Progress
    $o.ttlSec = [int]$lease.TtlSec
    $o.expiresAt = (Format-CtlUtc ([DateTime]$lease.ExpiresAt))
    $o.revoked = $false
    $o.snapshotId = [int]$script:CtlSnapshot
    Send-CtlResponse $Req 200 $o
}

function Invoke-CtlLeaseRelease($Req, [string]$LeaseId) {
    if (-not $script:CtlLeases.ContainsKey($LeaseId)) {
        Send-CtlResponse $Req 404 (New-CtlError 'not_found' '未知的 leaseId' $false)
        return
    }
    $ok = Remove-CtlLease $LeaseId 'released' 'cancelled' '租约已由请求端释放'
    $o = [ordered]@{}
    $o.result = 'ok'
    $o.leaseId = $LeaseId
    $o.released = $true
    $o.snapshotId = [int]$script:CtlSnapshot
    Send-CtlResponse $Req 200 $o
}

function Invoke-CtlRequest($Req) {
    $method = ([string]$Req.Method).ToUpperInvariant()
    $path = Get-CtlPath ([string]$Req.Path)
    if ($path -eq '/control/v1/models') {
        if ($method -ne 'GET') { Send-CtlResponse $Req 405 (New-CtlError 'invalid_request' 'models 只支持 GET' $false); return }
        $kind = Get-CtlQueryValue ([string]$Req.Query) 'kind'
        if (-not $kind) { Send-CtlResponse $Req 400 (New-CtlError 'invalid_request' '缺少 kind' $false); return }
        Send-CtlResponse $Req 200 (Get-CtlModelsResponse $kind)
        return
    }
    if ($path -eq '/control/v1/slots') {
        if ($method -ne 'GET') { Send-CtlResponse $Req 405 (New-CtlError 'invalid_request' 'slots 只支持 GET' $false); return }
        Send-CtlResponse $Req 200 (Get-CtlSlotsSnapshot)
        return
    }
    if ($path -eq '/control/v1/load') {
        if ($method -ne 'POST') { Send-CtlResponse $Req 405 (New-CtlError 'invalid_request' 'load 只支持 POST' $false); return }
        Invoke-CtlLoadRequest $Req (Get-CtlBody $Req)
        return
    }
    if ($path -match '^/control/v1/loads/([^/]+)/cancel$') {
        if ($method -ne 'POST') { Send-CtlResponse $Req 405 (New-CtlError 'invalid_request' 'cancel 只支持 POST' $false); return }
        Invoke-CtlLoadCancel $Req $Matches[1]
        return
    }
    if ($path -match '^/control/v1/loads/([^/]+)$') {
        if ($method -ne 'GET') { Send-CtlResponse $Req 405 (New-CtlError 'invalid_request' 'loads 只支持 GET' $false); return }
        Invoke-CtlLoadsGet $Req $Matches[1] ([string]$Req.Query)
        return
    }
    if ($path -match '^/control/v1/leases/([^/]+)/heartbeat$') {
        if ($method -ne 'POST') { Send-CtlResponse $Req 405 (New-CtlError 'invalid_request' 'heartbeat 只支持 POST' $false); return }
        Invoke-CtlLeaseHeartbeat $Req $Matches[1] (Get-CtlBody $Req)
        return
    }
    if ($path -match '^/control/v1/leases/([^/]+)$') {
        if ($method -eq 'GET') {
            if (-not $script:CtlLeases.ContainsKey($Matches[1])) {
                Send-CtlResponse $Req 404 (New-CtlError 'not_found' '未知的 leaseId' $false)
                return
            }
            Send-CtlResponse $Req 200 (Get-CtlLeaseView $script:CtlLeases[$Matches[1]])
            return
        }
        if ($method -eq 'DELETE') { Invoke-CtlLeaseRelease $Req $Matches[1]; return }
        Send-CtlResponse $Req 405 (New-CtlError 'invalid_request' 'lease 只支持 GET/DELETE' $false)
        return
    }
    Send-CtlResponse $Req 404 (New-CtlError 'not_found' '未知的本机控制路径' $false)
}

function Test-CtlLlmSlotReady($Slot) {
    if (-not $Slot) { return $false }
    try {
        $port = [int](Get-SlotPortOf $Slot)
        if ($port -lt 1) { return $false }
        $hdr = @{}
        $key = [string]$Slot.ApiKey
        if (-not $key) { try { $key = [string](Get-SlotIni $Slot 'API密钥') } catch { } }
        if ($key) { $hdr['Authorization'] = 'Bearer ' + $key }
        if (Get-ApiJson ('http://127.0.0.1:' + [string]$port + '/props') $hdr 2) { return $true }
    } catch { }
    return $false
}

function Invoke-CtlLlmPendingPoll {
    if (-not $script:CtlLoads) { return }
    $now = Get-Date
    if ($script:CtlLlmPollAt -and (($now - $script:CtlLlmPollAt).TotalMilliseconds -lt 800)) { return }
    foreach ($rec in @($script:CtlLoads.Values)) {
        if (-not $rec) { continue }
        if ([string]$rec.Kind -ne 'llm') { continue }
        if (-not $rec.PSObject.Properties['PendingLlm'] -or -not [bool]$rec.PendingLlm) { continue }
        if (-not $rec.PSObject.Properties['StartReturned'] -or -not [bool]$rec.StartReturned) { continue }
        $script:CtlLlmPollAt = $now
        $slot = Get-CtlSlotByIndex ([int]$rec.Slot)
        if (-not $slot) { Set-CtlLlmPendingError $rec $null '槽位不存在'; continue }
        if (Test-CtlLlmSlotReady $slot) { Set-CtlLlmPendingReady $rec $slot; continue }
        if (-not (Test-SlotAlive $slot)) { Set-CtlLlmPendingError $rec $slot '引擎进程已退出'; continue }
    }
}

function Invoke-CtlStartQueued {
    if (-not $script:CtlStartQueue -or $script:CtlStartQueue.Count -le 0) { return }
    if ($script:IsBusy) { return }
    $item = $script:CtlStartQueue[0]
    $script:CtlStartQueue.RemoveAt(0)
    if (-not $item -or -not $item.Target -or -not $item.Rec) { return }
    $target = $item.Target; $rec = $item.Rec
    $script:CtlDraining = $false
    try {
        $startErr = ''
        try { $startErr = [string](Start-SlotQuick $target) } catch { $startErr = $_.Exception.Message }
        if ([string]$item.Kind -eq 'llm') {
            if ($startErr) {
                if ($startErr -match '仍在|正在.*加载|进程还活着' -and (Test-SlotAlive $target)) {
                    if ($rec.PSObject.Properties['StartReturned']) { $rec.StartReturned = $true } else { $rec | Add-Member -NotePropertyName StartReturned -NotePropertyValue $true -Force }
                    try { Write-StartLog ('LLM 控制面加载仍在进行：槽位 ' + [string]$rec.Slot + '；' + $startErr) } catch { }
                    return
                }
                Set-CtlLlmPendingError $rec $target $startErr
                return
            }
            Set-CtlLlmPendingReady $rec $target
        } else {
            if ($startErr) { Set-CtlAsrPendingError $rec $target $startErr; return }
            Set-CtlAsrPendingReady $rec $target
        }
    } catch {
        try {
            if ([string]$item.Kind -eq 'llm') { Set-CtlLlmPendingError $rec $target $_.Exception.Message }
            else { Set-CtlAsrPendingError $rec $target $_.Exception.Message }
        } catch { }
    } finally {
        $script:CtlDraining = $true
    }
}

function Invoke-CtlPump {
    if ($script:CtlDraining) { return }
    $script:CtlDraining = $true
    try {
        try { Invoke-CtlLeaseCleanup } catch { }
        if ($script:CtlServer) {
            $reqs = $script:CtlServer.Drain()
            foreach ($req in @($reqs)) {
                try { Invoke-CtlRequest $req }
                catch {
                    try { Write-StartLog ('本机控制请求异常：' + $_.Exception.Message) } catch { }
                    try { Send-CtlResponse $req 500 (New-CtlError 'internal_error' $_.Exception.Message $true) } catch { }
                }
            }
        }
        try { Invoke-CtlStartQueued } catch { }
        try { Invoke-CtlLlmPendingPoll } catch { }
        if ($script:CtlWaiters -and $script:CtlWaiters.Count -gt 0) {
            $remaining = New-Object System.Collections.ArrayList
            foreach ($w in @($script:CtlWaiters)) {
                if (-not $w) { continue }
                $rec = $null
                try { $rec = Get-CtlLoadRecordById ([string]$w.LoadId) } catch { }
                $done = $false
                if (-not $rec -or -not $rec.Response) { $done = $true }
                elseif ([string]$rec.Response.result -ne 'loading') { $done = $true }
                elseif ([DateTime]::UtcNow -ge [DateTime]$w.Deadline) { $done = $true }
                if ($done) {
                    if ($rec -and $rec.Response) { Send-CtlResponse $w.Request 200 $rec.Response }
                    else { Send-CtlResponse $w.Request 404 (New-CtlError 'not_found' 'loadId 状态不存在' $false) }
                } else { [void]$remaining.Add($w) }
            }
            $script:CtlWaiters = $remaining
        }
    } finally {
        $script:CtlDraining = $false
    }
}

function Set-CtlTokenFile([string]$Token) {
    $path = Join-Path $script:AppDir '运行状态.token'
    try {
        [IO.File]::WriteAllText($path, [string]$Token, (New-Object Text.UTF8Encoding($false)))
        try {
            $who = [Security.Principal.WindowsIdentity]::GetCurrent().Name
            if ($who) { & icacls.exe $path /inheritance:r /grant:r ($who + ':M') 2>$null | Out-Null }
        } catch { }
        return (Test-Path -LiteralPath $path)
    } catch { return $false }
}

function Remove-CtlTokenFile {
    $path = Join-Path $script:AppDir '运行状态.token'
    try { if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } } catch { }
}

function Start-CtlServer {
    if ($script:CtlServer) { return }
    $srv = $null
    try {
        $token = New-CtlToken
        $instanceId = New-CtlId 'li-'
        $srv = New-Object ModelLoaderControlServer($token)
        $port = $srv.Start()
        if (-not (Set-CtlTokenFile $token)) { throw '无法写入运行状态.token' }
        $script:CtlToken = $token
        $script:CtlPort = [int]$port
        $script:CtlLoaderInstanceId = [string]$instanceId
        $script:CtlServer = $srv
        try { Write-StartLog ('本机控制接口已启动：127.0.0.1:' + [string]$port) } catch { }
        try { Save-RuntimeState } catch { }
    } catch {
        try { if ($srv) { $srv.Stop() } } catch { }
        Remove-CtlTokenFile
        try { Write-StartLog ('本机控制接口启动失败：' + $_.Exception.Message) } catch { }
        $script:CtlServer = $null
        $script:CtlPort = 0
        $script:CtlToken = ''
        $script:CtlLoaderInstanceId = ''
    }
}

function Stop-CtlServer {
    try { if ($script:CtlTimer) { $script:CtlTimer.Stop(); $script:CtlTimer.Dispose(); $script:CtlTimer = $null } } catch { }
    try { if ($script:CtlServer) { $script:CtlServer.Stop(); $script:CtlServer = $null } } catch { }
    Remove-CtlTokenFile
    $script:CtlPort = 0
    $script:CtlToken = ''
    $script:CtlLoaderInstanceId = ''
}

function Send-CtlReply([string]$id, [int]$status, [string]$text, [string]$contentType = 'application/json; charset=utf-8') {
    $o = [pscustomobject]@{
        type = 'ctl-reply'
        id = [string]$id
        status = [int]$status
        contentType = [string]$contentType
        text = [string]$text
    }
    Post-RemoteMessage $o
}

function Get-CtlBridgeQuery([string]$Query) {
    if (-not $Query) { return '' }
    $keep = @()
    foreach ($pair in ([string]$Query -split '&')) {
        if (-not $pair) { continue }
        $k = $pair
        $eq = $pair.IndexOf('=')
        if ($eq -ge 0) { $k = $pair.Substring(0, $eq) }
        $kDec = $k
        try { $kDec = [Uri]::UnescapeDataString($k) } catch { }
        if ($kDec -ieq 'wait') { continue }
        $keep += $pair
    }
    return ($keep -join '&')
}

function Serve-CtlRequest([string]$id, [string]$route, [string]$method, [string]$body = '') {
    if ([string]::IsNullOrWhiteSpace($id) -or $id.Length -gt 64) {
        try { Send-CtlReply $id 403 ((New-CtlError 'invalid_request' '请求标识非法' $false) | ConvertTo-Json -Compress) } catch { }
        return
    }
    $r = [string]$route
    try { $r = [Uri]::UnescapeDataString($r) } catch { }
    if (-not $r -or $r -match '(?i)\.\.|\\|%2e|%5c') {
        Send-CtlReply $id 403 ((New-CtlError 'invalid_request' '非法控制面路径' $false) | ConvertTo-Json -Compress)
        return
    }
    if ($r -notmatch '^/control/v1/') {
        Send-CtlReply $id 403 ((New-CtlError 'invalid_request' '只允许访问 /control/v1/*' $false) | ConvertTo-Json -Compress)
        return
    }
    $m = ([string]$method).Trim().ToUpperInvariant()
    if ($m -notin @('GET', 'POST', 'DELETE')) {
        Send-CtlReply $id 405 ((New-CtlError 'invalid_request' '控制面桥仅支持 GET/POST/DELETE' $false) | ConvertTo-Json -Compress)
        return
    }
    $bodyText = [string]$body
    if ($bodyText.Length -gt 1048576) {
        Send-CtlReply $id 413 ((New-CtlError 'invalid_request' '请求体过大' $false) | ConvertTo-Json -Compress)
        return
    }
    $path = $r; $qs = ''
    $qi = $r.IndexOf('?')
    if ($qi -ge 0) { $path = $r.Substring(0, $qi); $qs = $r.Substring($qi + 1) }
    $qs = Get-CtlBridgeQuery $qs
    $req = $null
    try { $req = New-Object ModelLoaderControlRequest } catch { }
    if (-not $req) {
        Send-CtlReply $id 500 ((New-CtlError 'internal_error' '控制面请求对象创建失败' $true) | ConvertTo-Json -Compress)
        return
    }
    $req.Method = $m
    $req.Path = $path
    $req.Query = $qs
    $req.Body = $bodyText
    $oldDefer = $false
    try { $oldDefer = [bool]$script:CtlDeferStart } catch { }
    $script:CtlDeferStart = $true
    try {
        Invoke-CtlRequest $req
    } catch {
        try { Write-StartLog ('P2P 控制面请求异常：' + $_.Exception.Message) } catch { }
        $script:CtlDeferStart = $oldDefer
        Send-CtlReply $id 500 ((New-CtlError 'internal_error' $_.Exception.Message $true) | ConvertTo-Json -Compress)
        return
    }
    $script:CtlDeferStart = $oldDefer
    if ($req.HasResponse) {
        Send-CtlReply $id ([int]$req.ResponseStatus) ([string]$req.ResponseBody)
    } else {
        Send-CtlReply $id 500 ((New-CtlError 'internal_error' '控制面未返回响应' $true) | ConvertTo-Json -Compress)
    }
}

try {
    Start-CtlServer
    $script:CtlTimer = New-Object System.Windows.Forms.Timer
    $script:CtlTimer.Interval = 75
    $script:CtlTimer.add_Tick({ Invoke-CtlPump })
    $script:CtlTimer.Start()
} catch { }

# Run 用 try/finally 收尾：以前异常直接冒出去，托盘图标和单实例互斥体都不清理，
# 下次启动会以为「已经在托盘里运行」而被挡掉
try {
    [Windows.Forms.Application]::Run($form)
} finally {
    try { $script:ReallyExit = $true } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { Stop-BootPrewarm } catch { }  # 退出/异常收尾：停掉启动预热定时器与后台网络任务
    try { Stop-DshLoaderRegistrar } catch { }
    try { Stop-CtlServer } catch { }  # 退出时关闭仅回环的本机控制端口
    try { if ($script:WV) { $script:WV.Dispose() } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { if ($ni) { $ni.Visible = $false; $ni.Dispose() } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { if ($script:Mtx) { $script:Mtx.ReleaseMutex(); $script:Mtx.Dispose() } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # C-06：退出/异常兜底回收全部推理引擎进程树（llama/tts/sd + 各自 cmd），避免孤儿进程残留占端口/显存。
    try {
        foreach ($sl in @($script:Slots)) { try { [void](Stop-SlotEngine $sl) } catch {} }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # 真正退出消息循环时联动停止本地书库服务（serve.py + 每日更新进程树）；
    # 仅收进托盘时 Run 循环未退出，不会走到这里。统一收尾：停进程树→等端口释放→关作业句柄。
    try { Stop-LibraryOnExit } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    Write-StartLog '正常退出'
}

$ni.Visible = $false
$ni.Dispose()
if ($script:Mtx) { try { $script:Mtx.ReleaseMutex() } catch {}; $script:Mtx.Dispose() }

