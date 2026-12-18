# 文档自检：文档里写的命令必须是真的，样本代码必须和文件一致。
# CI 与本地都用它；跑法：pwsh tools/check-docs.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$fail = @()

# ---- 1. 文档里出现的 zig build <step> 必须真的存在 ----
$buildZig = Get-Content -Encoding UTF8 -LiteralPath (Join-Path $root 'build.zig') -Raw
$declared = [regex]::Matches($buildZig, 'b\.step\("([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
foreach ($d in @('README.md', 'README.zh-CN.md', 'QUICKSTART.md', 'QUICKSTART.zh-CN.md', 'AGENTS.md', 'AGENTS.zh-CN.md')) {
    $t = Get-Content -Encoding UTF8 -LiteralPath (Join-Path $root $d) -Raw
    foreach ($m in [regex]::Matches($t, 'zig build ([a-z][a-z0-9-]*)')) {
        $s = $m.Groups[1].Value
        if ($declared -notcontains $s) { $fail += "${d}: 提到 zig build $s，但 build.zig 里没有这个 step" }
    }
}

# ---- 2. QUICKSTART 里的最小程序必须就是 examples/hello/src/main.zig ----
function Norm([string]$s) {
    ($s -split "`r?`n" | Where-Object { $_.Trim() -ne '' -and -not $_.Trim().StartsWith('//') } |
        ForEach-Object { $_.TrimEnd() }) -join "`n"
}
$qs = Get-Content -Encoding UTF8 -LiteralPath (Join-Path $root 'QUICKSTART.md') -Raw
$m = [regex]::Match($qs, '(?s)```zig\r?\n(const std = .*?)```')
if (-not $m.Success) {
    $fail += 'QUICKSTART.md 里找不到那段落最小程序（```zig 开头、以 const std = 起）'
} else {
    $snip = Norm $m.Groups[1].Value
    $file = Norm (Get-Content -Encoding UTF8 -LiteralPath (Join-Path $root 'examples/hello/src/main.zig') -Raw)
    if ($snip -ne $file) { $fail += 'QUICKSTART.md 的最小程序和 examples/hello/src/main.zig 已经漂移' }
}

# ---- 3. 中英成对，结构一致 ----
foreach ($pair in @(@('README.md', 'README.zh-CN.md'), @('QUICKSTART.md', 'QUICKSTART.zh-CN.md'), @('AGENTS.md', 'AGENTS.zh-CN.md'))) {
    $zh = Join-Path $root $pair[1]
    if (-not (Test-Path -LiteralPath $zh)) { $fail += "$($pair[1]) 不存在"; continue }
    $ha = (Get-Content -Encoding UTF8 -LiteralPath (Join-Path $root $pair[0]) | Select-String '^#{1,3} ').Count
    $hb = (Get-Content -Encoding UTF8 -LiteralPath $zh | Select-String '^#{1,3} ').Count
    if ($ha -ne $hb) { $fail += "$($pair[0]) 有 $ha 个标题，$($pair[1]) 有 $hb 个，结构已经不一致" }
}

# ---- 4. 中英硬事实对照：命令与环境变量必须一一对上 ----
# 比"行数差几个百分点"有意义得多：中英表达长度天生不同，硬拉平行数只会逼人
# 往短的那边灌水、往长的那边删信息。但下面两类是可枚举的硬事实——
# 一边写了某个 zig build 步骤或某个 ZFLY_ 开关、另一边没有，就是真漏译。
function Get-Facts([string]$path) {
    $t = Get-Content -Encoding UTF8 -LiteralPath $path -Raw
    [pscustomobject]@{
        Steps = @([regex]::Matches($t, 'zig build ([a-z][a-z0-9-]*)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        Envs  = @([regex]::Matches($t, '\bZFLY_[A-Z0-9_]+\b') | ForEach-Object { $_.Value } | Sort-Object -Unique)
    }
}
foreach ($pair in @(@('README.md', 'README.zh-CN.md'), @('QUICKSTART.md', 'QUICKSTART.zh-CN.md'), @('AGENTS.md', 'AGENTS.zh-CN.md'))) {
    if (-not (Test-Path -LiteralPath (Join-Path $root $pair[1]))) { continue }  # 缺文件已由第 3 项报
    $a = Get-Facts (Join-Path $root $pair[0])
    $b = Get-Facts (Join-Path $root $pair[1])
    foreach ($k in @('Steps', 'Envs')) {
        $label = if ($k -eq 'Steps') { 'zig build 步骤' } else { '环境变量' }
        foreach ($x in @($a.$k | Where-Object { $b.$k -notcontains $_ })) {
            $fail += "$label $x：$($pair[0]) 有，$($pair[1]) 没有"
        }
        foreach ($x in @($b.$k | Where-Object { $a.$k -notcontains $_ })) {
            $fail += "$label $x：$($pair[1]) 有，$($pair[0]) 没有"
        }
    }
}

if ($fail.Count -gt 0) {
    $fail | ForEach-Object { Write-Host "::error::$_" }
    Write-Host "docs: $($fail.Count) 处不一致" -ForegroundColor Red
    exit 1
}
Write-Host "docs ok" -ForegroundColor Green
