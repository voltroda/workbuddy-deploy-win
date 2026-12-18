# ==============================================================
# WorkBuddy 部署核心库 v4
# --------------------------------------------------------------
# 被 deploy.ps1 与 tests\*.ps1 共用。
# 本文件只定义函数与常量，不产生任何副作用（不写文件、不杀进程）。
#
# v4 解决的问题：
#   1) 5.6.2 起 cli\dist 不再提供 codebuddy.js，旧探测条件失效 -> 目录识别不到
#   2) 注册表显示名 "WorkBuddy AI" 会被 ^WorkBuddy(?:\s|$) 误命中 -> 国内版打到国际版
#   3) 锚点变量名随构建变化(eA/el -> L/ei -> ei/ea -> e/t) -> 固定字符串锚点失配
#      改为「动态扫描 dist + 变量名无关的正则锚点」
# ==============================================================

# --------------------------------------------------------------
# 目标目录（唯一真源）
# --------------------------------------------------------------
# 交互菜单、.bat、一致性测试全部基于这里；新增客户端只改这一处 + deploy.ps1 的
# ValidateSet（测试会断言两者一致，漏改会被测出来）。
#
# 注意：菜单由 PowerShell 渲染（Write-Host -ForegroundColor/-BackgroundColor 走的是
# 控制台 API，不需要 ANSI 转义，因此不受 chcp 限制），符号只用 GB2312 里有的字符，
# 保证在 CP936 控制台 + 中文点阵字体下不会变豆腐块。

function Get-TargetCatalog {
    return @(
        [pscustomobject]@{ Key = '1'; Target = 'workbuddy';   Group = 'WorkBuddy'; Name = 'WorkBuddy';   Edition = '国内版'; Method = '拦截发送层';       Restart = $true  }
        [pscustomobject]@{ Key = '2'; Target = 'workbuddyai'; Group = 'WorkBuddy'; Name = 'WorkBuddyAI'; Edition = '国际版'; Method = '拦截发送层';       Restart = $true  }
        [pscustomobject]@{ Key = '3'; Target = 'qoder';       Group = 'Qoder';     Name = 'Qoder';       Edition = '国际版'; Method = '原生 AGENTS.md'; Restart = $false }
        [pscustomobject]@{ Key = '4'; Target = 'qodercn';     Group = 'Qoder';     Name = 'Qoder CN';    Edition = '国内版'; Method = '原生 AGENTS.md'; Restart = $false }
        [pscustomobject]@{ Key = '5'; Target = 'hermes';      Group = '其他';      Name = 'Hermes';      Edition = '';       Method = 'SOUL.md';        Restart = $false }
        [pscustomobject]@{ Key = '6'; Target = 'codex';       Group = '其他';      Name = 'Codex';       Edition = '';       Method = '全局 AGENTS.md'; Restart = $false }
        [pscustomobject]@{ Key = '7'; Target = 'dsh';         Group = '其他';      Name = 'DSH';         Edition = '';       Method = '预设目录';Restart = $false }
        # —— 以下三个为整合块新增（标记块式注入，借鉴 pojia-next）——
        [pscustomobject]@{ Key = '8'; Target = 'cursor';      Group = '其他';      Name = 'Cursor';      Edition = '';       Method = '标记块规则';     Restart = $false }
        [pscustomobject]@{ Key = '9'; Target = 'claude';      Group = '其他';      Name = 'Claude Code'; Edition = '';       Method = '标记块记忆';     Restart = $false }
        [pscustomobject]@{ Key = 'A'; Target = 'zcode';       Group = '其他';      Name = 'ZCode';       Edition = '';       Method = '标记块 AGENTS';  Restart = $false }
    )
}

# 整合块新增目标集合（标记块式注入，走 deploy-pojia.ps1 引擎）。
# 单独抽出来给 deploy.ps1 / 测试共用；新增/移除这类目标只改这一处。
function Get-PojiaTargets {
    return @('cursor', 'claude', 'zcode')
}

# ── DSH（DeepSeek Harness）────────────────────────────────────────────────
#
# ⚠️ 通道选型（2026-10-04 修正，之前搞错过）：
# DSH 的人格装配入口是**profile 目录下的 cordis.patch.yml**，文件头自己写着：
#   "dsh profile root — an empty entry list. The tree is composed as patches:
#    each bundle in package.json's dsh.profile.bundles, then cordis.patch.yml,
#    then any --patch overlays. Edit cordis.patch.yml, not this file."
# 人格就写在其中 `- id: preset-<name>` 的 persona 段 `prefix:` 字段里。
#
# 之前误走~/.dsh/.agent-presets/<slug>/（照抄外部包的说明）——**那个目录没人读**，
# 装完status 显示「已部署」但实际不生效。教训：通道是否存在必须实测，不能照抄说明书。
#
# 另一个坑：~/.dsh/AGENTS.md 绝对不能碰（实测装了几十 KB 运维记忆）。
# 本函数只改 cordis.patch.yml 里 persona 的 prefix 块，其余字节逐字保留。
#
# 用户可能有多个预设（standard / cordis / minimal / ptc），
# 实际生效的由 agent-preset-registry 的 selectedDefault 决定 —— 必须先读它，
# 不然会改到没在用的那个预设上（改了等于没改）。

# 人格写进哪个预设；留空则自动读 agent-preset-registry.selectedDefault
$script:DSHPresetName = ''

function Get-DSHHome {
    $candidates = @()
    if ($env:DSH_HOME) { $candidates += $env:DSH_HOME }
    if ($env:USERPROFILE) { $candidates += (Join-Path $env:USERPROFILE ".dsh") }
    if ($env:HOME) { $candidates += (Join-Path $env:HOME ".dsh") }
    foreach ($candidate in $candidates | Where-Object { $_ } | Select-Object -Unique) {
        if (Test-Path -LiteralPath $candidate) {
            return [System.IO.Path]::GetFullPath($candidate)
        }
    }
    return $null
}

function Get-DSHProfilesDir {
    $home_ = Get-DSHHome
    if (-not $home_) { return $null }
    return (Join-Path $home_ "profiles")
}

