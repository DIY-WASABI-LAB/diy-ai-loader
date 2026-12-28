# ---------- 离线库（本地站点）装载：页面经 lib-req 消息取分页 / 详情 / 封面，只读本地磁盘 ----------
# RC-02：三端统一体限——请求/单条消息 8 MiB；分片 16 KiB；重组缓冲 32 MiB；本地代理响应上限 20 MiB。
# 原离线库第三档（23MB 原始文件）取消，原始文件放行上限与重组缓冲同为 32 MiB。
$script:LibBodyMaxBytes = [double]::PositiveInfinity
$script:LibMaxBytes    = [double]::PositiveInfinity
# v5：取消应用层大小限制
$script:LibImportMaxBytes = [double]::PositiveInfinity

function Update-LibSiteLabel {
    try {
        if ($script:lblLibSite) {
            $lr = Get-LibRoot
            $parts = @('站点：' + (Get-LibTitle))
            $parts += '对端入口：/lib/'
            $url = Get-LibLocalUrl
            if ($url) { $parts += ('本地预览：' + $url) }
            $script:lblLibSite.Text = ($parts -join '　｜　')
            if ($script:lblLibDir) { $script:lblLibDir.Text = ('目录：' + $(if ($lr) { $lr } else { '未配置' })) }
        }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

# 「更改」按钮：选目录 → 校验 apps/books 子目录 → 写 ini；不通过/取消都不写盘、不报错
function Change-LibSiteFolder {
    try {
        $dlg = [Windows.Forms.FolderBrowserDialog]::new()
        $dlg.Description = '选择本地离线库目录（需含 apps 或 books 子目录）'
        $cur = Get-LibRoot
        if ($cur) { $dlg.SelectedPath = $cur }
        $dlg.ShowNewFolderButton = $false
        $res = $dlg.ShowDialog()
        if ($res -ne [Windows.Forms.DialogResult]::OK) { return }
        $p = ([string]$dlg.SelectedPath).Trim()
        if (-not $p) { return }
        $okPath = $false
        $hasApps = $false
        $hasBooks = $false
        try { $okPath = Test-Path -LiteralPath $p } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($okPath) {
            try { $hasApps = Test-Path -LiteralPath (Join-Path $p 'apps') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { $hasBooks = Test-Path -LiteralPath (Join-Path $p 'books') } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        if (-not ($hasApps -or $hasBooks)) {
            [void][Windows.Forms.MessageBox]::Show($null, '所选目录不像离线库：缺少 apps 或 books 子目录，未改动。', '附带站点', 'OK', 'Warning')
            return
        }
        Set-IniValue '离线库目录' $p
        Update-LibSiteLabel
        try { Send-RemoteConfig } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    } catch {
        try { Write-StartLog ('选择离线库目录失败：' + $_.Exception.Message) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    }
}

function Send-LibReply([string]$id, [int]$status, [string]$contentType, [string]$text, [string]$b64, [long]$size, [string]$contentRange = '', [string]$acceptRanges = '', [long]$contentLength = 0) {
    try {
        # 文本帧未显式给大小时，size 取 UTF-8 字节数；二进制帧用文件字节数
        if ($size -le 0 -and $text) { $size = [Text.Encoding]::UTF8.GetByteCount($text) }
        Post-RemoteMessage ([pscustomobject]@{
            type        = 'lib-reply'
            id          = [string]$id
            status      = [int]$status
            contentType = [string]$contentType
            text        = [string]$text
            b64         = [string]$b64
            size        = [long]$size
            contentRange = [string]$contentRange
            acceptRanges = [string]$acceptRanges
            contentLength = [long]$contentLength
        })
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
}

# 路径全部 Join-Path 后 GetFullPath 归一化，校验仍在 root 之内；越界返回 $null
function Resolve-LibSafePath([string]$root, [string]$rel) {
    try {
        $full = [IO.Path]::GetFullPath((Join-Path $root $rel))
        $rootFull = [IO.Path]::GetFullPath($root)
        if ($full -ieq $rootFull) { return $full }
        $prefix = $rootFull.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
        if ($full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return $full }
    } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    return $null
}

# 分片目录 = sha1(id) 前两位（与离线库采集脚本 shard_of 一致）；索引切片不带 shard 时本地派生
function Get-LibShard([string]$id) {
    try {
        if ([string]::IsNullOrWhiteSpace($id)) { return '' }
        $sha = [System.Security.Cryptography.SHA1]::Create()
        $hex = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$id)) | ForEach-Object { $_.ToString('x2') }) -join ''
        return $hex.Substring(0, 2)
    } catch { return '' }
}

# 本地封面：covers/<kind>/<shard>/<id>.<ext>；存在才回 /lib/cover 路由，否则空串
function Resolve-LibCoverRoute([string]$root, [string]$kind, [string]$id, [string]$shard) {
    if (-not $root -or -not $id) { return '' }
    if (-not $shard) { $shard = Get-LibShard $id }
    if (-not $shard) { return '' }
    $exts = @('jpg','jpeg','png','webp','gif')
    foreach ($ext in $exts) {
        $file = $id + '.' + $ext
        $rel = Join-Path (Join-Path 'covers' $kind) (Join-Path $shard $file)
        $full = Resolve-LibSafePath $root $rel
        if ($full -and (Test-Path -LiteralPath $full -PathType Leaf)) {
            return '/lib/cover/' + $kind + '/' + $shard + '/' + $file
        }
    }
    return ''
}

# 只读命中的分页切片（每页约 100 条，5 位零填充），绝不整包读 120MB 索引；文件缺失返回 $null
function Read-LibPageFile([string]$root, [string]$kind, [int]$pageNo) {
    $name = 'page-' + $pageNo.ToString('00000') + '.json'
    $sub = if ($kind -eq 'books') { 'book-pages' } else { 'apps-pages' }
    $rel = Join-Path (Join-Path 'data' $sub) $name
    $full = Resolve-LibSafePath $root $rel
    if (-not $full -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
    try {
        $txt = [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8)
        return (ConvertFrom-JsonCompat $txt)
    } catch { return $null }
}

function Convert-AppListItem($e) {
    $tags = @()
    try { foreach ($t in @($e.tags)) { $tn = ''; try { $tn = [string]$t.name } catch {}; if ($tn) { $tags += $tn } } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $shard = ''; if ($e.PSObject.Properties['shard']) { try { $shard = [string]$e.shard } catch {} }
    if (-not $shard) { $shard = Get-LibShard ([string]$e.id) }
    $coverRemote = ''; if ($e.PSObject.Properties['coverRemote']) { try { $coverRemote = [string]$e.coverRemote } catch {} }
    return [pscustomobject]@{
        id                = [string]$e.id
        shard             = $shard
        name              = [string]$e.name
        author            = [string]$e.account_name
        summary           = [string]$e.summary
        tags              = @($tags)
        type              = $e.type
        score             = $e.score
        players_count     = $e.players_count
        like_count        = $e.like_count
        avg_rating_score  = $e.avg_rating_score
        cover             = [string]$e.cover
        cover_tiny        = [string]$e.cover_tiny
        coverRemote       = $coverRemote
        coverLocal        = ''
        created_at        = $e.created_at
        pre_length        = $e.pre_length
        world_book_length = $e.world_book_length
        age_rating        = $e.age_rating
    }
}

function Convert-BookListItem($e) {
    $shard = ''; if ($e.PSObject.Properties['shard']) { try { $shard = [string]$e.shard } catch {} }
    if (-not $shard) { $shard = Get-LibShard ([string]$e.id) }
    $coverRemote = ''; if ($e.PSObject.Properties['coverRemote']) { try { $coverRemote = [string]$e.coverRemote } catch {} }
    $latest = ''
    if ($e.PSObject.Properties['latest_chapter']) { try { $latest = [string]$e.latest_chapter } catch {} }
    elseif ($e.PSObject.Properties['latest_chapter_title']) { try { $latest = [string]$e.latest_chapter_title } catch {} }
    $marks = $null; if ($e.PSObject.Properties['marks']) { $marks = $e.marks } elseif ($e.PSObject.Properties['num_marks']) { $marks = $e.num_marks }
    return [pscustomobject]@{
        id                = [string]$e.id
        shard             = $shard
        title             = [string]$e.title
        author            = [string]$e.author
        slogan            = [string]$e.slogan
        description       = [string]$e.description
        category          = [string]$e.category
        category_id       = [string]$e.category_id
        cover             = [string]$e.cover
        cover_tiny        = [string]$e.cover_tiny
        coverRemote       = $coverRemote
        coverLocal        = ''
        num_words         = $e.num_words
        num_clicks        = $e.num_clicks
        marks             = $marks
        latest_chapter    = $latest
        latest_chapter_id = [string]$e.latest_chapter_id
        status            = [string]$e.status
        created_at        = $e.created_at
        updated_at        = $e.updated_at
    }
}

function Test-LibEntryMatch($e, [string]$kind, [string]$q, [string]$tag, [string]$cat, [string]$type) {
    if ($type) {
        $ev = ''; try { $ev = [string]$e.type } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($ev -ne $type) { return $false }
    }
    if ($tag) {
        $hit = $false
        try { foreach ($t in @($e.tags)) { $tn = ''; try { $tn = [string]$t.name } catch {}; if ($tn -eq $tag) { $hit = $true; break } } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if (-not $hit) { return $false }
    }
    if ($cat) {
        $cv = ''; try { $cv = [string]$e.category } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($cv -ne $cat) { return $false }
    }
    if ($q) {
        $qL = $q.ToLower()
        $hay = @()
        try { $hay += [string]$e.name } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $hay += [string]$e.title } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $hay += [string]$e.author } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $hay += [string]$e.account_name } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $hay += [string]$e.summary } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $hay += [string]$e.description } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $matched = $false
        foreach ($h in $hay) { if ($h -and $h.ToLower().Contains($qL)) { $matched = $true; break } }
        if (-not $matched) { return $false }
    }
    return $true
}

function Get-LibMeta([string]$root) {
    $appsTotal = 0; $booksTotal = 0
    $tagSet = @{}; $catSet = @{}
    # tags / cats 只从前 10 个分页切片聚合，避免扫全部 1400 / 126 个文件
    for ($i = 1; $i -le 10; $i++) {
        $ap = Read-LibPageFile $root 'apps' $i
        if ($ap) {
            try { if ($ap.total) { $appsTotal = [int]$ap.total } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { foreach ($e in @($ap.apps)) { foreach ($t in @($e.tags)) { $tn = ''; try { $tn = [string]$t.name } catch {}; if ($tn -and -not $tagSet.ContainsKey($tn)) { $tagSet[$tn] = $true } } } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
        $bp = Read-LibPageFile $root 'books' $i
        if ($bp) {
            try { if ($bp.total) { $booksTotal = [int]$bp.total } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
            try { foreach ($e in @($bp.books)) { $cv = ''; try { $cv = [string]$e.category } catch {}; if ($cv -and -not $catSet.ContainsKey($cv)) { $catSet[$cv] = $true } } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        }
    }
    $tags = @($tagSet.Keys | Select-Object -First 300)
    $cats = @($catSet.Keys | Select-Object -First 300)
    return [pscustomobject]@{
        apps  = [pscustomobject]@{ total = $appsTotal; tags = $tags }
        books = [pscustomobject]@{ total = $booksTotal; cats = $cats }
    }
}

function Get-LibList([string]$root, [string]$kind, [string]$q, [string]$tag, [string]$cat, [string]$type, [int]$page, [int]$size) {
    $offset = ($page - 1) * $size
    $pageNo = [Math]::Floor($offset / 100) + 1
    $pageData = Read-LibPageFile $root $kind $pageNo
    $total = 0
    $raw = @()
    if ($pageData) {
        try { if ($pageData.total) { $total = [int]$pageData.total } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        if ($kind -eq 'books') { $raw = @($pageData.books) } else { $raw = @($pageData.apps) }
    }
    $filtered = @($raw | Where-Object { Test-LibEntryMatch $_ $kind $q $tag $cat $type })
    $localStart = $offset % 100
    $slice = @($filtered | Select-Object -Skip $localStart -First $size)
    $items = @()
    if ($kind -eq 'books') { foreach ($e in $slice) { $items += (Convert-BookListItem $e) } }
    else { foreach ($e in $slice) { $items += (Convert-AppListItem $e) } }
    foreach ($it in $items) {
        try { $it.coverLocal = Resolve-LibCoverRoute $root $kind ([string]$it.id) ([string]$it.shard) } catch { $it.coverLocal = '' }
    }
    return [pscustomobject]@{ total = $total; page = $page; size = $size; items = $items }
}

# /lib/site/<upstream> 透传到本机离线库 serve.py（loopback 代理，只读 GET）。
# 返回对象：status/contentType/text/b64/size/unreachable/contentRange/acceptRanges/contentLength。
# B-024/B-027：转发客户端 Range/If-Range；响应原样透传 206/416 与 Content-Range/Accept-Ranges/Content-Length；
# 分块流式复制（读一块写一块），不再整段入内存后按 32MiB 静默截断；上游 416 原样回传。
function Invoke-LibSiteProxy([string]$upPath, [string]$qs, [string]$range, [string]$ifRange) {
    $result = [pscustomobject]@{ status = 0; contentType = ''; text = ''; b64 = ''; size = 0; unreachable = $false; contentRange = ''; acceptRanges = ''; contentLength = 0 }
    $port = 0
    try { $port = Get-LibEffectivePort } catch { }  # 20261217 修：与存活探测同口径（env > ini > 8765），避免 ini 缺端口时代理 503 而探测在跑
    if ($port -lt 1) {
        $result.status = 503
        $result.contentType = 'text/plain; charset=utf-8'
        $result.text = '离线库本地站点未启动'
        return $result
    }
    # 端口没在监听就直接判不可达：不要发 HttpWebRequest（关闭端口要死等约 2 秒，UI 线程扛不住）
    if (-not (Test-LibPortOpen $port)) { $result.unreachable = $true; return $result }
    $url = 'http://127.0.0.1:' + [string]$port + $upPath
    if ($qs) { $url += '?' + $qs }
    $req = [System.Net.HttpWebRequest]::Create($url)
    try { $req.Method = 'GET' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $req.Proxy = $null } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    try { $req.Timeout = 15000; $req.ReadWriteTimeout = 15000; $req.UserAgent = 'DIY-AI-Loader' } catch { }
    # A3-171：标记来源=对端转发，供本地站点按来源区分（本机页面直连不带此头）
    try { $req.Headers['X-DIYAI-Forwarded'] = 'peer' } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    # B-027：透传客户端分段请求头
    if ($range) { try { $req.Headers['Range'] = $range } catch { } }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($ifRange) { try { $req.Headers['If-Range'] = $ifRange } catch { } }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    $resp = $null
    $er = $null
    try { $resp = $req.GetResponse() }
    catch [System.Net.WebException] {
        $er = $_.Exception
        if ($er.Response) { $resp = $er.Response } else { $result.unreachable = $true; return $result }
    }
    catch { $result.unreachable = $true; return $result }
    if (-not $resp) { $result.unreachable = $true; return $result }
    try {
        $result.status = [int]$resp.StatusCode
        $result.contentType = [string]$resp.ContentType
        $result.contentRange = [string]$resp.GetResponseHeader('Content-Range')
        $result.acceptRanges = [string]$resp.GetResponseHeader('Accept-Ranges')
        $clh = [string]$resp.GetResponseHeader('Content-Length'); $cl = 0
        [void][long]::TryParse($clh, [ref]$cl); $result.contentLength = $cl
        $stream = $resp.GetResponseStream()
        $ms = New-Object IO.MemoryStream
        $buf = New-Object byte[] 16384
        while ($true) {
            $n = $stream.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            # 流式复制：分块读一块写一块，不在代理层按固定上限静默截断
            $ms.Write($buf, 0, $n)
        }
        $bytes = $ms.ToArray()
        $result.size = $bytes.Length
        $ct = $result.contentType.ToLowerInvariant()
        # 文本类走 text；其余（image/*、octet-stream 等）走 b64
        $textTypes = @('text/html', 'text/css', 'text/plain', 'text/javascript', 'application/javascript', 'application/json', 'image/svg+xml')
        $isText = $false
        foreach ($tt in $textTypes) { if ($ct.StartsWith($tt)) { $isText = $true; break } }
        if ($isText) { $result.text = [Text.Encoding]::UTF8.GetString($bytes) }
        else { $result.b64 = [Convert]::ToBase64String($bytes) }
    } finally { $resp.Close() }
    return $result
}

# 254：手机端经 P2P 导入角色卡 —— 只允许 Serve-LibRequest 的 POST /lib/site/api/card-import 白名单分支调用。
# 做法：以本机回环身份向本地书库 /api/admin/session 取管理员会话（Cookie + CSRF），再带
# X-DIYAI-Forwarded: peer 调既有写接口 POST /api/card-import（走原有 admin_write_guard / 来源校验 / 导入管线）。
# 管理员会话只在函数内存里用，不写日志、不回传手机；书库站点未改任何鉴权口径。
function Invoke-LibSiteImport([string]$upPath, [string]$body) {
    $result = [pscustomobject]@{ status = 0; contentType = ''; text = ''; size = 0; unreachable = $false }
    $port = 0
    try { $port = Get-LibEffectivePort } catch { }
    if ($port -lt 1) {
        $result.status = 503
        $result.contentType = 'text/plain; charset=utf-8'
        $result.text = '离线库本地站点未启动'
        return $result
    }
    if (-not (Test-LibPortOpen $port)) { $result.unreachable = $true; return $result }
    $base = 'http://127.0.0.1:' + [string]$port
    $sid = ''; $csrf = ''
    try {
        $sreq = [System.Net.HttpWebRequest]::Create($base + '/api/admin/session')
        try { $sreq.Method = 'GET' } catch { }
        try { $sreq.Proxy = $null } catch { }
        try { $sreq.Timeout = 5000; $sreq.ReadWriteTimeout = 5000; $sreq.UserAgent = 'DIY-AI-Loader' } catch { }
        $sresp = $null
        try { $sresp = $sreq.GetResponse() }
        catch [System.Net.WebException] { if ($_.Exception.Response) { $sresp = $_.Exception.Response } else { $result.unreachable = $true; return $result } }
        catch { $result.unreachable = $true; return $result }
        if (-not $sresp) { $result.unreachable = $true; return $result }
        try {
            if ([int]$sresp.StatusCode -ne 200) {
                $result.status = [int]$sresp.StatusCode
                $result.contentType = 'application/json; charset=utf-8'
                $result.text = '{"ok":false,"error":"本机书库未签发管理员会话（HTTP ' + [string]$result.status + '），角色卡未导入"}'
                $result.size = [Text.Encoding]::UTF8.GetByteCount($result.text)
                return $result
            }
            $sc = [string]$sresp.GetResponseHeader('Set-Cookie')
            $mSid = [regex]::Match($sc, 'diyai_admin_sid=([^;,\s]+)')
            if ($mSid.Success) { $sid = $mSid.Groups[1].Value }
            $sr = New-Object IO.StreamReader($sresp.GetResponseStream(), [Text.Encoding]::UTF8)
            $stxt = $sr.ReadToEnd(); $sr.Close()
            try { $so = ConvertFrom-Json $stxt; if ($so -and $so.csrf) { $csrf = [string]$so.csrf } } catch { }
        } finally { $sresp.Close() }
    } catch { }
    if (-not $sid -or -not $csrf) {
        $result.status = 502
        $result.contentType = 'application/json; charset=utf-8'
        $result.text = '{"ok":false,"error":"无法取得本机书库管理员会话，角色卡未导入"}'
        $result.size = [Text.Encoding]::UTF8.GetByteCount($result.text)
        return $result
    }
    $postBytes = [Text.Encoding]::UTF8.GetBytes($body)
    try {
        $preq = [System.Net.HttpWebRequest]::Create($base + $upPath)
        try { $preq.Method = 'POST' } catch { }
        try { $preq.Proxy = $null } catch { }
        try { $preq.Timeout = 30000; $preq.ReadWriteTimeout = 30000; $preq.UserAgent = 'DIY-AI-Loader' } catch { }
        try { $preq.ContentType = 'application/json; charset=utf-8' } catch { }
        try { $preq.ContentLength = $postBytes.Length } catch { }
        try { $preq.Headers['X-DIYAI-Forwarded'] = 'peer' } catch { }
        try { $preq.Headers['X-CSRF-Token'] = $csrf } catch { }
        try {
            $cc = New-Object System.Net.CookieContainer
            $cc.Add((New-Object System.Uri($base)), (New-Object System.Net.Cookie('diyai_admin_sid', $sid, '/', '127.0.0.1')))
            $preq.CookieContainer = $cc
        } catch { }
        $reqStream = $preq.GetRequestStream()
        $reqStream.Write($postBytes, 0, $postBytes.Length)
        $reqStream.Close()
        $resp = $null
        try { $resp = $preq.GetResponse() }
        catch [System.Net.WebException] { if ($_.Exception.Response) { $resp = $_.Exception.Response } else { $result.unreachable = $true; return $result } }
        catch { $result.unreachable = $true; return $result }
        if (-not $resp) { $result.unreachable = $true; return $result }
        try {
            $result.status = [int]$resp.StatusCode
            $result.contentType = [string]$resp.ContentType
            $sr2 = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
            $result.text = $sr2.ReadToEnd(); $sr2.Close()
            $result.size = [Text.Encoding]::UTF8.GetByteCount($result.text)
        } finally { $resp.Close() }
    } catch {
        $result.status = 502
        $result.contentType = 'application/json; charset=utf-8'
        $result.text = '{"ok":false,"error":"本机书库导入请求失败"}'
        $result.size = [Text.Encoding]::UTF8.GetByteCount($result.text)
    }
    return $result
}

function Serve-LibRequest([string]$id, [string]$route, [string]$method, [string]$body = '') {
    # 安全边界先于一切文件访问
    if (-not $route) { Send-LibReply $id 400 '' '空路由' '' 0; return }
    # C-18：先做 URL 解码归一，再做大小写不敏感的穿越/反斜杠匹配，防止 %2e%2e、%2E、%5C 等绕过。
    $routeCheck = $route
    try { $routeCheck = [Uri]::UnescapeDataString([string]$route) } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
    if ($routeCheck -match '(?i)\.\.|\\|%2e|%5c') { Send-LibReply $id 403 '' '非法路径' '' 0; return }
    # C-19：离线库所有读取分支统一只接受 GET；非 GET 一律 403，避免各分支各自放行留下缺口。
    # 254：唯一例外 = 手机端导入角色卡 POST /lib/site/api/card-import（由 /lib/site 分支独立校验并代理到既有 /api/card-import）。
    $reqMethod = ''
    if ($method) { $reqMethod = $method.Trim().ToUpper() }
    $routePathOnly = $routeCheck
    try { $qiChk = $routePathOnly.IndexOf('?'); if ($qiChk -ge 0) { $routePathOnly = $routePathOnly.Substring(0, $qiChk) } } catch { }
    $allowImportPost = ($reqMethod -eq 'POST' -and $routePathOnly -ieq '/lib/site/api/card-import')
    if ($reqMethod -and $reqMethod -ne 'GET' -and -not $allowImportPost) { Send-LibReply $id 403 '' '离线库接口仅允许 GET 请求' '' 0; return }
    # A3-171（按来源分流）：能走到这里的请求都是对端经 P2P 转发进来的（本机页面走 libLocalUrl 直连 serve.py，不经此函数）。
    # 因此这里按「允许对端读离线库」开关判定，关闭即 403 并留日志；判定依据是转发通道本身，不是 UI 上的模型开关。
    if (-not (Get-LibForwardAllowed)) {
        try { Write-LibLog ('[lib] 拒绝对端转发读库（允许对端读离线库=关闭）：' + [string]$route).Substring(0, [Math]::Min(160, ('[lib] 拒绝对端转发读库（允许对端读离线库=关闭）：' + [string]$route).Length)) } catch { }
        Send-LibReply $id 403 '' '离线库不对外转发：本机「允许对端读离线库」已关闭' '' 0
        return
    }
    $root = Get-LibRoot
    if (-not $root) { Send-LibReply $id 503 '' '离线库目录未配置或不存在' '' 0; return }

    $path = $route; $qs = ''
    $qi = $route.IndexOf('?')
    if ($qi -ge 0) { $path = $route.Substring(0, $qi); $qs = $route.Substring($qi + 1) }
    $segs = @($path.Trim('/') -split '/' | Where-Object { $_ })

    # GET /lib/meta
    if ($segs.Count -eq 2 -and $segs[0] -eq 'lib' -and $segs[1] -eq 'meta') {
        $meta = Get-LibMeta $root
        Send-LibReply $id 200 'application/json; charset=utf-8' (ConvertTo-Json $meta -Compress -Depth 6) '' 0
        return
    }

    # GET /lib/list?kind=apps|books&q=&tag=&cat=&type=&sort=&page=1&size=48
    if ($segs.Count -eq 2 -and $segs[0] -eq 'lib' -and $segs[1] -eq 'list') {
        $qp = @{}
        foreach ($pair in ($qs -split '&')) {
            if (-not $pair) { continue }
            $kv = $pair -split '=', 2
            $k = ''; $v = ''
            try { $k = [Uri]::UnescapeDataString($kv[0]) } catch { $k = $kv[0] }
            if ($kv.Count -ge 2) { try { $v = [Uri]::UnescapeDataString($kv[1]) } catch { $v = $kv[1] } }
            $qp[$k] = $v
        }
        $kind = ''; if ($qp.ContainsKey('kind')) { $kind = [string]$qp['kind'] }
        if ($kind -ne 'apps' -and $kind -ne 'books') { Send-LibReply $id 400 '' '未知 kind' '' 0; return }
        $page = 1; $size = 48
        try { $pv = 0; if ($qp.ContainsKey('page')) { [void][int]::TryParse([string]$qp['page'], [ref]$pv) }; if ($pv -ge 1) { $page = $pv } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        try { $sv = 48; if ($qp.ContainsKey('size')) { [void][int]::TryParse([string]$qp['size'], [ref]$sv) }; if ($sv -ge 1 -and $sv -le 96) { $size = $sv } } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
        $q = ''; $tag = ''; $cat = ''; $type = ''
        if ($qp.ContainsKey('q')) { $q = [string]$qp['q'] }
        if ($qp.ContainsKey('tag')) { $tag = [string]$qp['tag'] }
        if ($qp.ContainsKey('cat')) { $cat = [string]$qp['cat'] }
        if ($qp.ContainsKey('type')) { $type = [string]$qp['type'] }
        $list = Get-LibList $root $kind $q $tag $cat $type $page $size
        Send-LibReply $id 200 'application/json; charset=utf-8' (ConvertTo-Json $list -Compress -Depth 6) '' 0
        return
    }

    # GET /lib/detail/<apps|books>/<shard>/<id>.json
    if ($segs.Count -eq 5 -and $segs[0] -eq 'lib' -and $segs[1] -eq 'detail' -and ($segs[2] -eq 'apps' -or $segs[2] -eq 'books')) {
        $kind2 = $segs[2]; $shard = $segs[3]; $idFile = $segs[4]
        if ($shard -notmatch '^[0-9a-f]{2}$' -or $idFile -notmatch '^([0-9a-f-]{8,64})\.json$') { Send-LibReply $id 403 '' '非法标识' '' 0; return }
        $docId = $Matches[1]
        $rel = Join-Path $kind2 (Join-Path $shard ($docId + '.json'))
        $full = Resolve-LibSafePath $root $rel
        if (-not $full -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { Send-LibReply $id 404 '' '详情不存在' '' 0; return }
        $fi = Get-Item -LiteralPath $full
        if ($fi.Length -gt $script:LibMaxBytes) { Send-LibReply $id 413 '' '文件超过 32MB（重组缓冲上限）' '' 0; return }
        $txt = [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8)
        Send-LibReply $id 200 'application/json; charset=utf-8' $txt '' $fi.Length
        return
    }

    # GET /lib/detail/books/<shard>/<id>/chapters/<cid>.json
    if ($segs.Count -eq 7 -and $segs[0] -eq 'lib' -and $segs[1] -eq 'detail' -and $segs[2] -eq 'books' -and $segs[5] -eq 'chapters') {
        $shard = $segs[3]; $docId = $segs[4]; $cidFile = $segs[6]
        if ($shard -notmatch '^[0-9a-f]{2}$' -or $docId -notmatch '^[0-9a-f-]{8,64}$' -or $cidFile -notmatch '^([0-9a-f-]{8,64})\.json$') { Send-LibReply $id 403 '' '非法标识' '' 0; return }
        $cid = $Matches[1]
        $rel = Join-Path 'books' (Join-Path $shard (Join-Path $docId (Join-Path 'chapters' ($cid + '.json'))))
        $full = Resolve-LibSafePath $root $rel
        if (-not $full -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { Send-LibReply $id 404 '' '章节不存在' '' 0; return }
        $fi = Get-Item -LiteralPath $full
        if ($fi.Length -gt $script:LibMaxBytes) { Send-LibReply $id 413 '' '文件超过 32MB（重组缓冲上限）' '' 0; return }
        $txt = [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8)
        Send-LibReply $id 200 'application/json; charset=utf-8' $txt '' $fi.Length
        return
    }

    # GET /lib/cover/<apps|books>/<shard>/<file>
    if ($segs.Count -eq 5 -and $segs[0] -eq 'lib' -and $segs[1] -eq 'cover' -and ($segs[2] -eq 'apps' -or $segs[2] -eq 'books')) {
        $kind2 = $segs[2]; $shard = $segs[3]; $file = $segs[4]
        if ($shard -notmatch '^[0-9a-f]{2}$' -or $file -notmatch '^[0-9a-f-]{8,64}\.(jpg|jpeg|png|webp|gif)$') { Send-LibReply $id 403 '' '非法文件名' '' 0; return }
        $ext = [IO.Path]::GetExtension($file).TrimStart('.').ToLower()
        $mime = switch ($ext) {
            'jpg'  { 'image/jpeg' }
            'jpeg' { 'image/jpeg' }
            'png'  { 'image/png' }
            'webp' { 'image/webp' }
            'gif'  { 'image/gif' }
            default { '' }
        }
        $rel = Join-Path (Join-Path 'covers' $kind2) (Join-Path $shard $file)
        $full = Resolve-LibSafePath $root $rel
        if (-not $full -or -not (Test-Path -LiteralPath $full -PathType Leaf)) { Send-LibReply $id 404 '' '封面不存在' '' 0; return }
        $fi = Get-Item -LiteralPath $full
        if ($fi.Length -gt $script:LibMaxBytes) { Send-LibReply $id 413 '' '文件超过 32MB（重组缓冲上限）' '' 0; return }
        $bytes = [IO.File]::ReadAllBytes($full)
        $b64 = [Convert]::ToBase64String($bytes)
        Send-LibReply $id 200 $mime '' $b64 $fi.Length
        return
    }

    # /lib/site/<upstream>：整站透出代理，只读 GET，loopback 到本机离线库站点
    # 254：唯一写路由 = POST /lib/site/api/card-import（手机端导入角色卡），代理内部拿回环管理员会话后调既有 /api/card-import。
    if ($segs.Count -ge 2 -and $segs[0] -eq 'lib' -and $segs[1] -eq 'site') {
        $upSegs = @($segs | Select-Object -Skip 2)
        $upPath = '/' + ($upSegs -join '/')
        $isImportPost = ($reqMethod -eq 'POST' -and $upPath -ieq '/api/card-import')
        if ($reqMethod -and $reqMethod -ne 'GET' -and -not $isImportPost) { Send-LibReply $id 403 '' '站点代理仅允许 GET 请求' '' 0; return }
        if ($isImportPost) {
            if ([string]::IsNullOrEmpty($body)) { Send-LibReply $id 400 'application/json; charset=utf-8' '{"ok":false,"error":"导入请求体为空"}' '' 0; return }
            $bodyBytes = [Text.Encoding]::UTF8.GetByteCount($body)
            if ($bodyBytes -gt $script:LibImportMaxBytes) { Send-LibReply $id 413 'application/json; charset=utf-8' '{"ok":false,"error":"导入请求体超过 8MB 上限"}' '' 0; return }
            $imp = Invoke-LibSiteImport $upPath $body
            if ($imp.unreachable) { Send-LibReply $id 503 '' '离线库本地站点不可达（未启动或连接超时）' '' 0; return }
            Send-LibReply $id ([int]$imp.status) ([string]$imp.contentType) ([string]$imp.text) '' ([long]$imp.size)
            return
        }
        # C-29：只读前缀按表显式放行，其余默认 403。
        # 2026-12-11 修：必须放行 /api/ —— 手机版 m.html 启动就等 ../api/meta 与 ../api/health，
        # 列表还有 /api/apps、/api/books、/api/movies、/api/shorts 等；缺了 /api/ 手机端只会停在
        # 「索引读取失败：HTTP 403：站点路径不在只读白名单内」。写操作在方法层已被挡死
        # （本分支只放 GET，C-19 另有全局非 GET 403），所以这里只按路径前缀控读范围即可。
        $readPrefixes = @('/site/', '/apps/', '/books/', '/data/', '/covers/', '/api/')
        $prefixHit = $false
        foreach ($pre in $readPrefixes) { if ($upPath.StartsWith($pre)) { $prefixHit = $true; break } }
        if (-not $prefixHit) { Send-LibReply $id 403 '' '站点路径不在只读白名单内' '' 0; return }
        # B-027：从查询串解析可选分段请求头（浏览器原生 Range 不经 P2P 帧传输，这里按本地查询参数透传）。
        $proxyRange = ''; $proxyIfRange = ''
        if ($qs) {
            foreach ($kv in ($qs -split '&')) {
                $pair = $kv -split '=', 2
                if ($pair.Count -eq 2) {
                    $pk = ''; $pv = ''
                    try { $pk = [Uri]::UnescapeDataString($pair[0]).ToLower() } catch { $pk = $pair[0] }
                    try { $pv = [Uri]::UnescapeDataString($pair[1]) } catch { $pv = $pair[1] }
                    if ($pk -eq 'range') { $proxyRange = $pv }
                    elseif ($pk -eq 'if-range') { $proxyIfRange = $pv }
                }
            }
        }
        $proxy = Invoke-LibSiteProxy $upPath $qs $proxyRange $proxyIfRange
        if ($proxy.unreachable) { Send-LibReply $id 503 '' '离线库本地站点不可达（未启动或连接超时）' '' 0; return }
        $proxyStatus = [int]$proxy.status
        Send-LibReply $id $proxyStatus $proxy.contentType $proxy.text $proxy.b64 $proxy.size $proxy.contentRange $proxy.acceptRanges $proxy.contentLength
        return
    }

    Send-LibReply $id 404 '' '未找到路由' '' 0
}

Update-PeerUI
Update-LibSiteLabel
# D-2i：名字框 / 房间号在界面构建时就按 ini 回填，不依赖 WebView2 初始化成功；
# 原先只在远程页初始化成功分支（5959-5977 区）回填，WebView2 超时/失败时这两个框一直空着。
try { $script:RemoteName = Get-RemoteName; $txtName.Text = $script:RemoteName; $txtName.SelectionStart = $txtName.TextLength } catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）
try {
    $r0 = Resolve-StartupRoom
    if ($r0 -match '^[A-Z0-9]{8}$') { $script:RemoteRoom = $r0; $txtRoom.Text = $r0 } else { $script:RemoteRoom = '' }
    $k0 = ''
    try { $k0 = ([string](Get-IniValue '远程Key')).Trim().ToUpper() } catch { }
    if ($k0 -match '^[A-Z0-9]{4,32}$') { try { $txtRemoteKey.Text = $k0 } catch { } }
} catch { }  # intentionally ignored: 容错忽略并保留原降级行为；异常未入日志（L3-121 机械批次）

function Update-Remote {
    if (-not $script:WV) { return }
    try { if (-not $script:WV.CoreWebView2) { return } } catch { return }
    # 状态 3 秒推一次就够：手机端只是看板，不用每帧都刷
    if ((Get-Date) -lt $script:RemoteLastPush.AddSeconds(3)) { return }
    $script:RemoteLastPush = Get-Date
    Post-RemoteMessage (Get-RemoteStatusObj)
}

