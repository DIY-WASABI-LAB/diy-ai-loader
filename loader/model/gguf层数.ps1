# ---------- 读 gguf 层数（用于按百分比换算 -ngl） ----------
$script:GgufCache = @{}
function Get-GgufContextLength([string]$path) {
    # 从 gguf 元数据里读 <arch>.context_length；读不到返回 0，由调用方给保守默认。
    try {
        $fi = Get-Item -LiteralPath $path -ErrorAction Stop
        $key = 'ctx|' + $path + '|' + [string]$fi.Length + '|' + [string]$fi.LastWriteTimeUtc.Ticks
    } catch { $key = 'ctx|' + $path }
    if ($script:GgufCache.ContainsKey($key)) { return [int]$script:GgufCache[$key] }
    $res = 0
    try { $fs = [IO.File]::OpenRead($path) } catch { return 0 }
    $br = New-Object IO.BinaryReader($fs)
    try {
        if ([Text.Encoding]::ASCII.GetString($br.ReadBytes(4)) -ne 'GGUF') { return 0 }
        $null = $br.ReadUInt32(); $null = $br.ReadUInt64()
        $kvCount = [int]$br.ReadUInt64()
        for ($i = 0; $i -lt $kvCount; $i++) {
            $keyLen = $br.ReadUInt64()
            $k = [Text.Encoding]::UTF8.GetString($br.ReadBytes([int]$keyLen))
            $t = $br.ReadUInt32()
            $v = $null
            switch ($t) {
                0 { $v = $br.ReadByte() }
                1 { $v = $br.ReadSByte() }
                2 { $v = $br.ReadUInt16() }
                3 { $v = $br.ReadInt16() }
                4 { $v = $br.ReadUInt32() }
                5 { $v = $br.ReadInt32() }
                6 { $v = $br.ReadSingle() }
                7 { $v = $br.ReadBoolean() }
                8 { $n = $br.ReadUInt64(); $null = $br.ReadBytes([int]$n) }
                10 { $v = $br.ReadUInt64() }
                11 { $v = $br.ReadInt64() }
                12 { $v = $br.ReadDouble() }
                9 {
                    $et = $br.ReadUInt32(); $cnt = [int]$br.ReadUInt64()
                    if ($et -eq 8) { for ($j = 0; $j -lt $cnt; $j++) { $n = $br.ReadUInt64(); $null = $br.ReadBytes([int]$n) } }
                    else {
                        $size = switch ($et) { 0 {1} 1 {1} 2 {2} 3 {2} 4 {4} 5 {4} 6 {4} 7 {1} 10 {8} 11 {8} 12 {8} default {0} }
                        if ($size -gt 0) { $null = $br.ReadBytes($size * $cnt) }
                    }
                }
            }
            if ($k -like '*context_length') {
                $iv = 0
                [void][int64]::TryParse([string]$v, [ref]$iv)
                if ($iv -gt 0) { $res = [int][Math]::Min($iv, 2147483647) }
                break
            }
        }
    } catch { $res = 0 } finally { $br.Dispose(); $fs.Dispose() }
    $script:GgufCache[$key] = $res
    return $res
}

function Get-GgufBlockCount([string]$path) {
    # 同一文件只读一次头（原来每次刷新说明行都要重解析一遍 gguf 头部）
    try {
        $fi = Get-Item -LiteralPath $path -ErrorAction Stop
        $key = $path + '|' + [string]$fi.Length + '|' + [string]$fi.LastWriteTimeUtc.Ticks
    } catch { $key = $path }
    if ($script:GgufCache.ContainsKey($key)) { return [int]$script:GgufCache[$key] }
    $res = Get-GgufBlockCountRaw $path
    $script:GgufCache[$key] = $res
    return $res
}
function Get-GgufBlockCountRaw([string]$path) {
    try { $fs = [IO.File]::OpenRead($path) } catch { return -1 }
    $br = New-Object IO.BinaryReader($fs)
    try {
        if ([Text.Encoding]::ASCII.GetString($br.ReadBytes(4)) -ne 'GGUF') { return -1 }
        $null = $br.ReadUInt32(); $null = $br.ReadUInt64()
        $kvCount = $br.ReadUInt64()
        $found = -1
        for ($i = 0; $i -lt [int]$kvCount; $i++) {
            $keyLen = $br.ReadUInt64()
            $key = [Text.Encoding]::UTF8.GetString($br.ReadBytes([int]$keyLen))
            $type = $br.ReadUInt32()
            $v = $null
            switch ($type) {
                0 { $v = $br.ReadByte() }
                1 { $v = $br.ReadSByte() }
                2 { $v = $br.ReadUInt16() }
                3 { $v = $br.ReadInt16() }
                4 { $v = $br.ReadUInt32() }
                5 { $v = $br.ReadInt32() }
                6 { $v = $br.ReadSingle() }
                7 { $v = $br.ReadBoolean() }
                8 { $n = $br.ReadUInt64(); $null = $br.ReadBytes([int]$n) }
                10 { $v = $br.ReadUInt64() }
                11 { $v = $br.ReadInt64() }
                12 { $v = $br.ReadDouble() }
                9 {
                    $et = $br.ReadUInt32(); $cnt = [int]$br.ReadUInt64()
                    if ($et -eq 8) { for ($j = 0; $j -lt $cnt; $j++) { $n = $br.ReadUInt64(); $null = $br.ReadBytes([int]$n) } }
                    else {
                        $size = switch ($et) { 0 {1} 1 {1} 2 {2} 3 {2} 4 {4} 5 {4} 6 {4} 7 {1} 10 {8} 11 {8} 12 {8} default {0} }
                        if ($size -gt 0) { $null = $br.ReadBytes($size * $cnt) }
                    }
                }
            }
            if ($key -like '*block_count') { $found = [int]$v }
        }
        return $found
    } catch { return -1 } finally { $br.Dispose(); $fs.Dispose() }
}