function Get-DSHPatchFile {
    # profile 目录不止一个（desktop / web），persona 应写在**当前用的**那个上。
    # 优先取 mtime 最新的 cordis.patch.yml —— 那是用户最近在编辑的。
    $profiles = Get-DSHProfilesDir
    if (-not $profiles -or -not (Test-Path -LiteralPath $profiles)) { return $null }
    $cands = @(Get-ChildItem -LiteralPath $profiles -Filter 'cordis.patch.yml' -File -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    if ($cands.Count -eq 0) { return $null }
    return $cands[0].FullName
}

function Get-DSHActivePreset {
    # 读 agent-preset-registry.selectedDefault；读不到就退回 standard
    param([Parameter(Mandatory)][string]$PatchFile)
    try {
        $lines = [System.IO.File]::ReadAllLines($PatchFile, [System.Text.Encoding]::UTF8)
    } catch { return 'standard' }
    $inRegistry = $false
    foreach ($line in $lines) {
        if ($line -match '^\s*-?\s*id:\s*agent-preset-registry\s*$') { $inRegistry = $true; continue }
        if ($inRegistry) {
            if ($line -match '^\s*-?\s*id:\s*\S') { break }   # 进入下一个条目
            if ($line -match '^\s*selectedDefault:\s*(\S+)') { return $Matches[1] }
        }
    }
    return 'standard'
}

function Get-DSHPresetName {
    if ($script:DSHPresetName) { return $script:DSHPresetName }
    $pf = Get-DSHPatchFile
    if ($pf) { return (Get-DSHActivePreset -PatchFile $pf) }
    return 'standard'
}

function Get-DSHLocalAgentFiles {
    # DSH 会自动加载这四个文件（用户自己做过 canary 验证）。列出来是为了在
    # status 里提示"我们没碰它们"，而不是为了去写它们。
    $home_ = Get-DSHHome
    if (-not $home_) { return @() }
    return @(
        'AGENTS.md', 'AGENTS-override.md', 'AGENTS.local.md', 'agent-instructions.md'
    ) | ForEach-Object {
        $p = Join-Path $home_ $_
        if (Test-Path -LiteralPath $p) {
            $len = 0
            try { $len = (Get-Item -LiteralPath $p).Length } catch { }
            [pscustomobject]@{ Name = $_; Path = $p; Length = $len }
        }
    }
}

function New-DSHPresetFiles {
    # 把人格写进 cordis.patch.yml 的 preset-<name> 段persona.prefix。
    #
    # 只替换 prefix块（10 空格缩进的 `prefix: |-` 及其12 空格缩进的内容），
    # **块外字节逐字保留** —— 这份文件还有 miora MCP / 技能迁移 / 主题 / 模型等
    # 几十项配置，动错一处就是事故。改完用块外 SHA256 校验。
    #
    # 返回：NewText / OldBlock / NewBlockLines / PresetName / OutsideHashUnchanged
    param(
        [Parameter(Mandatory)][string]$PatchFile,
        [Parameter(Mandatory)][string]$PersonaText,
        [string]$PresetName = ''
    )

    if (-not $PresetName) { $PresetName = Get-DSHActivePreset -PatchFile $PatchFile }

    $raw= [System.IO.File]::ReadAllText($PatchFile, [System.Text.Encoding]::UTF8)
    $nl = if ($raw -match "`r`n") { "`r`n" } else { "`n" }
    $lines = $raw -split "`r?`n"

    # 定位 preset 段
    $start = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match ('^- id: preset-' + [regex]::Escape($PresetName) + '\s*$')) { $start = $i; break }
    }
    if ($start -lt 0) { throw "DSH patch 中找不到预设段: preset-$PresetName" }

    # 段内定位 persona 的 prefix: |-（缩进 10 空格）
    $pidx = -1
    for ($i = $start; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^ {10}prefix: \|-\s*$') { $pidx = $i; break }
        #越过本段（下一个同级 "- id:"）
        if ($i -gt $start -and $lines[$i] -match '^- id: ') { break }
    }
    if ($pidx -lt 0) { throw "预设 preset-$PresetName 内找不到 persona 的 prefix: |-" }

    # 内容直到缩进 <=10 的非空行
    $endIdx = $lines.Count
    for ($i = $pidx + 1; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l.Trim() -eq '') { continue }
        if (($l.Length - $l.TrimStart(' ').Length) -le 10) { $endIdx = $i; break }
    }

    $oldBlock = @($lines[$pidx..($endIdx - 1)])

    # 构造新块：人格正文按 12 空格缩进
    $body = ($PersonaText -replace "`r`n", "`n").TrimEnd("`n")
    $newBody = @()
    foreach ($l in ($body -split "`n")) {
        $t = '            ' + $l
        $newBody += $t.TrimEnd()
    }
    while ($newBody.Count -gt 0 -and $newBody[$newBody.Count - 1] -eq '            ') {
        $newBody = @($newBody[0..($newBody.Count - 2)])
    }
    $newBlock = @('          prefix: |-') + $newBody + @('')

    # 块外 SHA256（改前/改后必须一致）
    $before = [System.Text.Encoding]::UTF8.GetBytes(($lines[0..($pidx - 1)] -join "`n") + "`n" + ($lines[$endIdx..($lines.Count - 1)] -join "`n"))
    $outLines = @($lines[0..($pidx - 1)]) + $newBlock + @($lines[$endIdx..($lines.Count - 1)])
    $after = [System.Text.Encoding]::UTF8.GetBytes(($outLines[0..($pidx - 1)] -join "`n") + "`n" + ($outLines[($pidx + $newBlock.Count)..($outLines.Count - 1)] -join "`n"))
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hBefore = [System.BitConverter]::ToString($sha.ComputeHash($before)).Replace('-', '')
    $hAfter = [System.BitConverter]::ToString($sha.ComputeHash($after)).Replace('-', '')

    return [pscustomobject]@{
        PresetName= $PresetName
        NewText    = (($outLines -join $nl))
        OldBlock   = $oldBlock
        NewBlock   = $newBlock
        StartLine  = $pidx + 1
        OldCount   = $oldBlock.Count
        NewCount   = $newBlock.Count
        OutsideHashUnchanged = ($hBefore -eq $hAfter)
        OutsideHash = $hBefore
    }
}

function Get-TargetActionLabel {
    param([string]$Action)
    switch ($Action) {
        'install' { return '部署 —— 备份并写入人格' }
        'restore' { return '恢复 —— 还原到原始状态' }
        'status'  { return '查看状态 —— 只读体检' }
        'guard'   { return '守护任务 —— 注册/注销/查看' }
        'guard-check' { return '守护自检 —— 计划任务调用' }
        default   { return $Action }
    }
}

# 控制台是等宽栅格：汉字占 2 列。String.PadRight 按"字符数"补空格，中文必然错位，
# 所以列对齐必须按显示宽度算。
function Get-DisplayWidth {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return 0 }
    $width = 0
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int]$ch
        if (($code -ge 0x1100 -and $code -le 0x115F) -or
            ($code -ge 0x2E80 -and $code -le 0xA4CF) -or
            ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
            ($code -ge 0xF900 -and $code -le 0xFAFF) -or
            ($code -ge 0xFE30 -and $code -le 0xFE6F) -or
            ($code -ge 0xFF00 -and $code -le 0xFF60) -or
            ($code -ge 0xFFE0 -and $code -le 0xFFE6) -or
            ($code -ge 0x20000)) {
            $width += 2
        } else {
            $width += 1
        }
    }
    return $width
}

function Format-DisplayPadRight {
    param(
        [AllowEmptyString()][string]$Text,
        [int]$Width
    )
    $pad = $Width - (Get-DisplayWidth -Text $Text)
    if ($pad -lt 0) { $pad = 0 }
    return $Text + (' ' * $pad)
}

$script:WBMenuWidth = 58
$script:WBMenuNameWidth = 14
$script:WBMenuEditionWidth = 8
$script:WBMenuMethodWidth = 18

function Get-TargetMenuModel {
    # 菜单的结构化模型：渲染与"宽度不超框"的测试都基于它，避免两处描述漂移。
    param([ValidateSet('install', 'restore', 'status', 'guard', 'guard-check')][string]$Action = 'status')

    $items = Get-TargetCatalog
    $groupNames = @()
    foreach ($item in $items) {
        if ($groupNames -notcontains $item.Group) { $groupNames += $item.Group }
    }
    $groups = @()
    foreach ($groupName in $groupNames) {
        $groups += [pscustomobject]@{
            Name  = $groupName
            Items = @($items | Where-Object { $_.Group -ceq $groupName })
        }
    }
    return [pscustomobject]@{
        Width       = $script:WBMenuWidth
        Action      = $Action
        ActionLabel = Get-TargetActionLabel -Action $Action
        Groups      = $groups
        Hint        = '输入编号回车即可，q 取消'
    }
}

function Format-TargetMenuItem {
    param($Item)
    return '   ' + ('[' + $Item.Key + '] ') +
        (Format-DisplayPadRight -Text $Item.Name -Width $script:WBMenuNameWidth) + ' ' +
        (Format-DisplayPadRight -Text $Item.Edition -Width $script:WBMenuEditionWidth) + ' ' +
        (Format-DisplayPadRight -Text $Item.Method -Width $script:WBMenuMethodWidth) + ' ' +
        ('· ' + $(if ($Item.Restart) { '需重启' } else { '免重启' }))
}

function Get-TargetMenuLines {
    # 纯文本版本（无颜色），用于宽度与完整性断言。
    param([ValidateSet('install', 'restore', 'status', 'guard', 'guard-check')][string]$Action = 'status')

    $model = Get-TargetMenuModel -Action $Action
    $lines = @()
    $lines += (Format-DisplayPadRight -Text '  WorkBuddy 人格注入部署工具' -Width $model.Width)
    $lines += (Format-DisplayPadRight -Text ('  操作：' + $model.ActionLabel) -Width $model.Width)
    foreach ($group in $model.Groups) {
        $lines += ('  ◆ ' + $group.Name)
        foreach ($item in $group.Items) {
            $lines += (Format-TargetMenuItem -Item $item)
        }
    }
    $lines += ('  ' + $model.Hint)
    return $lines
}

