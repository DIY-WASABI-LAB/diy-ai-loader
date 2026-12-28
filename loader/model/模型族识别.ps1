# ---------- 模型族识别 / 扩散引擎参数适配（20261218） ----------
# 白名单枚举以 sd-server --help（commit 52491bd）为准；不在枚举内的值一律不进命令行。
$script:SdPredictionAllowed   = @('eps','v','edm_v','flow','flux_flow','flux3_flow','sefi_flow','minit2i_flow','sensenova_u1_flow','h3_av_flow','ming_image_flow')
$script:SdSamplerAllowed      = @('euler','euler_a','heun','dpm2','dpm++2s_a','dpm++2m','dpm++2mv2','ipndm','ipndm_v','lcm','ddim_trailing','tcd','res_multistep','res_2s','er_sde','euler_cfg_pp','euler_a_cfg_pp','euler_ge','dpm++2m_sde','dpm++2m_sde_bt','lms')
$script:SdSchedulerAllowed     = @('discrete','karras','exponential','ays','gits','sgm_uniform','simple','smoothstep','kl_optimal','lcm','bong_tangent','ltx2','logit_normal','flux2','flux','beta','llada_image')
$script:SdTypeAllowed          = @('f32','f16','q4_0','q4_1','q5_0','q5_1','q8_0','q2_K','q3_K','q4_K')
$script:SdVaeFormatAllowed    = @('auto','flux','sd3','flux2','wan')
# 额外扩散参数允许的前缀（键值对或裸标志）；UI 文本不直接拼命令行。
$script:SdExtraAllowedPrefixes = @(
    '--vae','--vae-format','--clip_l','--clip_g','--t5xxl','--llm','--control-net','--lora-model-dir',
    '--taesd','--clip-skip','--steps','--cfg-scale','--width','--height','--sampling-method','--scheduler',
    '--seed','--type','--backend','--offload-to-cpu','--max-vram','--rng','--flow-shift','--eta',
    '--strength','--control-strength','--extra-sample-args','--extra-tiling-args','--linear-scale','--attn-scale',
    '--clip-on-cpu','--vae-on-cpu','--embd-dir','--flash-attn','--sage-attn','--disable-prefetch','--eager-load',
    '--vae-tiling','--taesd-preview-only','--control-net-cpu'
)

function Get-SdProp([object]$o, [string]$n) {
    if ($null -ne $o -and $o.PSObject.Properties[$n]) { return [string]$o.$n }
    return ''
}
function Get-SdInt([object]$o, [string]$n, [int]$min, [int]$max, [int]$def) {
    $v = Get-SdProp $o $n; $iv = 0
    if ([int]::TryParse($v, [ref]$iv)) {
        if ($iv -lt $min) { $iv = $min }; if ($iv -gt $max) { $iv = $max }; return $iv
    }
    return $def
}
function Get-SdFloat([object]$o, [string]$n, [double]$min, [double]$max, [double]$def) {
    $v = Get-SdProp $o $n; $dv = 0.0
    if ([double]::TryParse($v, [ref]$dv)) {
        if ($dv -lt $min) { $dv = $min }; if ($dv -gt $max) { $dv = $max }; return $dv
    }
    return $def
}
function Get-SdEnum([object]$o, [string]$n, [string[]]$allowed, [string]$def) {
    $v = (Get-SdProp $o $n).Trim().ToLower()
    if ($allowed -contains $v) { return $v }
    return $def
}

# 解析 safetensors 头部：返回 @{ Meta=@{}; Keys=@() }；读不到/损坏返回 $null。
function Get-SafetensorsHeader([string]$path) {
    try {
        if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) { return $null }
        $fs = [IO.File]::OpenRead($path); $br = New-Object IO.BinaryReader($fs)
        try {
            $len = $br.ReadInt64()
            if ($len -le 0 -or $len -gt 67108864) { return $null }
            $buf = $br.ReadBytes([int]$len)
            $o = [Text.Encoding]::UTF8.GetString($buf) | ConvertFrom-Json
            $meta = @{}
            if ($o.'__metadata__') {
                foreach ($p in $o.'__metadata__'.PSObject.Properties) { $meta[$p.Name] = [string]$p.Value }
            }
            $keys = @($o.PSObject.Properties.Name | Where-Object { $_ -ne '__metadata__' })
            return @{ Meta = $meta; Keys = $keys }
        } finally { $br.Dispose(); $fs.Dispose() }
    } catch { return $null }
}

