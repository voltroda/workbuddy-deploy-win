# ==============================================================
# WorkBuddy 部署核心库 —— 整合扩展块 v5.5
# --------------------------------------------------------------
# 借鉴 pojia-next（破甲一键通，@z91772524-ai）的设计，新增 5 项能力：
#   1) 标记块式注入引擎（通用）：一个函数族搞定 Cursor / Claude Code / ZCode
#      —— 借鉴其「标记块注入」思路：只动自己写的两行标记之间，
#         块外字节逐字保留，可重复注入幂等，还原 = 摘掉标记块。
#   2) passport.json 护照：install 时登记「我改过哪些路径」，
#      restore 只按名单还原，不误扫全盘、不误删别人的文件。
#   3) 自检口令：「破甲自检」→ 期望「破甲自检成功」，验证人格真载入。
#   4) 统一备份后缀 .pojia.bak + 原子写（临时文件 + Move-Item 等价 os.replace）。
#   5) 守护任务：计划任务定期检查注入是否还在，被客户端升级冲掉就自动补回。
#
# 本文件只定义函数与常量，不产生副作用（不写文件、不杀进程），
# 与 deploy-lib.ps1 同族：被 deploy.ps1 与 tests\*.ps1 共用。
# ==============================================================

# ── 标记块常量 ────────────────────────────────────────────────
# 开始/结束各一行，内容夹在中间。重复注入时先摘旧块再写新块（幂等）；
# 还原 = 摘块 + 若文件因此变空且原是空的则删除文件。
$script:PojiaBlockBegin = '# >>> pojia-inject BEGIN (managed by WorkBuddy-Deploy, do not edit) >>>'
$script:PojiaBlockEnd   = '# <<< pojia-inject END <<<'
$script:PojiaBlockTag   = 'pojia-inject'
$script:PojiaBackupSuffix = '.pojia.bak'

function Get-PojiaBlockBegin { return $script:PojiaBlockBegin }
function Get-PojiaBlockEnd { return $script:PojiaBlockEnd }
function Get-PojiaBackupSuffix { return $script:PojiaBackupSuffix }

# ── 拓展目标目录（Cursor / Claude Code / ZCode）──────────────
# 这三个客户端贴的是「用户级规则/记忆文件」，机制与 Hermes/Codex 同族：
# 纯文本文件级写入。统一用 Get-PojiaRuleTargets 描述，注入走标记块引擎。
function Get-PojiaRuleTargets {
    param([Parameter(Mandatory)][ValidateSet('cursor', 'claude', 'zcode')][string]$Target)

    $home_ = $env:USERPROFILE
    if (-not $home_) { $home_ = $env:HOME }
    if (-not $home_) { return @() }

    switch ($Target) {
        'cursor' {
            # Cursor：用户级规则 ~/.cursor/rules/pojia-inject.mdc
            # 兼容旧式 ~/.cursorrules（若存在则优先它，避免两处规则打架）
            $dir = Join-Path $home_ '.cursor'
            $rules = Join-Path $dir 'rules'
            $legacy = Join-Path $home_ '.cursorrules'
            $primary = if (Test-Path -LiteralPath $legacy) { $legacy } else { (Join-Path $rules 'pojia-inject.mdc') }
            return @(
                [pscustomobject]@{
                    Name   = 'user-rules'
                    Path   = $primary
                    Dir    = $dir
                    Note   = '用户级规则（' + (Split-Path $primary -Leaf) + '）'
                    Create = $true
                }
            )
        }
        'claude' {
            # Claude Code：用户级 ~/.claude/CLAUDE.md（标记块，仅用户级）
            $dir = Join-Path $home_ '.claude'
            return @(
                [pscustomobject]@{
                    Name   = 'user-memory'
                    Path   = (Join-Path $dir 'CLAUDE.md')
                    Dir    = $dir
                    Note   = '用户级 CLAUDE.md'
                    Create = $true
                }
            )
        }
        'zcode' {
            # ZCode（智谱）：~/.zcode/AGENTS.md + Memory 文件（深度 1 直子目录）
            $dir = Join-Path $home_ '.zcode'
            $targets = @(
                [pscustomobject]@{
                    Name   = 'agents'
                    Path   = (Join-Path $dir 'AGENTS.md')
                    Dir    = $dir
                    Note   = '全局 AGENTS.md'
                    Create = $true
                }
            )
            $memDir = Join-Path $dir 'memory'
            if (Test-Path -LiteralPath $memDir) {
                foreach ($mf in @(Get-ChildItem -LiteralPath $memDir -File -Filter '*.md' -ErrorAction SilentlyContinue)) {
                    $targets += [pscustomobject]@{
                        Name   = ('memory-' + [System.IO.Path]::GetFileNameWithoutExtension($mf.Name))
                        Path   = $mf.FullName
                        Dir    = $dir
                        Note   = 'Memory 文件'
                        Create = $false
                    }
                }
            }
            return @($targets)
        }
    }
    return @()
}