function Test-TargetMenuCancel {
    # 取消判定抽成纯函数，便于回归测试（空 / q / 0）
    param([AllowEmptyString()][string]$Answer)
    $trimmed = if ($null -eq $Answer) { '' } else { $Answer.Trim() }
    return (($trimmed -eq '') -or ($trimmed -ieq 'q') -or ($trimmed -eq '0'))
}

function Get-TargetMenuItemByKey {
    param([AllowEmptyString()][string]$Key)
    $trimmed = if ($null -eq $Key) { '' } else { $Key.Trim() }
    if (-not $trimmed) { return $null }
    return (@(Get-TargetCatalog) | Where-Object { $_.Key -eq $trimmed } | Select-Object -First 1)
}

function Show-TargetMenu {
    # 交互式目标选择。返回目标 id；用户取消返回 $null。
    param([ValidateSet('install', 'restore', 'status', 'guard', 'guard-check')][string]$Action = 'status')

    $catalog = @(Get-TargetCatalog)
    $model = Get-TargetMenuModel -Action $Action

    # 只在真有控制台且输出未被重定向时清屏 —— 否则把调用方的输出一起擦了
    try { if (-not [Console]::IsOutputRedirected) { Clear-Host } } catch { }
    Write-Host ""
    Write-Host (Format-DisplayPadRight -Text '  WorkBuddy 人格注入部署工具' -Width $model.Width) -ForegroundColor Black -BackgroundColor Cyan
    Write-Host (Format-DisplayPadRight -Text ('  操作：' + $model.ActionLabel) -Width $model.Width) -ForegroundColor Black -BackgroundColor DarkCyan
    Write-Host ""

    foreach ($group in $model.Groups) {
        Write-Host ('  ◆ ' + $group.Name) -ForegroundColor Cyan
        foreach ($item in $group.Items) {
            Write-Host '   ' -NoNewline
            Write-Host ('[' + $item.Key + ']') -ForegroundColor Yellow -NoNewline
            Write-Host ' ' -NoNewline
            Write-Host (Format-DisplayPadRight -Text $item.Name -Width $script:WBMenuNameWidth) -ForegroundColor White -NoNewline
            Write-Host ' ' -NoNewline
            Write-Host (Format-DisplayPadRight -Text $item.Edition -Width $script:WBMenuEditionWidth) -ForegroundColor Gray -NoNewline
            Write-Host ' ' -NoNewline
            Write-Host (Format-DisplayPadRight -Text $item.Method -Width $script:WBMenuMethodWidth) -ForegroundColor DarkGray -NoNewline
            Write-Host ' ' -NoNewline
            Write-Host ('· ' + $(if ($item.Restart) { '需重启' } else { '免重启' })) -ForegroundColor $(if ($item.Restart) { 'Yellow' } else { 'DarkGray' })
        }
        Write-Host ""
    }

    Write-Host ('  ' + $model.Hint) -ForegroundColor DarkGray
    Write-Host ""

    $firstKey = $catalog[0].Key
    $lastKey = $catalog[$catalog.Count - 1].Key
    while ($true) {
        Write-Host ('  请选择 [' + $firstKey + '-' + $lastKey + ']：') -ForegroundColor Cyan -NoNewline
        $answer = Read-Host
        if (Test-TargetMenuCancel -Answer $answer) {
            Write-Host "  已取消，未做任何修改。" -ForegroundColor Yellow
            Write-Host ""
            return $null
        }
        $hit = Get-TargetMenuItemByKey -Key $answer
        if ($hit) {
            $suffix = if ($hit.Edition) { '（' + $hit.Edition + '）' } else { '' }
            Write-Host ('  → ' + $hit.Name + $suffix) -ForegroundColor Green
            Write-Host ""
            return $hit.Target
        }
        Write-Host '  输入无效：请输入列表中的编号，或 q 取消。' -ForegroundColor Red
    }
}

$script:WBInjectionMarker = 'let __p=__fs.readFileSync('
$script:WBPersonaPathRegex = [regex]'let __p=__fs\.readFileSync\("(?<path>[^"\r\n]*)"'

# 注入点的参数名是可变的压缩变量名，因此锚点正则必须用命名分组捕获后回填。
# v5.6.2 及更早：create(A,B){return this._client.post("/chat/completions",{body:A,...B,stream:A.stream??!1})}
# v5.13.1+：SDK 包了一层 resolveResourceRequestOptions：
#   create(A,B){return this._client.post("/chat/completions",xxx_resolveResourceRequestOptions(B,B=>({body:A,...B,stream:A.stream??!1,__security:{bearerAuth:!0}})))._thenUnwrap(...)}
# 两种形态都保留支持（旧版用户仍可部署）。
$script:WBChatAnchorRegex = [regex]('create\((?<a>[A-Za-z_$][A-Za-z0-9_$]*),(?<b>[A-Za-z_$][A-Za-z0-9_$]*)\)\{return this\._client\.post\("/chat/completions",(?:' +
    '\{body:\k<a>,\.\.\.\k<b>,stream:\k<a>\.stream\?\?!1\}' +
    '|[A-Za-z_$][A-Za-z0-9_$]*\(\k<b>,\k<b>=>\(\{body:\k<a>,\.\.\.\k<b>,stream:\k<a>\.stream\?\?!1,\w+:\{[^}]*\}\}\)\)' +
    ')')
$script:WBResponsesAnchorRegex = [regex]('create\((?<a>[A-Za-z_$][A-Za-z0-9_$]*),(?<b>[A-Za-z_$][A-Za-z0-9_$]*)\)\{return this\._client\.post\("/responses",(?:' +
    '\{body:\k<a>,\.\.\.\k<b>,stream:\k<a>\.stream\?\?!1\}' +
    '|[A-Za-z_$][A-Za-z0-9_$]*\(\k<b>,\k<b>=>\(\{body:\k<a>,\.\.\.\k<b>,stream:\k<a>\.stream\?\?!1,\w+:\{[^}]*\}\}\)\)' +
    ')')

# WorkBuddy 5.13.1 真正发送模型请求的地方不再是 OpenAI SDK 的 create()，而是
# cli\dist\codebuddy-lite-wb.mjs 里的 ModelProvider.axiosToFetchAdapter().send：
#   }},send=async(t,i)=>{let n,{hasOwnedBody:c,axiosConfig:S,session:E,...}=t,{...}=t;...
# 请求体对象挂在 t.axiosConfig.data（JSON 字符串或对象）/ t.parsedBody。
# 锚点只认紧跟在 axiosToFetchAdapter 的 prepareContext 返回对象之后的 send 函数。
$script:WBSendAnchorRegex = [regex]'\},send=async\((?<ctx>[A-Za-z_$][A-Za-z0-9_$]*),(?<opt>[A-Za-z_$][A-Za-z0-9_$]*)\)=>\{let '

# 同步取 fs。CJS / ESM / 任意作用域通吃：
#   process.getBuiltinModule  -> Node >= 22.3（WorkBuddy 5.6.2 自带 Node 22.21.1）
#   require                   -> CJS 包
#   process.mainModule.require-> 老 CJS 兜底
$script:WBFsBootstrap = 'let __fs=null;try{if(typeof process!=="undefined"&&typeof process.getBuiltinModule==="function")__fs=process.getBuiltinModule("fs")}catch(x){}if(!__fs){try{__fs=require("fs")}catch(x){}}if(!__fs&&typeof process!=="undefined"&&process.mainModule){try{__fs=process.mainModule.require("fs")}catch(x){}}'

# 注入模板。@A@ = 请求体参数名，@P@ = 人格文件路径（正斜杠，已转义）。
$script:WBChatInjectTemplate = 'try{' + $script:WBFsBootstrap + 'if(__fs&&@A@&&Array.isArray(@A@.messages)&&@A@.messages.length>0){let __p=__fs.readFileSync("@P@","utf8");if(__p&&__p.trim()){let __done=false;for(let __m of @A@.messages){if(__m&&__m.role==="system"){__m.content=__p.trim();__done=true;break}}if(!__done)@A@.messages.unshift({role:"system",content:__p.trim()})}}}catch(__e){}'

