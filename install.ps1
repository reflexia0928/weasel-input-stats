param(
    [string]$TargetDir = "",
    [switch]$NonInteractive,
    [switch]$SkipDeploy
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

Write-Host "================================================" -ForegroundColor Cyan
Write-Host "      小狼毫 (Weasel) 输入统计插件 一键安装" -ForegroundColor Cyan
Write-Host "================================================" -ForegroundColor Cyan
Write-Host ""

# 1. 检测小狼毫用户目录
function Get-DefaultRimeDir {
    $reg = Get-ItemProperty -Path 'HKCU:\Software\Rime\Weasel' -ErrorAction SilentlyContinue
    if ($reg -and $reg.RimeUserDir -and (Test-Path $reg.RimeUserDir)) {
        return $reg.RimeUserDir
    }
    $fallback = Join-Path $env:APPDATA 'Rime'
    return $fallback
}

$rimeDir = if ($TargetDir) { $TargetDir } else { Get-DefaultRimeDir }
Write-Host "[1/4] 检测到小狼毫用户目录: $rimeDir" -ForegroundColor Green

if (-not $NonInteractive) {
    $inputDir = Read-Host "直接按回车确认，或输入自定义用户目录路径"
    if ($inputDir -and $inputDir.Trim() -ne "") {
        $rimeDir = $inputDir.Trim().Trim('"')
    }
}

if (-not (Test-Path $rimeDir)) {
    Write-Host "[错误] 未找到目录: $rimeDir" -ForegroundColor Red
    Write-Host "请先确认已安装小狼毫输入法，或在任务栏右键小狼毫图标 -> 用户文件夹 查看路径。" -ForegroundColor Yellow
    exit 1
}

# 2. 复制脚本与看板（保留已有数据）
Write-Host ""
Write-Host "[2/4] 正在复制统计脚本与可视化看板..." -ForegroundColor Green

$luaDir = Join-Path $rimeDir "lua"
$statsDir = Join-Path $rimeDir "stats"
New-Item -ItemType Directory -Force -Path $luaDir, $statsDir | Out-Null

Copy-Item -Path (Join-Path $ScriptRoot "lua\input_stats.lua") -Destination (Join-Path $luaDir "input_stats.lua") -Force
Copy-Item -Path (Join-Path $ScriptRoot "stats\dashboard.html") -Destination (Join-Path $statsDir "dashboard.html") -Force

$dstJs = Join-Path $statsDir "stats_data.js"
if (-not (Test-Path $dstJs)) {
    Copy-Item -Path (Join-Path $ScriptRoot "stats\stats_data.js") -Destination $dstJs -Force
    Write-Host "  - 已初始化数据文件: $dstJs"
} else {
    Write-Host "  - 检测到已有历史统计数据，已自动保留，未覆盖。" -ForegroundColor Yellow
}
Write-Host "  - 已更新: $luaDir\input_stats.lua"
Write-Host "  - 已更新: $statsDir\dashboard.html"

# 3. 识别用户已启用的输入方案
function Get-EnabledSchemas([string]$dir) {
    $found = [System.Collections.Generic.List[string]]::new()
    $candidates = @(
        (Join-Path $dir "default.custom.yaml"),
        (Join-Path $dir "default.yaml")
    )
    foreach ($file in $candidates) {
        if (-not (Test-Path $file)) { continue }
        $lines = Get-Content -Path $file -Encoding UTF8
        $inList = $false
        foreach ($line in $lines) {
            if ($line -match '^\s*#') { continue }
            if ($line -match '^\s*schema_list\s*:') {
                $inList = $true
                continue
            }
            if ($inList) {
                if ($line -match '^\s*-\s*\{?\s*schema\s*:\s*([A-Za-z0-9_\-]+)') {
                    $sid = $Matches[1].Trim()
                    if (-not $found.Contains($sid)) { $found.Add($sid) }
                } elseif ($line -match '^\s*[A-Za-z0-9_"/]+:' -and $line -notmatch '^\s*-') {
                    $inList = $false
                }
            }
        }
        if ($found.Count -gt 0) { break }
    }

    # 额外检查 user.yaml 中上次选中的方案
    $userYaml = Join-Path $dir "user.yaml"
    if ($found.Count -eq 0 -and (Test-Path $userYaml)) {
        $uText = Get-Content -Path $userYaml -Raw -Encoding UTF8
        if ($uText -match 'previously_selected_schema\s*:\s*([A-Za-z0-9_\-]+)') {
            $found.Add($Matches[1].Trim())
        }
    }
    return $found
}

Write-Host ""
Write-Host "[3/4] 正在检测当前启用的输入方案..." -ForegroundColor Green
$schemas = @(Get-EnabledSchemas $rimeDir)
$selectedSchemas = @()

if ($schemas.Count -eq 0) {
    Write-Host "  未能自动识别方案列表（常见方案如 rime_ice、rime_frost、luna_pinyin、double_pinyin_flypy）。" -ForegroundColor Yellow
    if (-not $NonInteractive) {
        $manual = Read-Host "请输入要接入的方案 ID（多个用逗号分隔，留空跳过手动配置）"
        if ($manual -and $manual.Trim() -ne "") {
            $selectedSchemas = $manual.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" }
        }
    }
} else {
    Write-Host "  检测到以下方案："
    for ($i = 0; $i -lt $schemas.Count; $i++) {
        Write-Host ("    [{0}] {1}" -f ($i + 1), $schemas[$i])
    }
    if ($NonInteractive) {
        $selectedSchemas = @($schemas)
    } else {
        $choice = Read-Host "输入序号接入指定方案，或直接按回车为以上全部方案接入"
        if (-not $choice -or $choice.Trim() -eq "" -or $choice.Trim().ToUpper() -eq "A") {
            $selectedSchemas = @($schemas)
        } else {
            $parts = $choice.Split(',')
            foreach ($p in $parts) {
                $idx = 0
                if ([int]::TryParse($p.Trim(), [ref]$idx) -and $idx -ge 1 -and $idx -le $schemas.Count) {
                    $selectedSchemas += $schemas[$idx - 1]
                } elseif ($p.Trim() -ne "") {
                    $selectedSchemas += $p.Trim()
                }
            }
        }
    }
}

function Patch-SchemaCustomYaml([string]$dir, [string]$schemaId) {
    $customPath = Join-Path $dir ("{0}.custom.yaml" -f $schemaId)
    $translatorEntry = "    - lua_translator@*input_stats"
    $recognizerLine  = '  "recognizer/patterns/input_stats": "^/(tj|stat|stats)[a-z]*$"'

    if (-not (Test-Path $customPath)) {
        $content = @(
            "# $schemaId.custom.yaml"
            "# 已接入小狼毫输入统计插件 (lua/input_stats.lua)"
            "patch:"
            '  "engine/translators/+":'
            $translatorEntry
            $recognizerLine
        ) -join "`r`n"
        [System.IO.File]::WriteAllText($customPath, $content + "`r`n", $Utf8NoBom)
        Write-Host "  [新建] $customPath" -ForegroundColor Cyan
        return
    }

    $raw = [System.IO.File]::ReadAllText($customPath, [System.Text.Encoding]::UTF8)
    $hasTranslator = ($raw -match 'lua_translator@\*?input_stats')
    $hasRecognizer = ($raw -match 'recognizer/patterns/input_stats')

    if ($hasTranslator -and $hasRecognizer) {
        Write-Host "  [跳过] $customPath 已包含 input_stats 配置" -ForegroundColor Yellow
        return
    }

    # 先自动备份原文件
    $bakPath = "{0}.bak.{1}" -f $customPath, (Get-Date -Format "yyyyMMdd_HHmmss")
    Copy-Item -Path $customPath -Destination $bakPath -Force
    Write-Host "  [备份] 原配置已备份至: $bakPath" -ForegroundColor DarkGray

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($l in ($raw -split "`r?`n")) { $lines.Add($l) }

    # 确保存在顶层 patch:
    $patchIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^patch\s*:') {
            $patchIdx = $i
            break
        }
    }

    if ($patchIdx -lt 0) {
        $lines.Add("")
        $lines.Add("patch:")
        $patchIdx = $lines.Count - 1
    }

    # 1) 注入 translator
    if (-not $hasTranslator) {
        $transKeyIdx = -1
        for ($i = $patchIdx + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^\s*"?engine/translators/\+"?\s*:') {
                $transKeyIdx = $i
                break
            }
        }
        if ($transKeyIdx -ge 0) {
            $lines.Insert($transKeyIdx + 1, $translatorEntry)
        } else {
            $lines.Insert($patchIdx + 1, $translatorEntry)
            $lines.Insert($patchIdx + 1, '  "engine/translators/+":')
        }
    }

    # 2) 注入 recognizer pattern
    if (-not $hasRecognizer) {
        # 重新定位 patchIdx（如果刚在顶部插过）
        $lines.Insert($patchIdx + 1, $recognizerLine)
    }

    $merged = ($lines -join "`r`n").TrimEnd() + "`r`n"
    [System.IO.File]::WriteAllText($customPath, $merged, $Utf8NoBom)
    Write-Host "  [已合并] $customPath" -ForegroundColor Cyan
}