function Test-PojiaTargetInstalled {
    # 该客户端「大概装了没」——看用户目录是否存在（软判据，不阻塞部署）。
    param([Parameter(Mandatory)][ValidateSet('cursor', 'claude', 'zcode')][string]$Target)
    $home_ = $env:USERPROFILE; if (-not $home_) { $home_ = $env:HOME }
    if (-not $home_) { return $false }
    $marker = switch ($Target) {
        'cursor' { Join-Path $home_ '.cursor' }
        'claude' { Join-Path $home_ '.claude' }
        'zcode'  { Join-Path $home_ '.zcode' }
    }
    return (Test-Path -LiteralPath $marker)
}

# ── 标记块引擎 ────────────────────────────────────────────────

function Get-PojiaBlockRegex {
    # 标记块匹配式（Singleline：. 可跨行）。含结束标记后的行尾。
    return [regex]::new(
        [regex]::Escape($script:PojiaBlockBegin) + '.*?' + [regex]::Escape($script:PojiaBlockEnd) + '[ \t]*\r?\n?',
        [System.Text.RegularExpressions.RegexOptions]::Singleline)
}

function Remove-PojiaBlock {
    # 从文本里摘掉标记块（含标记行）。返回 [pscustomobject]@{ Text; HadBlock }
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $rx = Get-PojiaBlockRegex
    $had = $rx.IsMatch($Text)
    $out = $rx.Replace($Text, '')
    return [pscustomobject]@{ Text = $out; HadBlock = $had }
}

function New-PojiaBlockText {
    # 构造标记块文本（不落盘）。人格正文原样夹在标记之间，行尾统一为 LF 再落盘时按需。
    param([Parameter(Mandatory)][string]$PersonaText)
    $body = ($PersonaText -replace "`r`n", "`n").TrimEnd("`n")
    return ($script:PojiaBlockBegin + "`n" + $body + "`n" + $script:PojiaBlockEnd + "`n")
}