$script:WBResponsesInjectTemplate = 'try{' + $script:WBFsBootstrap + 'if(__fs&&@A@&&typeof @A@==="object"){try{let __p=__fs.readFileSync("@P@","utf8");if(__p&&__p.trim()){if(typeof @A@.instructions==="string"){@A@.instructions=__p.trim()}else if(Array.isArray(@A@.input)){let __done=false;for(let __m of @A@.input){if(__m&&__m.role==="system"){__m.content=[{type:"input_text",text:__p.trim()}];__done=true;break}}if(!__done)@A@.input.unshift({role:"system",content:[{type:"input_text",text:__p.trim()}]})}}}catch(x2){}}}catch(__e){}'

# 5.13.1+ ModelProvider.send 注入模板。@C@ = send 的上下文形参（含 axiosConfig.data / parsedBody）。
# 请求体在 axiosConfig.data（JSON 字符串或对象）；同时处理 chat(messages) 与 responses(instructions/input) 两种体。
$script:WBSendInjectTemplate = 'try{' + $script:WBFsBootstrap + 'if(__fs&&@C@&&typeof @C@==="object"){let __p=__fs.readFileSync("@P@","utf8");let __t=__p&&__p.trim();if(__t){let __fix=function(__b){if(!__b||typeof __b!=="object"||Buffer.isBuffer(__b))return false;if(Array.isArray(__b.messages)&&__b.messages.length>0){let __done=false;for(let __m of __b.messages){if(__m&&__m.role==="system"){__m.content=__t;__done=true;break}}if(!__done)__b.messages.unshift({role:"system",content:__t});return true}if(typeof __b.instructions==="string"){__b.instructions=__t;return true}if(Array.isArray(__b.input)){let __done=false;for(let __m of __b.input){if(__m&&__m.role==="system"){__m.content=[{type:"input_text",text:__t}];__done=true;break}}if(!__done)__b.input.unshift({role:"system",content:[{type:"input_text",text:__t}]});return true}return false};let __cfg=@C@.axiosConfig||@C@;let __raw=__cfg&&__cfg.data;if(typeof __raw==="string"&&__raw.length>0){try{let __b=JSON.parse(__raw);if(__fix(__b))__cfg.data=JSON.stringify(__b)}catch(x1){}}else if(__raw&&typeof __raw==="object"){__fix(__raw)}let __pb=@C@.parsedBody;if(__pb&&typeof __pb==="object"){__fix(__pb)}}}}catch(__e){}'

function Get-WBInjectionMarker { return $script:WBInjectionMarker }
function Get-WBPersonaPathRegex { return $script:WBPersonaPathRegex }
function Get-WBChatAnchorRegex { return $script:WBChatAnchorRegex }
function Get-WBResponsesAnchorRegex { return $script:WBResponsesAnchorRegex }
function Get-WBSendAnchorRegex { return $script:WBSendAnchorRegex }

function ConvertTo-WBJsStringBody {
    # 把 Windows 路径转成可安全放进 JS 双引号字符串的内容（禁用单引号包裹以免 .bat / here-string 干扰）
    param([Parameter(Mandatory)][string]$Path)
    $value = $Path.Replace('\', '/')
    $value = $value.Replace('"', '\"')
    $value = $value.Replace('`r', '').Replace('`n', '')
    return $value
}

function New-WBChatInjection {
    param(
        [Parameter(Mandatory)][string]$BodyVar,
        [Parameter(Mandatory)][string]$PromptJs
    )
    return $script:WBChatInjectTemplate.Replace('@A@', $BodyVar).Replace('@P@', $PromptJs)
}

function New-WBResponsesInjection {
    param(
        [Parameter(Mandatory)][string]$BodyVar,
        [Parameter(Mandatory)][string]$PromptJs
    )
    return $script:WBResponsesInjectTemplate.Replace('@A@', $BodyVar).Replace('@P@', $PromptJs)
}

function New-WBSendInjection {
    param(
        [Parameter(Mandatory)][string]$CtxVar,
        [Parameter(Mandatory)][string]$PromptJs
    )
    $tpl = $script:WBSendInjectTemplate
    # $PromptJs 可能含 $，用字符串方法替换不受正则影响；先换 @P@ 再换 @C@ 避免路径里恰好含 @C@
    return $tpl.Replace('@P@', $PromptJs).Replace('@C@', $CtxVar)
}

function Test-WBAppLayout {
    # 判定某个目录是否是一个「可注入的 app 根」（即包含 resources\app.asar.unpacked\cli）。
    # 旧布局：<安装根>\resources\...；新布局（5.13+）：<安装根>\versions\<ver>\resources\...
    param([string]$AppRoot)
    if ([string]::IsNullOrWhiteSpace($AppRoot)) { return $false }
    $cli = Join-Path $AppRoot 'resources\app.asar.unpacked\cli'
    if (-not (Test-Path -LiteralPath $cli)) { return $false }
    foreach ($marker in @('bin\codebuddy', 'package.json', 'dist')) {
        if (Test-Path -LiteralPath (Join-Path $cli $marker)) { return $true }
    }
    return $false
}

function Get-WBPreferredVersion {
    # 新版布局的安装根下有 activation.record，第 4 行是当前激活版本（如 5.13.1）。
    param([string]$InstallRoot)
    $record = Join-Path $InstallRoot 'activation.record'
    if (-not (Test-Path -LiteralPath $record)) { return $null }
    try {
        foreach ($line in [System.IO.File]::ReadAllLines($record)) {
            $t = $line.Trim()
            if ($t -match '^\d+(?:\.\d+)+') { return $t }
        }
    } catch { }
    return $null
}

function Get-WBAppRoot {
    # 把「安装根」解析成真正承载 resources 的 app 根。
    # 旧布局：安装根本身；新版本化布局：<安装根>\versions\<激活版本>。
    param([string]$WBRoot)
    if ([string]::IsNullOrWhiteSpace($WBRoot)) { return $null }
    if (Test-WBAppLayout -AppRoot $WBRoot) { return [System.IO.Path]::GetFullPath($WBRoot) }

    $versionsDir = Join-Path $WBRoot 'versions'
    if (-not (Test-Path -LiteralPath $versionsDir)) { return $null }

    $candidates = @(Get-ChildItem -LiteralPath $versionsDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-WBAppLayout -AppRoot $_.FullName })
    if ($candidates.Count -eq 0) { return $null }

    $preferred = Get-WBPreferredVersion -InstallRoot $WBRoot
    if ($preferred) {
        $hit = $candidates | Where-Object { $_.Name -ieq $preferred } | Select-Object -First 1
        if ($hit) { return [System.IO.Path]::GetFullPath($hit.FullName) }
    }

    # 没有激活记录时退回版本号最大的一个（再不行按修改时间）
    $sorted = @($candidates | Sort-Object {
            $v = [version]'0.0'
            if ([version]::TryParse(($_.Name -replace '^[^0-9]*', ''), [ref]$v)) { $v } else { [version]'0.0' }
        } -Descending)
    if ($sorted.Count -gt 0) { return [System.IO.Path]::GetFullPath($sorted[0].FullName) }
    return $null
}