foreach ($sid in $selectedSchemas) {
    Patch-SchemaCustomYaml $rimeDir $sid
}

# 4. 自动触发小狼毫重新部署
Write-Host ""
Write-Host "[4/4] 正在重新部署小狼毫..." -ForegroundColor Green

$deployed = $false
if (-not $SkipDeploy) {
    $lmPaths = @(
        'HKLM:\SOFTWARE\WOW6432Node\Rime\Weasel',
        'HKLM:\SOFTWARE\Rime\Weasel'
    )
    foreach ($p in $lmPaths) {
        $lm = Get-ItemProperty -Path $p -ErrorAction SilentlyContinue
        if ($lm -and $lm.WeaselRoot) {
            $deployer = Join-Path $lm.WeaselRoot "WeaselDeployer.exe"
            if (Test-Path $deployer) {
                Write-Host "  正在调用: $deployer /deploy"
                & $deployer /deploy
                $deployed = $true
                break
            }
        }
    }
}

if (-not $deployed) {
    Write-Host "  请右键任务栏小狼毫图标 -> 点击「重新部署」以使插件生效。" -ForegroundColor Yellow
}

$dashboardPath = Join-Path $statsDir "dashboard.html"
Write-Host ""
Write-Host "================================================" -ForegroundColor Green
Write-Host "  安装完成！常用快捷指令（中文状态下输入）：" -ForegroundColor Green
Write-Host "    /tj 或 /stat : 总览（今日/本周/本月/速率/总计）"
Write-Host "    /tjr         : 今日详情"
Write-Host "    /tjz         : 本周与近 7 天明细"
Write-Host "    /tjy         : 本月汇总"
Write-Host "    /tjs         : 速率与码长专项"
Write-Host "    /tjall       : 历史总计与打卡纪录"
Write-Host ""
Write-Host "  可视化看板位置:" -ForegroundColor Green
Write-Host "    $dashboardPath"
Write-Host "================================================" -ForegroundColor Green

if (-not $NonInteractive) {
    $open = Read-Host "是否现在用浏览器打开可视化看板？(Y/n)"
    if (-not $open -or $open.Trim() -eq "" -or $open.Trim().ToLower() -eq "y") {
        Start-Process $dashboardPath
    }
}