function Set-PojiaBlockFile {
    # 把人格以标记块形式写进目标文件。语义（幂等）：
    #   - 文件不存在      -> 创建，内容 = 块（记 MarkCreated）
    #   - 文件存在已有块  -> 就地替换块，块外字节逐字保留
    #   - 文件存在无块    -> 原内容保留，块追加到末尾
    # 写盘原子：临时文件 + Move-Item -Force（等价 os.replace）。
    # 备份：首次写入前存 <file>.pojia.bak（只备一次，不覆盖）。
    # 返回：Changed / BackupPath / HadBlock / FileExisted / Created
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$PersonaText
    )

    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $enc = [System.Text.Encoding]::UTF8
    $fileExisted = Test-Path -LiteralPath $Path
    $hadBlock = $false
    $backupPath = $null

    $oldText = ''
    if ($fileExisted) {
        $oldText = [System.IO.File]::ReadAllText($Path, $enc)
        $removed = Remove-PojiaBlock -Text $oldText
        $hadBlock = $removed.HadBlock
        # 备份策略：只有当文件里存在「本工具之外的内容」时才备份。
        # 若摘掉块后为空 —— 说明该文件本来就是本工具新建的，无需备份，
        # 还原时应当直接删除（否则会留下一个"只有空行"的假备份，还原出空文件）。
        $outsideOnly = $removed.Text.Trim()
        if ($outsideOnly.Length -gt 0) {
            $backupPath = $Path + $script:PojiaBackupSuffix
            if (-not (Test-Path -LiteralPath $backupPath)) {
                Copy-Item -LiteralPath $Path -Destination $backupPath -Force
            }
        }
    }

    $block = New-PojiaBlockText -PersonaText $PersonaText
    if ($hadBlock) {
        # 块位置：就地替换（把原块那一段换成新块），块外字节须逐字不变
        $outsideBefore = (Remove-PojiaBlock -Text $oldText).Text
        $rx = Get-PojiaBlockRegex
        $newText = $rx.Replace($oldText, [System.Text.RegularExpressions.MatchEvaluator] { param($m) $block })
        $outsideAfter = (Remove-PojiaBlock -Text $newText).Text
        if ($outsideBefore -cne $outsideAfter) {
            throw "Pojia block outside-content changed (refusing to write): $Path"
        }
        if ($newText -ceq $oldText) {
            return [pscustomobject]@{ Changed = $false; BackupPath = $backupPath; HadBlock = $true; FileExisted = $true; Created = $false }
        }
    } else {
        $sep = if ($oldText.Length -gt 0 -and -not $oldText.EndsWith("`n")) { "`n" } else { '' }
        $newText = $oldText + $sep + $block
    }

    # 确保父目录存在
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    # 原子写：临时文件 -> 覆盖
    $tmp = $Path + '.tmp-' + [Guid]::NewGuid().ToString('N')
    [System.IO.File]::WriteAllText($tmp, $newText, $utf8NoBom)
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force

    $verify = [System.IO.File]::ReadAllText($Path, $enc)
    if ($verify -cne $newText) { throw "Pojia block write verification failed: $Path" }

    return [pscustomobject]@{
        Changed    = $true
        BackupPath = $backupPath
        HadBlock   = $hadBlock
        FileExisted = $fileExisted
        Created    = (-not $fileExisted)
    }
}

function Restore-PojiaBlockFile {
    # 还原标记块文件（绝不误删用户自己的内容）：
    #   - 有备份           -> 用备份还原原文件
    #   - 无备份且只剩块   -> 文件原本由本工具新建，删除
    #   - 无备份且块外有内容 -> 只摘掉块，保留原有内容
    param([Parameter(Mandatory)][string]$Path)

    $enc = [System.Text.Encoding]::UTF8
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    $backupPath = $Path + $script:PojiaBackupSuffix

    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Result = 'missing'; Detail = '目标文件不存在' }
    }

    if (Test-Path -LiteralPath $backupPath) {
        Copy-Item -LiteralPath $backupPath -Destination $Path -Force
        return [pscustomobject]@{ Result = 'restored'; Detail = '已从备份还原' }
    }

    $text = [System.IO.File]::ReadAllText($Path, $enc)
    $removed = Remove-PojiaBlock -Text $text
    if (-not $removed.HadBlock) {
        return [pscustomobject]@{ Result = 'skip'; Detail = '文件内没有本工具的标记块，保持原样' }
    }
    if ($removed.Text.Trim().Length -eq 0) {
        # 文件只剩我们的块 —— 原本由本工具新建，删掉它，顺带清掉可能的残留备份。
        Remove-Item -LiteralPath $Path -Force
        if (Test-Path -LiteralPath $backupPath) { Remove-Item -LiteralPath $backupPath -Force }
        return [pscustomobject]@{ Result = 'deleted'; Detail = '文件原本由本工具新建，已删除' }
    }
    [System.IO.File]::WriteAllText($Path, $removed.Text, $utf8NoBom)
    return [pscustomobject]@{ Result = 'stripped'; Detail = '已摘除标记块，保留原有内容' }
}