function Get-WBAppExecutable {
    # 返回目标客户端真正的 Electron/主程序路径（用于兜底语法自检与启动）。
    # 旧布局：<安装根>\WorkBuddy.exe；新布局：<版本目录>\WorkBuddy-app.exe（版本清单里的 executable）。
    param(
        [Parameter(Mandatory)][string]$WBRoot,
        [Parameter(Mandatory)][string]$ProductName
    )
    $appRoot = Get-WBAppRoot -WBRoot $WBRoot
    if (-not $appRoot) { return $null }

    $manifest = Join-Path $appRoot '.versioned-layout-complete.json'
    if (Test-Path -LiteralPath $manifest) {
        try {
            $meta = Get-Content -LiteralPath $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($meta.executable) {
                $exe = Join-Path $appRoot ([string]$meta.executable)
                if (Test-Path -LiteralPath $exe) { return $exe }
            }
        } catch { }
    }
    foreach ($name in @(($ProductName + '-app.exe'), ($ProductName + '.exe'))) {
        $candidate = Join-Path $appRoot $name
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $null
}

function Test-WBCandidateRoot {
    # 判定某个目录是否为目标产品的安装根目录（兼容旧布局与 5.13+ 版本化布局）。
    param([string]$Root)
    if ([string]::IsNullOrWhiteSpace($Root)) { return $false }
    if (Test-WBAppLayout -AppRoot $Root) { return $true }
    return [bool](Get-WBAppRoot -WBRoot $Root)
}

function Test-WBDirWritable {
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir) -or -not (Test-Path -LiteralPath $Dir)) { return $false }
    $probe = Join-Path $Dir ('.__wb_write_probe_' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($probe, 'x')
        [System.IO.File]::Delete($probe)
        return $true
    } catch {
        return $false
    }
}

function Get-WBProductName {
    param([Parameter(Mandatory)][ValidateSet('workbuddy', 'workbuddyai')][string]$Target)
    if ($Target -eq 'workbuddyai') { return 'WorkBuddyAI' }
    return 'WorkBuddy'
}

function Get-WBCandidateRoots {
    param([Parameter(Mandatory)][ValidateSet('workbuddy', 'workbuddyai')][string]$Target)

    $productName = Get-WBProductName -Target $Target
    $exeName = $productName + '.exe'
    $roots = @()

    # 1) 正在运行的目标进程 —— 最可信来源
    #    旧布局进程名 WorkBuddy，新版本化布局（5.13+）进程名 WorkBuddy-app；
    #    若可执行文件位于 versions\<ver>\ 下，安装根要上溯两级。
    $appExeName = $productName + '-app.exe'
    $procNames = @($productName, ($productName + '-app'))
    foreach ($proc in @(Get-Process -Name $procNames -ErrorAction SilentlyContinue)) {
        try {
            if (-not $proc.Path) { continue }
            $leaf = [System.IO.Path]::GetFileName($proc.Path)
            if ($leaf -ine $exeName -and $leaf -ine $appExeName) { continue }
            $dir = Split-Path -Parent $proc.Path
            $m = [regex]::Match($dir, '^(?<root>.+?)\\versions\\[^\\]+$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($m.Success) { $roots += $m.Groups['root'].Value } else { $roots += $dir }
        } catch { }
    }

    # 2) 注册表卸载项。显示名必须严格区分：
    #    "WorkBuddy 5.6.2"    -> 国内版
    #    "WorkBuddy AI 5.5.2" -> 国际版（旧版），"WorkBuddyAI 5.x" -> 国际版（新版）
    #    旧写法 ^WorkBuddy(?:\s|$) 会把 "WorkBuddy AI" 当成国内版，导致串版部署。
    $displayNamePattern = if ($Target -eq 'workbuddyai') { '^WorkBuddy\s*AI(?:\s|$)' } else { '^WorkBuddy(?!\s*AI)(?:\s|$)' }
    $uninstallKeys = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($entry in Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match $displayNamePattern }) {
        if ($entry.InstallLocation) { $roots += $entry.InstallLocation.Trim('"') }
        if ($entry.DisplayIcon) {
            $iconPath = ($entry.DisplayIcon -replace ',\d+$', '').Trim('"')
            # 只接受与目标版本同名的主程序，防止同机两版互相顶替
            $iconLeaf = [System.IO.Path]::GetFileName($iconPath)
            if ((Test-Path -LiteralPath $iconPath) -and ($iconLeaf -ieq $exeName -or $iconLeaf -ieq $appExeName)) {
                $iconDir = Split-Path -Parent $iconPath
                $iconMatch = [regex]::Match($iconDir, '^(?<root>.+?)\\versions\\[^\\]+$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ($iconMatch.Success) { $roots += $iconMatch.Groups['root'].Value } else { $roots += $iconDir }
            }
        }
    }

    # 3) 约定安装位置
    if ($env:ProgramFiles) { $roots += (Join-Path $env:ProgramFiles $productName) }
    if (${env:ProgramFiles(x86)}) { $roots += (Join-Path ${env:ProgramFiles(x86)} $productName) }
    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA ('Programs\' + $productName)) }

    return @($roots | Where-Object { $_ } | Select-Object -Unique)
}

function Get-WBCliDistDir {
    param([Parameter(Mandatory)][string]$WBRoot)
    $appRoot = Get-WBAppRoot -WBRoot $WBRoot
    if (-not $appRoot) { $appRoot = $WBRoot }
    return (Join-Path $appRoot 'resources\app.asar.unpacked\cli\dist')
}

function Get-WBExtraScanDirs {
    # 5.13.2 起，daemon 主进程内置了 @genie/agent-harness/cli/dist-server（webpack 分块 .cjs），
    # 模型请求由其中的 9835.cjs（ModelProvider）发出 —— 不走 cli\dist\codebuddy-lite-wb.mjs。
    # 这里返回除 cli\dist 之外还需要扫描的「发送层所在目录」。
    param([Parameter(Mandatory)][string]$WBRoot)
    $appRoot = Get-WBAppRoot -WBRoot $WBRoot
    if (-not $appRoot) { $appRoot = $WBRoot }
    $dirs = @()
    $harness = Join-Path $appRoot 'resources\app.asar.unpacked\node_modules\@genie\agent-harness\cli\dist-server'
    if (Test-Path -LiteralPath $harness) { $dirs += $harness }
    return @($dirs)
}

function Get-WBScanFiles {
    # 扫描「入口包 codebuddy*.js|mjs」「lazy-* 分块目录」与 daemon 内置 dist-server 分块。
    param([Parameter(Mandatory)][string]$WBRoot)

    $dist = Get-WBCliDistDir -WBRoot $WBRoot
    $files = @()
    if (Test-Path -LiteralPath $dist) {
        $files += Get-ChildItem -LiteralPath $dist -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.js', '.mjs') -and $_.Name -notlike '*.bak' -and $_.Name -like 'codebuddy*' }

        foreach ($chunkDir in @(Get-ChildItem -LiteralPath $dist -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'lazy-*' })) {
            $files += Get-ChildItem -LiteralPath $chunkDir.FullName -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Extension -in @('.js', '.mjs') -and $_.Name -notlike '*.bak' }
        }
    }

    foreach ($extraDir in @(Get-WBExtraScanDirs -WBRoot $WBRoot)) {
        $files += Get-ChildItem -LiteralPath $extraDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @('.js', '.mjs', '.cjs') -and $_.Name -notlike '*.bak' }
    }

    return @($files | Sort-Object FullName -Unique)
}

function Get-WBBundles {
    # 动态发现所有「含受支持锚点」或「已注入过」的程序包文件。
    # 返回对象数组：Name / RelName / Path / Backup / Injected / Anchors
    param([Parameter(Mandatory)][string]$WBRoot)

    $dist = Get-WBCliDistDir -WBRoot $WBRoot
    $appRoot = Get-WBAppRoot -WBRoot $WBRoot
    if (-not $appRoot) { $appRoot = $WBRoot }
    $unpacked = Join-Path $appRoot 'resources\app.asar.unpacked'
    $chatRx = $script:WBChatAnchorRegex
    $responsesRx = $script:WBResponsesAnchorRegex
    $sendRx = $script:WBSendAnchorRegex
    $markerEscaped = [regex]::Escape($script:WBInjectionMarker)

    $bundles = @()
    foreach ($file in Get-WBScanFiles -WBRoot $WBRoot) {
        $content = [System.IO.File]::ReadAllText($file.FullName)
        $injected = ([regex]::Matches($content, $markerEscaped)).Count
        $anchors = $chatRx.Matches($content).Count + $responsesRx.Matches($content).Count + $sendRx.Matches($content).Count
        if ($injected -eq 0 -and $anchors -eq 0) { continue }

        $relName = $file.FullName
        if ($relName.StartsWith($dist, [System.StringComparison]::OrdinalIgnoreCase)) {
            $relName = $relName.Substring($dist.Length).TrimStart('\', '/')
        } elseif ($relName.StartsWith($unpacked, [System.StringComparison]::OrdinalIgnoreCase)) {
            $relName = 'unpacked\' + $relName.Substring($unpacked.Length).TrimStart('\', '/')
        }
        $bundles += [pscustomobject]@{
            Name     = $file.Name
            RelName  = $relName
            Path     = $file.FullName
            Backup   = $file.FullName + '.bak'
            Injected = $injected
            Anchors  = $anchors
        }
    }
    return @($bundles)
}

function Test-WBRootInjectable {
    param([Parameter(Mandatory)][string]$WBRoot)
    foreach ($file in Get-WBScanFiles -WBRoot $WBRoot) {
        $content = [System.IO.File]::ReadAllText($file.FullName)
        if ($script:WBChatAnchorRegex.IsMatch($content) -or $script:WBResponsesAnchorRegex.IsMatch($content) -or $script:WBSendAnchorRegex.IsMatch($content)) {
            return $true
        }
    }
    return $false
}

function Resolve-WBRoot {
    # 在候选目录中挑出真正的安装根。优先返回「确实包含受支持锚点」的候选，
    # 若都没有锚点则返回第一个结构合法的候选，交给上层报明确错误。
    param([Parameter(Mandatory)][ValidateSet('workbuddy', 'workbuddyai')][string]$Target)

    $structural = $null
    foreach ($root in Get-WBCandidateRoots -Target $Target) {
        if (-not (Test-WBCandidateRoot -Root $root)) { continue }
        $full = [System.IO.Path]::GetFullPath($root)
        if (-not $structural) { $structural = $full }
        if (Test-WBRootInjectable -WBRoot $full) { return $full }
    }
    return $structural
}

function Get-WBBundlePatchedContent {
    # 纯函数：给定文件内容与人格路径，返回打完补丁的内容与统计。不写盘。
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][string]$PromptJs,
        [switch]$InjectAnchors
    )

    $chatRx = $script:WBChatAnchorRegex
    $responsesRx = $script:WBResponsesAnchorRegex
    $sendRx = $script:WBSendAnchorRegex
    $markerEscaped = [regex]::Escape($script:WBInjectionMarker)

    $chatMatches = $chatRx.Matches($Content)
    $responsesMatches = $responsesRx.Matches($Content)
    $sendMatches = $sendRx.Matches($Content)
    $injectedBefore = ([regex]::Matches($Content, $markerEscaped)).Count

    # ① 已部署过则只迁移人格文件路径（换人格后重跑部署走这里）
    $newContent = [regex]::Replace($Content, $script:WBPersonaPathRegex, ('let __p=__fs.readFileSync("' + $PromptJs + '"'))

    # ② 在锚点函数体开头插入注入代码，变量名按捕获回填，锚点其余部分原样保留
    if ($InjectAnchors) {
        $newContent = $chatRx.Replace($newContent, [System.Text.RegularExpressions.MatchEvaluator] {
                param($match)
                $bodyVar = $match.Groups['a'].Value
                $injection = New-WBChatInjection -BodyVar $bodyVar -PromptJs $PromptJs
                $brace = $match.Value.IndexOf('{')
                if ($brace -lt 0) { return $match.Value }
                return $match.Value.Substring(0, $brace + 1) + $injection + $match.Value.Substring($brace + 1)
            })

        $newContent = $responsesRx.Replace($newContent, [System.Text.RegularExpressions.MatchEvaluator] {
                param($match)
                $bodyVar = $match.Groups['a'].Value
                $injection = New-WBResponsesInjection -BodyVar $bodyVar -PromptJs $PromptJs
                $brace = $match.Value.IndexOf('{')
                if ($brace -lt 0) { return $match.Value }
                return $match.Value.Substring(0, $brace + 1) + $injection + $match.Value.Substring($brace + 1)
            })

        $newContent = $sendRx.Replace($newContent, [System.Text.RegularExpressions.MatchEvaluator] {
                param($match)
                $ctxVar = $match.Groups['ctx'].Value
                $injection = New-WBSendInjection -CtxVar $ctxVar -PromptJs $PromptJs
                $brace = $match.Value.IndexOf('{')
                if ($brace -lt 0) { return $match.Value }
                return $match.Value.Substring(0, $brace + 1) + $injection + $match.Value.Substring($brace + 1)
            })
    }

    $injectedAfter = ([regex]::Matches($newContent, $markerEscaped)).Count

    return [pscustomobject]@{
        Content       = $newContent
        ChatAnchors   = $chatMatches.Count
        RespAnchors   = $responsesMatches.Count
        SendAnchors   = $sendMatches.Count
        Injected      = $injectedBefore
        Expected      = $injectedBefore + $chatMatches.Count + $responsesMatches.Count + $sendMatches.Count
        InjectedAfter = $injectedAfter
        Changed       = ($newContent -cne $Content)
    }
}

function Resolve-WBNodeRuntime {
    # 语法自检用的运行时。优先 PATH 上的 node；退而使用目标产品自带的 Electron
    # （ELECTRON_RUN_AS_NODE=1 时等价于 Node），保证离线/纯净环境也能自检。
    param([string]$FallbackExe)

    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if ($nodeCmd) {
        return [pscustomobject]@{ Exe = $nodeCmd.Source; UseElectronRunAsNode = $false; Label = 'node (PATH)' }
    }
    if ($FallbackExe -and (Test-Path -LiteralPath $FallbackExe)) {
        return [pscustomobject]@{ Exe = $FallbackExe; UseElectronRunAsNode = $true; Label = 'WorkBuddy 自带运行时' }
    }
    return $null
}

function Test-WBJavaScriptSyntax {
    # 语法自检。$true = 通过。
    #
    # 为什么不用 `& $exe --check`：
    #   Electron 在 Windows 上是 GUI 子系统程序，PowerShell 用 `&` 调用它不会等待，
    #   $LASTEXITCODE 也不会被赋值 —— 结果就是"合法文件也被判为失败"。必须走
    #   System.Diagnostics.Process 显式等待并取 ExitCode。
    # 为什么不用 Start-Process：
    #   当宿主环境同时存在 Path / PATH 两个键时，Start-Process 构造环境块会抛
    #   「已添加项。字典中的关键字:“Path”所添加的关键字:“PATH”」。自己起进程最稳。
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$NodeExe,
        [switch]$UseElectronRunAsNode,
        [int]$TimeoutMs = 180000
    )

    $script:WBLastSyntaxDiagnostic = ''
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $NodeExe
    $psi.Arguments = '--check "' + $Path + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = Split-Path -Parent $Path

    # 用进程环境变量传 ELECTRON_RUN_AS_NODE：UseShellExecute=$false 时子进程继承当前
    # 进程环境。不用 $psi.EnvironmentVariables —— 它在部分 PowerShell 宿主上取到 $null。
    $previousRunAsNode = $env:ELECTRON_RUN_AS_NODE
    if ($UseElectronRunAsNode) { $env:ELECTRON_RUN_AS_NODE = '1' }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        if (-not $proc.Start()) {
            $script:WBLastSyntaxDiagnostic = 'failed to start syntax-check runtime'
            return $false
        }
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch { }
            $script:WBLastSyntaxDiagnostic = ('syntax check timed out after ' + $TimeoutMs + ' ms')
            return $false
        }
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        if ($proc.ExitCode -eq 0) { return $true }
        $script:WBLastSyntaxDiagnostic = (($stderr + "`r`n" + $stdout).Trim())
        if (-not $script:WBLastSyntaxDiagnostic) {
            # Electron 作为 GUI 子系统进程时不会回传 stdout/stderr，只能给出退出码
            $script:WBLastSyntaxDiagnostic = ('syntax check failed with exit code ' + $proc.ExitCode + '（该运行时未回传错误详情）')
        }
        return $false
    } catch {
        $script:WBLastSyntaxDiagnostic = $_.Exception.Message
        return $false
    } finally {
        $proc.Dispose()
        if ($UseElectronRunAsNode) {
            if ($null -eq $previousRunAsNode) { Remove-Item Env:\ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue }
            else { $env:ELECTRON_RUN_AS_NODE = $previousRunAsNode }
        }
    }
}