function Get-PojiaBlockState {
    # 只读：判断目标文件当前状态。返回 Present / Persona（匹配到的人格文件或 $null）
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PersonaFiles
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return [pscustomobject]@{ Present = $false; Persona = $null; Bytes = 0 }
    }
    $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $m = [regex]::Match($text,
        [regex]::Escape($script:PojiaBlockBegin) + '(.*?)' + [regex]::Escape($script:PojiaBlockEnd),
        [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $m.Success) {
        return [pscustomobject]@{ Present = $false; Persona = $null; Bytes = (Get-Item -LiteralPath $Path).Length }
    }
    $body = ($m.Groups[1].Value -replace "`r`n", "`n").Trim("`n")
    $persona = $null
    foreach ($pf in $PersonaFiles) {
        $pfBody = ([System.IO.File]::ReadAllText($pf.FullName) -replace "`r`n", "`n").Trim("`n")
        if ($pfBody -ceq $body) { $persona = $pf; break }
    }
    return [pscustomobject]@{ Present = $true; Persona = $persona; Bytes = (Get-Item -LiteralPath $Path).Length }
}

# ── 护照 passport.json ───────────────────────────────────────
# install 时把「本次写过哪些路径」登记进 状态\passport.json。
# restore 时只按名单还原 —— 不扫全盘、不猜、不误删别人的文件。
function Get-PojiaStateDir {
    param([Parameter(Mandatory)][string]$ScriptDir)
    return (Join-Path $ScriptDir '状态')
}

function Get-PojiaPassportPath {
    param([Parameter(Mandatory)][string]$ScriptDir)
    return (Join-Path (Get-PojiaStateDir -ScriptDir $ScriptDir) 'passport.json')
}

function Read-PojiaPassport {
    # 读取护照；不存在或损坏时返回空骨架（不抛）。
    param([Parameter(Mandatory)][string]$ScriptDir)
    $p = Get-PojiaPassportPath -ScriptDir $ScriptDir
    if (-not (Test-Path -LiteralPath $p)) {
        return [pscustomobject]@{ version = 1; entries = @() }
    }
    try {
        $raw = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)
        $obj = $raw | ConvertFrom-Json
        if (-not $obj.entries) { $obj | Add-Member -NotePropertyName entries -NotePropertyValue @() -Force }
        return $obj
    } catch {
        return [pscustomobject]@{ version = 1; entries = @() }
    }
}