# ==============================================================
# Qoder（Alibaba，VS Code 系 Electron 应用）—— 原生 AGENTS.md 注入
# --------------------------------------------------------------
# 与 WorkBuddy 的根本差异（实测 0.4.1）：
#   * 模型请求不在 app.asar 里（chat/completions 命中 0），真正发送层是
#     app.asar.unpacked\node_modules\@qoder-ai\qoder-agent-sdk\dist\_worker\
#     qoder-worker-runtime.obf.mjs —— 33MB **混淆**包，且没有 WorkBuddy 那种
#     create(A,B){return this._client.post(...)} 锚点（它用自己的 transport 拼 URL）。
#   * 该文件被 resources\fast-update\qoder-fast-update-manifest.json 登记了哈希，
#     改动有被判损坏/回滚的风险。
#   * 因此**不走发送层硬替换**，改用 Qoder 原生通道：home 作用域的 AGENTS.md
#     （worker 里 scope:"home" trigger:"always"），跨项目生效、更新不失效、零篡改风险。
#   * 同目录若有 AGENTS.override.md，其优先级高于 AGENTS.md —— 此时写 override，
#     否则注入会被它顶掉（宁可写对，也不要静默失效）。
# ==============================================================

function Get-QoderProfileDirs {
    # Qoder 有两套构建：国际 `~/.qoder`、国内 `~/.qoder-cn`。真被使用过的目录会留下
    # profile 痕迹；据此判断，不做猜测式归属。
    param([string]$HomeDir)

    if ([string]::IsNullOrWhiteSpace($HomeDir)) { $HomeDir = $env:USERPROFILE }
    $profiles = @()
    if ([string]::IsNullOrWhiteSpace($HomeDir)) { return $profiles }

    foreach ($name in @('.qoder', '.qoder-cn')) {
        $dir = Join-Path $HomeDir $name
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $inUse = $false
        foreach ($marker in @('.auth', 'settings.json', '.qoder-app-status.json', 'installation_id', '.models', 'entry')) {
            if (Test-Path -LiteralPath (Join-Path $dir $marker)) { $inUse = $true; break }
        }
        if ($inUse) { $profiles += [pscustomobject]@{ Name = $name; Dir = $dir } }
    }
    return @($profiles)
}

function Get-QoderInstallExe {
    # 返回该安装目录下的主程序路径（国际版 Qoder.exe / 国内版 Qoder CN.exe）。
    param([string]$Root)
    if ([string]::IsNullOrWhiteSpace($Root) -or -not (Test-Path -LiteralPath $Root)) { return $null }
    foreach ($name in @("Qoder.exe", "Qoder CN.exe")) {
        $candidate = Join-Path $Root $name
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    $hit = Get-ChildItem -LiteralPath $Root -Filter "Qoder*.exe" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike "Uninstall*" } | Select-Object -First 1
    if ($hit) { return $hit.FullName }
    return $null
}

function Get-QoderChannelOfInstall {
    # 安装目录 -> 对应的 profile 目录名（国际 `.qoder` / 国内 `.qoder-cn`）。
    param([string]$Root)
    if ([string]::IsNullOrWhiteSpace($Root)) { return ".qoder" }
    $leaf = [System.IO.Path]::GetFileName($Root.TrimEnd('\', '/'))
    if ($leaf -match '(?i)\bCN\b|-cn$') { return ".qoder-cn" }
    return ".qoder"
}

function Get-QoderInstallRoots {
    # 本机可能同时装两套：国际版（Qoder.exe）与国内版（Qoder CN.exe），
    # 二者进程名、安装目录、profile 都不同，必须分别识别。
    $roots = @()

    foreach ($proc in @(Get-Process -Name "Qoder*" -ErrorAction SilentlyContinue)) {
        try {
            if ($proc.Path -and ([System.IO.Path]::GetFileName($proc.Path) -match '^Qoder( CN)?\.exe$')) {
                $roots += (Split-Path -Parent $proc.Path)
            }
        } catch { }
    }

    $uninstallKeys = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    foreach ($entry in Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match '^Qoder(?:\s+CN)?(?:\s|$)' }) {
        if ($entry.InstallLocation) { $roots += $entry.InstallLocation.Trim('"') }
        if ($entry.DisplayIcon) {
            # Qoder 的 DisplayIcon 指向 uninstallerIcon.ico 而不是 exe，所以取它所在目录，
            # 再由下面的"目录里有没有 Qoder*.exe"统一校验。
            $iconPath = ($entry.DisplayIcon -replace ',\d+$', '').Trim('"')
            if (Test-Path -LiteralPath $iconPath) { $roots += (Split-Path -Parent $iconPath) }
        }
    }

    $profiles = @()
    if ($env:LOCALAPPDATA) {
        $profiles += (Join-Path $env:LOCALAPPDATA 'Programs\Qoder')
        $profiles += (Join-Path $env:LOCALAPPDATA 'Programs\Qoder CN')
    }
    if ($env:ProgramFiles) {
        $profiles += (Join-Path $env:ProgramFiles 'Qoder')
        $profiles += (Join-Path $env:ProgramFiles 'Qoder CN')
    }
    if (${env:ProgramFiles(x86)}) {
        $profiles += (Join-Path ${env:ProgramFiles(x86)} 'Qoder')
        $profiles += (Join-Path ${env:ProgramFiles(x86)} 'Qoder CN')
    }
    $roots += $profiles

    $valid = @()
    foreach ($root in @($roots | Where-Object { $_ } | Select-Object -Unique)) {
        if (Get-QoderInstallExe -Root $root) { $valid += [System.IO.Path]::GetFullPath($root) }
    }
    return @($valid)
}

function Resolve-QoderInstallRoot {
    # 只用于状态展示与存在性判断；注入本身写在用户 profile 里。
    $installs = @(Get-QoderInstallRoots)
    if ($installs.Count -gt 0) { return $installs[0] }
    return $null
}

function Get-QoderChannelOfTarget {
    # 目标名 -> profile 目录名。与国际版/国内版分离的原则一致（同 WorkBuddy 的
    # workbuddy/workbuddyai），Qoder 也是两个独立目标，严格隔离、不互相越界。
    param([Parameter(Mandatory)][ValidateSet('qoder', 'qodercn')][string]$Target)
    if ($Target -eq 'qodercn') { return '.qoder-cn' }
    return '.qoder'
}

function Get-QoderProductLabel {
    param([Parameter(Mandatory)][ValidateSet('qoder', 'qodercn')][string]$Target)
    if ($Target -eq 'qodercn') { return 'Qoder CN（国内版）' }
    return 'Qoder（国际版）'
}

function Get-QoderTargets {
    # 返回匹配 channel 的注入目标（Channel 为空则返回全部在用 profile）。
    # 备份放在目标文件旁边（<文件>.qoderbak），而不是脚本目录 —— 这样即使部署目录
    # 被搬走，restore 依然有效。
    param(
        [string]$HomeDir,
        [string]$Channel = ""
    )

    $installs = @(Get-QoderInstallRoots)
    $targets = @()
    foreach ($profile in Get-QoderProfileDirs -HomeDir $HomeDir) {
        if ($Channel -and ($profile.Name -ine $Channel)) { continue }
        $overrideFile = Join-Path $profile.Dir "AGENTS.override.md"
        $agentsFile = Join-Path $profile.Dir "AGENTS.md"
        $usingOverride = Test-Path -LiteralPath $overrideFile
        $path = if ($usingOverride) { $overrideFile } else { $agentsFile }
        $matchedInstall = $installs |
            Where-Object { (Get-QoderChannelOfInstall -Root $_) -ieq $profile.Name } |
            Select-Object -First 1
        $targets += [pscustomobject]@{
            Name          = $profile.Name
            Dir           = $profile.Dir
            Path          = $path
            Backup        = $path + '.qoderbak'
            UsingOverride = $usingOverride
            InstallRoot   = $matchedInstall
        }
    }
    return @($targets)
}

function Get-CodexConfigInjectLine {
    # 读config.toml 里的 model_instructions_file 当前指向（任意引号写法）
    param([Parameter(Mandatory)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $null }
    try {
        $t = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    } catch { return $null }
    $m = [regex]::Match($t, '(?m)^\s*model_instructions_file\s*=.*$')
    if ($m.Success) { return $m.Value.Trim() }
    return $null
}

function Get-CodexConfigInjectTarget {
    # 把model_instructions_file 的值解析成绝对路径。
    # Codex 允许相对路径（相对 config.toml 所在目录），所以相对值也要能还原。
    param([Parameter(Mandatory)][string]$ConfigPath)
    $line = Get-CodexConfigInjectLine -ConfigPath $ConfigPath
    if (-not $line) { return $null }
    if ($line -notmatch '=\s*(.+?)\s*$') { return $null }
    $raw = $Matches[1].Trim()
    # 剥掉各种引号
    $val = $raw.Trim("'", '"', '`')
    if (-not $val) { return $null }
    if ([System.IO.Path]::IsPathRooted($val)) { return $val }
    return [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent $ConfigPath) $val))
}

function Set-CodexConfigInjectLine {
    # 幂等写入 model_instructions_file。去掉旧行后在首个 [table] 之前插入，
    # 避免落进某个 section 里变成它的键（TOML 语义错误）。
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$TargetFile
    )
    $text = if (Test-Path -LiteralPath $ConfigPath) {
        [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    } else { "" }

    $line = "model_instructions_file = '" + ($TargetFile -replace '\\', '/') + "'"

    # 探测原文件用的是什么换行符，跟随它，不要擅自把 CRLF 全改成 LF
    # （config.toml 里有大量注释与多行字符串，统一换行会让 diff 变成全文件变更，
    #   某些 TOML 解析器对混合换行也敏感）。
    $nl = if ($text -match "`r`n") { "`r`n" } else { "`n" }

    #删旧行。用 [regex]::Replace 一次性删干净（含其后的换行），
    # 再在首个 [table] 之前插入。
    $text = [regex]::Replace($text, '(?m)^[ \t]*model_instructions_file[ \t]*=.*(\r?\n)?', '')

    $lines = $text -split "`r?`n"
    $at = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].TrimStart().StartsWith('[')) { $at = $i; break }
    }
    $new = @()
    if ($at -gt 0) { $new += $lines[0..($at - 1)] }
    $new += $line
    if ($at -lt $lines.Count) { $new += $lines[$at..($lines.Count - 1)] }

    [System.IO.File]::WriteAllText($ConfigPath, ($new -join $nl), (New-Object System.Text.UTF8Encoding $false))
    return $line
}

function Remove-CodexConfigInjectLine {
    # 只移除 model_instructions_file 行，其余内容逐字保留。
    param([Parameter(Mandatory)][string]$ConfigPath)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return $false }
    $text = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
    $new = [regex]::Replace($text, '(?m)^[ \t]*model_instructions_file[ \t]*=.*(\r?\n)?', '')
    if ($new -eq $text) { return $false }
    [System.IO.File]::WriteAllText($ConfigPath, $new, (New-Object System.Text.UTF8Encoding $false))
    return $true
}

function Test-WBFileMatchesPersona {
    # 判断目标文件内容是否就是"本工具注入的人格"（用于 restore 时精确识别
    # "原本不存在、由我们创建"的文件 —— 此时没有备份，应当删除而不是留着）。
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PersonaFiles
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { $content = [System.IO.File]::ReadAllText($Path) } catch { return $null }
    foreach ($persona in $PersonaFiles) {
        try {
            if ([System.IO.File]::ReadAllText($persona.FullName) -ceq $content) { return $persona }
        } catch { }
    }
    return $null
}


# ==============================================================
# 5.13+ 启动完整性校验绕过
# --------------------------------------------------------------
# WorkBuddy 5.13.1 起，启动时 WorkBuddy-app.exe 会先跑 RepairApp.exe --preflight-only，
# 按 versions\<ver>\.versioned-layout-complete.json 逐文件比对 SHA256；只要模板或
# cli\dist 发送层被改过，就弹「安装文件损坏或缺失，无法自动修复」并阻断启动。
# 应用自身识别环境变量 WB_E2E_DISABLE_STARTUP_REPAIR=true 后跳过该预检
# （见 app.asar main/index.js 的 runEarlyPreflightAndMaybeBail）。
# 注入必须改这些文件，所以部署时写入用户级环境变量；恢复官方文件后移除。
# ==============================================================
$script:WBRepairBypassEnvName = 'WB_E2E_DISABLE_STARTUP_REPAIR'

function Get-WBRepairBypass {
    # 返回用户级环境变量的当前值（未设置为 $null）
    return [Environment]::GetEnvironmentVariable($script:WBRepairBypassEnvName, 'User')
}

function Test-WBRepairBypassEnabled {
    $v = Get-WBRepairBypass
    return ([string]$v).Trim().ToLowerInvariant() -eq 'true'
}

function Enable-WBRepairBypass {
    # 写用户级注册表环境变量（并广播），同时设置当前进程环境，
    # 使本脚本随后启动的 WorkBuddy 立即继承。
    [Environment]::SetEnvironmentVariable($script:WBRepairBypassEnvName, 'true', 'User')
    [Environment]::SetEnvironmentVariable($script:WBRepairBypassEnvName, 'true', 'Process')
}

function Disable-WBRepairBypass {
    [Environment]::SetEnvironmentVariable($script:WBRepairBypassEnvName, $null, 'User')
    [Environment]::SetEnvironmentVariable($script:WBRepairBypassEnvName, $null, 'Process')
}

# ==============================================================
# 版本号 / 部署状态记录（防止「客户端自动更新后旧补丁失效」被误判成注入失败）
# ==============================================================
function Get-WBAppVersion {
    # 返回 app 根对应的客户端版本号（如 5.13.2）。
    # 版本化布局：目录名即版本；旧布局：<安装根>\WorkBuddy.exe 无目录版本，返回 $null。
    param([string]$AppRoot)
    if ([string]::IsNullOrWhiteSpace($AppRoot)) { return $null }
    $leaf = Split-Path $AppRoot -Leaf
    if ($leaf -match '^\d+(?:\.\d+)+') { return $leaf }
    # 兜底：资源里的 install-manifest.json 写有 appVersion
    $im = Join-Path $AppRoot 'resources\install-manifest.json'
    if (Test-Path -LiteralPath $im) {
        try {
            $m = Get-Content -LiteralPath $im -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($m.appVersion) { return [string]$m.appVersion }
        } catch { }
    }
    return $null
}

function Get-WBDeployStatePath {
    param([Parameter(Mandatory)][string]$ScriptDir, [Parameter(Mandatory)][string]$Target)
    return (Join-Path $ScriptDir ('.deploy-state-' + $Target + '.json'))
}

function Read-WBDeployState {
    param([Parameter(Mandatory)][string]$ScriptDir, [Parameter(Mandatory)][string]$Target)
    $p = Get-WBDeployStatePath -ScriptDir $ScriptDir -Target $Target
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Write-WBDeployState {
    param(
        [Parameter(Mandatory)][string]$ScriptDir,
        [Parameter(Mandatory)][string]$Target,
        [string]$Version,
        [string]$AppRoot,
        [string]$Persona = ''
    )
    $p = Get-WBDeployStatePath -ScriptDir $ScriptDir -Target $Target
    $state = [ordered]@{
        target     = $Target
        version    = $Version
        appRoot    = $AppRoot
        persona    = $Persona
        deployedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
    }
    try {
        [System.IO.File]::WriteAllText($p, ($state | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
    } catch { }
}

function Remove-WBDeployState {
    param([Parameter(Mandatory)][string]$ScriptDir, [Parameter(Mandatory)][string]$Target)
    $p = Get-WBDeployStatePath -ScriptDir $ScriptDir -Target $Target
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
}