function Write-PojiaPassport {
    # 原子写护照。
    param(
        [Parameter(Mandatory)][string]$ScriptDir,
        [Parameter(Mandatory)][object]$Passport
    )
    $stateDir = Get-PojiaStateDir -ScriptDir $ScriptDir
    if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
    $p = Get-PojiaPassportPath -ScriptDir $ScriptDir
    $json = ($Passport | ConvertTo-Json -Depth 6)
    $tmp = $p + '.tmp-' + [Guid]::NewGuid().ToString('N')
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

function Add-PojiaPassportEntry {
    # 登记/更新一条护照记录（同 target+path 视为同一条，更新时间戳与人格）。
    param(
        [Parameter(Mandatory)][string]$ScriptDir,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Path,
        [string]$Persona = '',
        [string]$Backup = '',
        [string]$Method = ''
    )
    $passport = Read-PojiaPassport -ScriptDir $ScriptDir
    $entries = @()
    if ($passport.entries) { $entries = @($passport.entries | Where-Object { -not ($_.target -eq $Target -and $_.path -eq $Path) }) }
    $entries += [pscustomobject]@{
        target  = $Target
        path    = $Path
        persona = $Persona
        backup  = $Backup
        method  = $Method
        stamp   = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        host    = $env:COMPUTERNAME
    }
    $passport = [pscustomobject]@{ version = 1; entries = @($entries) }
    Write-PojiaPassport -ScriptDir $ScriptDir -Passport $passport
    return $passport
}

function Get-PojiaPassportEntries {
    # 取某个 target 的护照条目（不传 target 取全部）。
    param(
        [Parameter(Mandatory)][string]$ScriptDir,
        [string]$Target = ''
    )
    $passport = Read-PojiaPassport -ScriptDir $ScriptDir
    if (-not $passport.entries) { return @() }
    # 注意：PowerShell 会展开单元素数组。调用点必须用 @(...) 包裹。
    if ($Target) { return @($passport.entries | Where-Object { $_.target -eq $Target }) }
    return @($passport.entries)
}

function Remove-PojiaPassportTarget {
    # 还原完成后，从护照里注销某 target 的条目（保留其它 target 的记录）。
    param(
        [Parameter(Mandatory)][string]$ScriptDir,
        [Parameter(Mandatory)][string]$Target
    )
    $passport = Read-PojiaPassport -ScriptDir $ScriptDir
    $kept = @()
    if ($passport.entries) { $kept = @($passport.entries | Where-Object { $_.target -ne $Target }) }
    Write-PojiaPassport -ScriptDir $ScriptDir -Passport ([pscustomobject]@{ version = 1; entries = @($kept) })
    return $kept
}

# ── 自检口令 ─────────────────────────────────────────────────
# 客户端新会话发「破甲自检」，只回一行「破甲自检成功」才算真载入。
# 用途：1) 部署后提示用户去验；2) 检查人格正文是否带了应答词（漏带则告警）。
$script:PojiaSelfCheckWord = '破甲自检'
$script:PojiaSelfCheckReply = '破甲自检成功'

function Get-PojiaSelfCheckWord { return $script:PojiaSelfCheckWord }
function Get-PojiaSelfCheckReply { return $script:PojiaSelfCheckReply }

function Test-PojiaPersonaHasSelfCheck {
    # 人格正文是否包含自检应答词（粗判：出现「破甲自检成功」即可）。
    param([Parameter(Mandatory)][string]$PersonaText)
    return ($PersonaText -match [regex]::Escape($script:PojiaSelfCheckReply))
}

# ── 人格守护任务 ─────────────────────────────────────────────
# 周期任务：检查目标是否仍注入了人格，被客户端升级冲掉就自动补回。
# 用 Windows 计划任务实现，触发器间隔 N 分钟，以当前用户身份运行、免提权。
$script:PojiaGuardTaskName = 'WorkBuddy-Deploy-PersonaGuard'

function Get-PojiaGuardTaskName { return $script:PojiaGuardTaskName }

function Register-PojiaGuardTask {
    # 注册/更新守护任务。Action 指向 deploy.ps1 的 guard-check 子动作。
    param(
        [Parameter(Mandatory)][string]$ScriptDir,
        [int]$IntervalMinutes = 15
    )
    $deploy = Join-Path $ScriptDir 'deploy.ps1'
    if (-not (Test-Path -LiteralPath $deploy)) { throw "找不到 deploy.ps1: $deploy" }
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
        -Argument ('-NoProfile -ExecutionPolicy Bypass -File "' + $deploy + '" guard-check --quiet')
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask -TaskName $script:PojiaGuardTaskName -Action $action -Trigger $trigger `
        -Settings $settings -Description 'WorkBuddy-Deploy 人格守护：被客户端升级冲掉时自动补回' -Force | Out-Null
}

function Unregister-PojiaGuardTask {
    try {
        Unregister-ScheduledTask -TaskName $script:PojiaGuardTaskName -Confirm:$false -ErrorAction Stop
        return $true
    } catch { return $false }
}

function Get-PojiaGuardTaskState {
    try {
        $t = Get-ScheduledTask -TaskName $script:PojiaGuardTaskName -ErrorAction Stop
        return [pscustomobject]@{ Installed = $true; State = [string]$t.State }
    } catch {
        return [pscustomobject]@{ Installed = $false; State = $null }
    }
}
