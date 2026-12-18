# WorkBuddy 一键部署/恢复 v5.5 - 动态 bundle 扫描 + 跨版本锚点 + Qoder 双版本 + DSH patch 通道 + Codex 双通道
#                            + 整合块：Cursor / Claude Code / ZCode 标记块注入 + 护照式还原 + 自检口令 + 人格守护任务
param(
    [Parameter(Position=0)]
    [ValidateSet("install","restore","status","guard","guard-check")]
    [string]$Action = "status",

    # "menu" = 弹出交互式菜单选择目标（供 .bat 使用）；
    # 显式传具体目标时行为与之前完全一致，脚本化调用不受影响。
    # 新增 cursor / claude / zcode 三个「标记块式」目标（走 deploy-pojia.ps1 引擎）。
    [Parameter(Position=1)]
    [ValidateSet("menu","workbuddy","workbuddyai","qoder","qodercn","hermes","codex","dsh","cursor","claude","zcode")]
    [string]$Target = "workbuddy",

    [Parameter(Position=2)]
    [string]$Persona = "",

    # guard 子动作：install / uninstall / status。仅 -Action guard 或 guard-check 使用。
    [Parameter(Position=3)]
    [ValidateSet("install","uninstall","status")]
    [string]$GuardAction = "status",

    # guard-check 静默模式：只做事、不打印（供计划任务调用）。
    [switch]$Quiet,

    # 仅 codex 目标使用：选人格注入通道。
    #   auto   = 有config.toml 就走 config（model_instructions_file），否则走 agents
    #   config = 强制 config.toml 的 model_instructions_file
    #   agents = 强制写~/.codex/AGENTS.md
    #   both   = 两通道同注（同内容进 system 两遍 = token 双份，仅特殊需求）
    [ValidateSet("auto","config","agents","both")]
    [string]$CodexChannel = "auto"
)

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$PersonaDir = Join-Path $ScriptDir "人格"
$PersonaFiles = @(
    if (Test-Path $PersonaDir) {
        Get-ChildItem -LiteralPath $PersonaDir -Filter "*.txt" -File | Sort-Object Name
    }
)

# 载入部署核心库（路径探测 / bundle 扫描 / 注入模板 / 目标目录与菜单）
. (Join-Path $ScriptDir "deploy-lib.ps1")

# 载入整合扩展块（标记块引擎 / 护照 / 自检 / 守护任务；Cursor·Claude·ZCode 目标）
. (Join-Path $ScriptDir "deploy-pojia.ps1")

# 交互式选择目标（放在选人格之前：先定"给谁装"，再定"装哪个人格"）
# 注意：不能把结果直接赋回 $Target —— 取消时是 $null，而 $Target 带 ValidateSet，
# 赋 $null 会触发"值 不是变量 Target 的有效值"的校验报错。
if ($Target -eq "menu") {
    $chosenTarget = Show-TargetMenu -Action $Action
    if (-not $chosenTarget) { exit 0 }
    $Target = $chosenTarget
}

function Select-PersonaFile {
    param([string]$RequestedPersona)

    if ($PersonaFiles.Count -eq 0) {
        throw "No persona files found: $PersonaDir\*.txt"
    }

    if ($RequestedPersona) {
        $requestedLeaf = [System.IO.Path]::GetFileName($RequestedPersona)
        if ($requestedLeaf -cne $RequestedPersona) {
            throw "Persona must be a file name from the persona directory, not a path: $RequestedPersona"
        }
        $match = $PersonaFiles | Where-Object {
            $_.Name -ieq $RequestedPersona -or $_.BaseName -ieq $RequestedPersona
        } | Select-Object -First 1
        if (-not $match) { throw "Persona not found: $RequestedPersona" }
        return $match
    }

    if ($PersonaFiles.Count -eq 1) {
        Write-Host ("已自动选择人格: " + $PersonaFiles[0].Name) -ForegroundColor Green
        return $PersonaFiles[0]
    }

    Write-Host "可用人格：" -ForegroundColor Cyan
    for ($i = 0; $i -lt $PersonaFiles.Count; $i++) {
        Write-Host ("  [" + ($i + 1) + "] " + $PersonaFiles[$i].Name)
    }
    while ($true) {
        $choice = Read-Host ("请选择人格 [1-" + $PersonaFiles.Count + "]")
        $number = 0
        if ([int]::TryParse($choice, [ref]$number) -and $number -ge 1 -and $number -le $PersonaFiles.Count) {
            return $PersonaFiles[$number - 1]
        }
        Write-Host "选择无效，请重试。" -ForegroundColor Yellow
    }
}

$SelectedPersona = $null
$PromptFile = $null
if ($Action -eq "install") {
    $SelectedPersona = Select-PersonaFile -RequestedPersona $Persona
    $PromptFile = $SelectedPersona.FullName
    $Persona = $SelectedPersona.Name
}

# guard / guard-check 早出口：不进入下面的目标探测 + 切换大流程，
# 直接处理守护任务的注册/注销/状态/自检。
if ($Action -eq "guard" -or $Action -eq "guard-check") {
    $ErrorActionPreference = "Stop"
    switch ($GuardAction) {
        'install' {
            Register-PojiaGuardTask -ScriptDir $ScriptDir -IntervalMinutes 15
            if (-not $Quiet) {
                Write-Host "[完成] 守护任务已注册：$(Get-PojiaGuardTaskName) — 每 15 分钟检查一次人格注入" -ForegroundColor Green
                Write-Host "       客户端升级把人格冲掉时，计划任务会自动补回。" -ForegroundColor Gray
            }
        }
        'uninstall' {
            $ok = Unregister-PojiaGuardTask
            if (-not $Quiet) {
                if ($ok) { Write-Host "[完成] 守护任务已注销" -ForegroundColor Green }
                else     { Write-Host "[提示] 守护任务未注册，无需注销" -ForegroundColor Yellow }
            }
        }
        default {
            # guard-check 由计划任务触发，默认静默；
            # 只有手动跑 guard 时才打印状态。
            if (-not $Quiet) {
                $s = Get-PojiaGuardTaskState
                if ($s.Installed) {
                    Write-Host ("守护任务: 已注册（state={0}）" -f $s.State) -ForegroundColor Green
                } else {
                    Write-Host "守护任务: 未注册" -ForegroundColor Yellow
                    Write-Host ("       注册方法：deploy.ps1 guard install   或  部署.bat") -ForegroundColor Gray
                }
            }
        }
    }
    exit 0
}

$ErrorActionPreference = "Stop"

# WorkBuddy（国内版）和 WorkBuddyAI（国际版）必须按独立名称探测，避免串版。
# Qoder 同理：国际版（Qoder.exe / ~/.qoder）与国内版（Qoder CN.exe / ~/.qoder-cn）是两个独立目标。
if ($Target -eq "workbuddyai") {
    $DesktopProductName = "WorkBuddyAI"
    $DesktopProductLabel = "WorkBuddyAI（国际版）"
} elseif ($Target -eq "workbuddy") {
    $DesktopProductName = "WorkBuddy"
    $DesktopProductLabel = "WorkBuddy（国内版）"
} elseif ($Target -eq "qodercn") {
    $DesktopProductName = "Qoder CN"
    $DesktopProductLabel = Get-QoderProductLabel -Target "qodercn"
} elseif ($Target -eq "dsh") {
    $DesktopProductName = "DeepSeek Harness"
    $DesktopProductLabel = "DSH（DeepSeek Harness）"
} elseif ($Target -eq "cursor") {
    $DesktopProductName = ""
    $DesktopProductLabel = "Cursor"
} elseif ($Target -eq "claude") {
    $DesktopProductName = ""
    $DesktopProductLabel = "Claude Code"
} elseif ($Target -eq "zcode") {
    $DesktopProductName = ""
    $DesktopProductLabel = "ZCode"
} else {
    $DesktopProductName = "Qoder"
    $DesktopProductLabel = Get-QoderProductLabel -Target "qoder"
}
if ($DesktopProductName) {
    $DesktopExeName = $DesktopProductName + ".exe"
} else {
    $DesktopExeName = ""
}

# ===== 定位安装根目录（v4：不再依赖已消失的 codebuddy.js）=====
$WBRoot = $null
$WBAppRoot = $null
$WBVersion = $null
$WBLaunchExe = $null
$Bundles = @()
$TplBackupName = if ($Target -eq "workbuddyai") { "templates-backup-workbuddyai" } else { "templates-backup" }
$TplBackup = Join-Path $ScriptDir $TplBackupName
$TplDir = $null
$WBExe = $null
$CliDist = $null
$NodeRuntime = $null

if ($Target -in @("workbuddy", "workbuddyai")) {
    $WBRoot = Resolve-WBRoot -Target $Target
    if ($WBRoot) {
        $WBAppRoot = Get-WBAppRoot -WBRoot $WBRoot
        if (-not $WBAppRoot) { $WBAppRoot = $WBRoot }
        $WBVersion = Get-WBAppVersion -AppRoot $WBAppRoot
        $CliDist = Get-WBCliDistDir -WBRoot $WBRoot
        # 调用点必须 @()：函数 return 数组时 PowerShell 会展开，单元素会退化成裸对象，
        # 而 PSCustomObject 的 .Count 是 $null（不是 1），计数展示会变空。
        $Bundles = @(Get-WBBundles -WBRoot $WBRoot)
        $TplDir = Join-Path $WBAppRoot "resources\app.asar.unpacked\resources\templates"
        # WBExe 是真正的 Electron 主程序（新版本化布局为 versions\<ver>\WorkBuddy-app.exe），
        # 供兜底语法自检使用；WBLaunchExe 优先用安装根的启动器（负责激活最新版本）。
        $WBExe = Get-WBAppExecutable -WBRoot $WBRoot -ProductName $DesktopProductName
        $launcher = Join-Path $WBRoot $DesktopExeName
        $WBLaunchExe = if (Test-Path -LiteralPath $launcher) { $launcher } else { $WBExe }
        if (-not $WBLaunchExe) { $WBLaunchExe = $WBExe }
        $NodeRuntime = Resolve-WBNodeRuntime -FallbackExe $WBExe
    }
}

# ===== Qoder：走原生 AGENTS.md，不碰混淆的 worker 包 =====
# 国际版与国内版各自独立：目标 qoder 只动 ~/.qoder，目标 qodercn 只动 ~/.qoder-cn，
# 互不越界（与 workbuddy / workbuddyai 的隔离原则一致）。
$QoderChannel = $null
$QoderOtherChannel = $null
$QoderOtherLabel = $null
$QoderInstallRoots = @()
$QoderTargets = @()
if ($Target -in @("qoder", "qodercn")) {
    $QoderChannel = Get-QoderChannelOfTarget -Target $Target
    $QoderOtherChannel = if ($QoderChannel -eq ".qoder") { ".qoder-cn" } else { ".qoder" }
    $QoderOtherLabel = if ($QoderOtherChannel -eq ".qoder-cn") { "Qoder CN（国内版）" } else { "Qoder（国际版）" }
    $QoderInstallRoots = @(Get-QoderInstallRoots | Where-Object { (Get-QoderChannelOfInstall -Root $_) -ieq $QoderChannel })
    # 调用点必须 @()：函数 return 数组时 PowerShell 会展开，单元素会退化成裸对象，
    # 而 PSCustomObject 的 .Count 是 $null（不是 1），计数展示会变空。
    $QoderTargets = @(Get-QoderTargets -Channel $QoderChannel)
}

# 提权判断：不再只看系统盘 Program Files。改为「能不能真写进去」，
# 这样客户端装在非系统盘的受保护目录时同样会正确触发 UAC。
if (($Action -in @("install", "restore")) -and $Target -in @("workbuddy", "workbuddyai") -and $WBRoot) {
    $requiresAdmin = $false
    $protectedRoots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ } | ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\') }
    foreach ($protectedRoot in $protectedRoots) {
        if ($WBRoot.Equals($protectedRoot, [System.StringComparison]::OrdinalIgnoreCase) -or $WBRoot.StartsWith($protectedRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            $requiresAdmin = $true
            break
        }
    }
    if (-not $requiresAdmin -and $CliDist) { $requiresAdmin = -not (Test-WBDirWritable -Dir $CliDist) }

    if ($requiresAdmin) {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $isAdmin) {
            Write-Host "Administrator permission is required. Opening UAC prompt..." -ForegroundColor Yellow
            $argLine = @(
                "-NoProfile",
                "-ExecutionPolicy", "Bypass",
                "-File", ('"' + $PSCommandPath + '"'),
                $Action, $Target, ('"' + $Persona + '"')
            ) -join ' '
            # 用 .NET 直接起进程：Start-Process 在宿主环境同时存在 Path / PATH 两个键时
            # 会抛「已添加项。字典中的关键字:“Path”所添加的关键字:“PATH”」，这条路没有该坑。
            try {
                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = "powershell.exe"
                $psi.Arguments = $argLine
                $psi.WorkingDirectory = $ScriptDir
                $psi.UseShellExecute = $true
                $psi.Verb = "runas"
                $elevated = [System.Diagnostics.Process]::Start($psi)
                $elevated.WaitForExit()
                exit $elevated.ExitCode
            } catch {
                Write-Host ("[错误] 提权失败：" + $_.Exception.Message) -ForegroundColor Red
                Write-Host "       请右键『以管理员身份运行』本脚本重试。" -ForegroundColor Yellow
                exit 1
            }
        }
    }
}

# ===== Hermes（逻辑与 v3 一致，未改动）=====
$HermesCandidates = @()
$HermesExeCandidates = @()
if ($env:HERMES_HOME) { $HermesCandidates += $env:HERMES_HOME }
foreach ($process in Get-Process -Name "Hermes" -ErrorAction SilentlyContinue | Where-Object { $_.Path }) {
    $HermesExeCandidates += $process.Path
    $markerIndex = $process.Path.IndexOf("\hermes-agent\", [System.StringComparison]::OrdinalIgnoreCase)
    if ($markerIndex -gt 0) { $HermesCandidates += $process.Path.Substring(0, $markerIndex) }
}
$shortcutPaths = @(
    (Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Hermes.lnk"),
    (Join-Path $env:ProgramData "Microsoft\Windows\Start Menu\Programs\Hermes.lnk")
)
foreach ($shortcutPath in $shortcutPaths) {
    if (Test-Path $shortcutPath) {
        try {
            $shell = New-Object -ComObject WScript.Shell
            $shortcutTarget = $shell.CreateShortcut($shortcutPath).TargetPath
            if ($shortcutTarget) {
                $HermesExeCandidates += $shortcutTarget
                $markerIndex = $shortcutTarget.IndexOf("\hermes-agent\", [System.StringComparison]::OrdinalIgnoreCase)
                if ($markerIndex -gt 0) { $HermesCandidates += $shortcutTarget.Substring(0, $markerIndex) }
            }
        } catch {}
    }
}
if ($env:LOCALAPPDATA) { $HermesCandidates += Join-Path $env:LOCALAPPDATA "hermes" }
if ($env:USERPROFILE) { $HermesCandidates += Join-Path $env:USERPROFILE ".hermes" }

$HermesHome = $null
foreach ($candidate in $HermesCandidates | Where-Object { $_ } | Select-Object -Unique) {
    if ((Test-Path (Join-Path $candidate "SOUL.md")) -or (Test-Path (Join-Path $candidate "profiles"))) {
        $HermesHome = [System.IO.Path]::GetFullPath($candidate)
        break
    }
}
$HermesProfilesDir = if ($HermesHome) { Join-Path $HermesHome "profiles" } else { $null }
$HermesBackupDir = Join-Path $ScriptDir "hermes-backup"
if ($HermesHome) { $HermesExeCandidates += Join-Path $HermesHome "hermes-agent\apps\desktop\release\win-unpacked\Hermes.exe" }
$HermesExe = $HermesExeCandidates | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique -First 1
$HermesTargets = @()
if ($HermesHome) {
    $HermesDefaultSoul = Join-Path $HermesHome "SOUL.md"
    if (Test-Path $HermesDefaultSoul) {
        $HermesTargets += @{ Name = "default"; Path = $HermesDefaultSoul; Backup = (Join-Path $HermesBackupDir "default-SOUL.md") }
    }
}
if ($HermesProfilesDir -and (Test-Path $HermesProfilesDir)) {
    foreach ($profileDir in Get-ChildItem -LiteralPath $HermesProfilesDir -Directory) {
        $profileSoul = Join-Path $profileDir.FullName "SOUL.md"
        if (Test-Path $profileSoul) {
            $safeProfileName = $profileDir.Name -replace '[^a-zA-Z0-9._-]', '_'
            $HermesTargets += @{
                Name = $profileDir.Name
                Path = $profileSoul
                Backup = (Join-Path $HermesBackupDir ("profile-" + $safeProfileName + "-SOUL.md"))
            }
        }
    }
}
# hashtable 单元素时会退化成裸 hashtable，其 .Count 是"键个数"而非"条目个数"，
# 会让"找到 N 个配置"显示错误 —— 统一收成数组。
$HermesTargets = @($HermesTargets)

# ===== Codex（逻辑与 v3 一致，未改动）=====
$CodexCandidates = @()
if ($env:CODEX_HOME) { $CodexCandidates += $env:CODEX_HOME }
if ($env:USERPROFILE) { $CodexCandidates += Join-Path $env:USERPROFILE ".codex" }
if ($env:HOME) { $CodexCandidates += Join-Path $env:HOME ".codex" }

$CodexHome = $null
foreach ($candidate in $CodexCandidates | Where-Object { $_ } | Select-Object -Unique) {
    if (Test-Path $candidate) {
        $CodexHome = [System.IO.Path]::GetFullPath($candidate)
        break
    }
}

$CodexBackupDir = Join-Path $ScriptDir "codex-backup"
$CodexAgentsFile = if ($CodexHome) { Join-Path $CodexHome "AGENTS.md" } else { $null }
$CodexBackupFile = Join-Path $CodexBackupDir "AGENTS.md"
$CodexConfigFile = if ($CodexHome) { Join-Path $CodexHome "config.toml" } else { $null }
# config 通道：人格落到 ~/.codex/ 下一个专用文件，由 config.toml 的
# model_instructions_file 指向它。备份单独存，名字区分于 agents 通道的 AGENTS.md。
$CodexConfigPayload = if ($CodexHome) { Join-Path $CodexHome "wb-deploy-persona.md" } else { $null }
$CodexConfigBackup = Join-Path $CodexBackupDir "config.toml"
$CodexConfigPayloadBackup = Join-Path $CodexBackupDir "wb-deploy-persona.md"
$CodexAppUserModelId = "OpenAI.Codex_2p2nqsd0c76g0!App"

# 通道决策（auto 时按 config.toml 是否存在选config，否则 agents）
$CodexEffectiveChannel = $CodexChannel
if ($CodexChannel -eq "auto") {
    $CodexEffectiveChannel = if ($CodexConfigFile -and (Test-Path -LiteralPath $CodexConfigFile)) { "config" } else { "agents" }
}

# ===== DSH（DeepSeek Harness）=====
# 只写 ~/.dsh/.agent-presets/<slug>/，绝不碰 ~/.dsh/AGENTS.md 等四个本地指令文件。
# 原因见 deploy-lib.ps1 的 Get-DSHHome 上方注释（本机 AGENTS.md 有 69KB 运维记忆）。
$DSHHome = Get-DSHHome
$DSHPatchFile = Get-DSHPatchFile
$DSHActivePreset = if ($DSHPatchFile) { Get-DSHActivePreset -PatchFile $DSHPatchFile } else { $null }
$DSHLocalFiles = @(Get-DSHLocalAgentFiles)

# ===== Cursor / Claude Code / ZCode（标记块式目标，走 deploy-pojia.ps1）=====
# 这三个客户端贴的是用户级规则/记忆文件，注入 = 写一个被 BEGIN/END 标记块夹住的人格。
# 探测只认「客户端根目录是否存在」，文件不存在时不阻塞，由 install 时创建。
$PojiaTargets = @(Get-PojiaTargets)
$ActivePojia = $Target -in $PojiaTargets
$PojiaRuleTargets = if ($ActivePojia) { @(Get-PojiaRuleTargets -Target $Target) } else { @() }
$PojiaTargetInstalled = if ($ActivePojia) { Test-PojiaTargetInstalled -Target $Target } else { $false }

function Kill-Codex {
    Get-Process -Name "ChatGPT" -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "*OpenAI.Codex*" } | Stop-Process -Force
    Get-Process -Name "codex" -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 2
}

function Start-Codex {
    # 优先使用 Windows 应用统一协议 / AUMID 启动桌面端
    try {
        Start-Process "explorer.exe" -ArgumentList "shell:AppsFolder\$CodexAppUserModelId" | Out-Null
        for ($attempt = 1; $attempt -le 10; $attempt++) {
            Start-Sleep -Seconds 1
            $c = (Get-Process -Name "ChatGPT" -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "*OpenAI.Codex*" }).Count
            if ($c -gt 0) {
                Write-Host "[OK] Codex (ChatGPT.exe) started ($c processes)" -ForegroundColor Green
                return
            }
        }
    } catch {}
    Write-Host "[!] Codex 自动启动失败，请手动打开桌面端。" -ForegroundColor Yellow
}

function Kill-WB {
    # 新版本化布局主进程名为 WorkBuddy-app / WorkBuddyAI-app，旧布局是 WorkBuddy / WorkBuddyAI
    foreach ($procName in @($DesktopProductName, ($DesktopProductName + "-app"))) {
        Get-Process -Name $procName -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 3
}
function Start-WB {
    $targetExe = if ($WBLaunchExe) { $WBLaunchExe } else { $WBExe }
    # 用 Process.Start 而不是 Win32_Process.Create：后者经 WMI 宿主创建进程，不保证继承
    # 本脚本设置的环境变量（WB_E2E_DISABLE_STARTUP_REPAIR 必须传进新进程，否则预检又弹窗）。
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $targetExe
    $psi.UseShellExecute = $true
    $psi.WorkingDirectory = Split-Path -Parent $targetExe
    [System.Diagnostics.Process]::Start($psi) | Out-Null
    Start-Sleep -Seconds 8
    $c = @(Get-Process -Name @($DesktopProductName, ($DesktopProductName + "-app")) -ErrorAction SilentlyContinue).Count
    Write-Host ("[OK] " + $DesktopProductName + " started ($c processes)") -ForegroundColor Green
}
function Kill-Hermes { Get-Process -Name "Hermes" -ErrorAction SilentlyContinue | Stop-Process -Force; Start-Sleep -Seconds 2 }
function Start-Hermes {
    if (Test-Path $HermesExe) {
        $hermesWorkDir = Split-Path -Parent $HermesExe
        Start-Process -FilePath $HermesExe -WorkingDirectory $hermesWorkDir | Out-Null
        for ($attempt = 1; $attempt -le 15; $attempt++) {
            Start-Sleep -Seconds 1
            $c = (Get-Process -Name "Hermes" -ErrorAction SilentlyContinue).Count
            if ($c -gt 0) {
                Write-Host "[OK] Hermes started ($c processes)" -ForegroundColor Green
                return
            }
        }
        throw "Hermes did not stay running after restart"
    }
    throw "Hermes.exe not found: $HermesExe"
}

$q = [char]34
$PromptPathForCode = if ($PromptFile) { $PromptFile } else { Join-Path $PersonaDir "__not_selected__.txt" }
$PromptPathJs = ConvertTo-WBJsStringBody -Path $PromptPathForCode

switch ($Action) {

    "status" {
        if ($Target -in @("workbuddy", "workbuddyai")) {
            Write-Host ("=== " + $DesktopProductLabel + " 状态 ===") -ForegroundColor Cyan
            if (-not $WBRoot) {
                Write-Host ("[!] 未找到 " + $DesktopProductLabel + " 安装目录") -ForegroundColor Red
                return
            }
            Write-Host ("检测到的目录: " + $WBRoot) -ForegroundColor Gray
            if ($WBVersion) { Write-Host ("当前运行版本: " + $WBVersion + "（程序目录: " + $WBAppRoot + "）") -ForegroundColor Gray }
            if ($Bundles.Count -eq 0) {
                Write-Host "[!] 该目录下没有找到任何受支持的注入锚点（可能版本结构又变了）" -ForegroundColor Red
            }
            foreach ($bundle in $Bundles) {
                $content = [System.IO.File]::ReadAllText($bundle.Path)
                $pathMatches = [regex]::Matches($content, (Get-WBPersonaPathRegex))
                $expectedPoints = $pathMatches.Count + $bundle.Anchors
                $deployedPaths = @($pathMatches | ForEach-Object { $_.Groups["path"].Value } | Select-Object -Unique)
                $deployedExists = $deployedPaths.Count -eq 1 -and (Test-Path -LiteralPath $deployedPaths[0])
                $color = if ($pathMatches.Count -eq $expectedPoints -and $deployedPaths.Count -eq 1 -and $deployedExists) { "Green" } else { "Yellow" }
                if ($deployedPaths.Count -eq 1) {
                    $deployedName = [System.IO.Path]::GetFileName($deployedPaths[0])
                    if ($deployedName -ieq "人格.txt") { $deployedName += " (legacy compatibility path)" }
                    if (-not $deployedExists) {
                        $deployedName += " [MISSING: " + $deployedPaths[0] + " 不存在]"
                    }
                } else {
                    $deployedName = "mixed/unknown"
                }
                Write-Host ($bundle.RelName + ": 人格注入点 = " + $pathMatches.Count + "，当前人格 = " + $deployedName + "（该程序包预期为 " + $expectedPoints + "）") -ForegroundColor $color
                if (-not $deployedExists -and $deployedPaths.Count -eq 1) {
                    Write-Host ("    → 该人格文件已不在原路径，注入实际失效。修法：从本工具目录重跑 install " + $Target + "（会自动建备份）") -ForegroundColor Red
                }
            }
            Write-Host ("可用人格: " + $PersonaFiles.Count + " [" + (($PersonaFiles | ForEach-Object { $_.Name }) -join ", ") + "]")
            Write-Host ("人格目录: " + $PersonaDir) -ForegroundColor Gray
            $tpl0 = (Get-Item "$TplDir\user-context-identity.tpl" -ErrorAction SilentlyContinue).Length
            Write-Host ("身份模板为空: " + $(if ($tpl0 -eq 0) {"是"} else {"否（$tpl0 字节）"}))
            $bypass = Test-WBRepairBypassEnabled
            $anyModified = ($tpl0 -eq 0) -or (@($Bundles | Where-Object { $_.Injected -gt 0 }).Count -gt 0)
            $bypassColor = if ($bypass) { "Green" } else { if ($anyModified) { "Red" } else { "Gray" } }
            Write-Host ("启动修复校验绕过 (WB_E2E_DISABLE_STARTUP_REPAIR): " + $(if ($bypass) { "已开启" } else { "未开启" })) -ForegroundColor $bypassColor
            if ($anyModified -and -not $bypass) {
                Write-Host "    [!] 文件已改但绕过未开启：5.13+ 启动时会弹「安装文件损坏或缺失」并阻断启动。" -ForegroundColor Red
                Write-Host ("    修法：重跑 install " + $Target + "（会自动开启），或手动把用户环境变量 WB_E2E_DISABLE_STARTUP_REPAIR 设为 true 后重启客户端。") -ForegroundColor Yellow
            }
            $anyInjected = @($Bundles | Where-Object { $_.Injected -gt 0 }).Count -gt 0
            $deployState = Read-WBDeployState -ScriptDir $ScriptDir -Target $Target
            if (-not $anyInjected) {
                if ($deployState -and $deployState.version -and $WBVersion -and ([string]$deployState.version -ne [string]$WBVersion)) {
                    Write-Host ("[!] 客户端已从 " + $deployState.version + " 自动更新到 " + $WBVersion + "：旧补丁留在旧版本目录里，当前版本尚未打补丁 → 请重新运行 部署.bat") -ForegroundColor Red
                } else {
                    Write-Host "[!] 当前版本尚未部署人格（程序包注入点均为 0）→ 请运行 部署.bat" -ForegroundColor Yellow
                }
            } elseif ($deployState -and $deployState.version -and $WBVersion -and ([string]$deployState.version -ne [string]$WBVersion)) {
                # 已注入但上次记录版本不同（可能手工部署），只提示
                Write-Host ("[提示] 上次部署记录版本 " + $deployState.version + "，当前版本 " + $WBVersion + "（程序包已注入，按需重新部署）") -ForegroundColor DarkYellow
            }
        } elseif ($Target -eq "hermes") {
            Write-Host "=== Hermes 状态 ===" -ForegroundColor Cyan
            if ($HermesTargets.Count -eq 0) {
                Write-Host "[!] 未找到 Hermes SOUL.md" -ForegroundColor Yellow
            } elseif ($PersonaFiles.Count -eq 0) {
                Write-Host "[!] 未找到人格文件，无法比对 Hermes" -ForegroundColor Yellow
            } else {
                Write-Host ("检测到的目录: " + $HermesHome) -ForegroundColor Gray
                foreach ($targetItem in $HermesTargets) {
                    $targetContent = [System.IO.File]::ReadAllText($targetItem.Path)
                    $matchedPersona = $PersonaFiles | Where-Object {
                        [System.IO.File]::ReadAllText($_.FullName) -ceq $targetContent
                    } | Select-Object -First 1
                    $color = if ($matchedPersona) { "Green" } else { "Yellow" }
                    $state = if ($matchedPersona) { "已部署（" + $matchedPersona.Name + "）" } else { "自定义/未知" }
                    Write-Host ("配置 " + $targetItem.Name + ": SOUL.md = " + $state) -ForegroundColor $color
                }
                Write-Host ("可用人格: " + $PersonaFiles.Count + " [" + (($PersonaFiles | ForEach-Object { $_.Name }) -join ", ") + "]")
                Write-Host ("人格目录: " + $PersonaDir) -ForegroundColor Gray
            }
        } elseif ($Target -eq "codex") {
            Write-Host "=== Codex 状态 ===" -ForegroundColor Cyan
            if (-not $CodexHome) {
                Write-Host "[!] 未找到 Codex 主目录 (~/.codex)" -ForegroundColor Yellow
            } else {
                Write-Host ("检测到的目录: " + $CodexHome) -ForegroundColor Gray
                Write-Host ("计划通道: " + $CodexEffectiveChannel + "（-CodexChannel " + $CodexChannel + "）") -ForegroundColor DarkGray

                $agentsHit = $null
                $configHit = $null
                $configTargetPath = $null

                # --- agents 通道 ---
                if (Test-Path -LiteralPath $CodexAgentsFile) {
                    if ($PersonaFiles.Count -gt 0) {
                        $agentsHit = Test-WBFileMatchesPersona -Path $CodexAgentsFile -PersonaFiles $PersonaFiles
                    }
                    $c = if ($agentsHit) { "Green" } else { "Yellow" }
                    $s = if ($agentsHit) { "已部署（" + $agentsHit.Name + "）" } else { "存在（自定义/未知内容）" }
                    Write-Host ("[agents] AGENTS.md = " + $s) -ForegroundColor $c
                } else {
                    Write-Host "[agents] AGENTS.md = 不存在" -ForegroundColor DarkGray
                }

                # --- config 通道 ---
                if ($CodexConfigFile -and (Test-Path -LiteralPath $CodexConfigFile)) {
                    $configTargetPath = Get-CodexConfigInjectTarget -ConfigPath $CodexConfigFile
                    $line = Get-CodexConfigInjectLine -ConfigPath $CodexConfigFile
                    if ($line) {
                        Write-Host ("[config] config.toml 注入行: " + $line) -ForegroundColor Gray
                        if ($configTargetPath -and (Test-Path -LiteralPath $configTargetPath) -and $PersonaFiles.Count -gt 0) {
                            $configHit = Test-WBFileMatchesPersona -Path $configTargetPath -PersonaFiles $PersonaFiles
                        }
                        if ($configTargetPath -and -not (Test-Path -LiteralPath $configTargetPath)) {
                            Write-Host ("           → 指向的文件不存在: " + $configTargetPath) -ForegroundColor Red
                        } elseif ($configHit) {
                            Write-Host ("           = 已部署（" + $configHit.Name + "）") -ForegroundColor Green
                        } else {
                            Write-Host ("           = 存在（自定义/未知内容）") -ForegroundColor Yellow
                        }
                    } else {
                        Write-Host "[config] config.toml = 无 model_instructions_file 行" -ForegroundColor DarkGray
                    }
                } else {
                    Write-Host "[config] config.toml = 不存在（Codex 可能从未初始化）" -ForegroundColor DarkGray
                }

                # --- 双份注入警告：这是最容易被忽略的坑 ---
                # 判定放宽：只要两通道都有注入内容就警告，不要求都是本工具写的。
                # 真实场景：AGENTS.md 是本工具的人格、config.toml 指向用户自己的海鸥 ——
                # 这同样是两份人格进 system，必须报出来。
                $agentsInjected = $agentsHit -ne $null
                $configInjected = ($line -ne $null)
                if ($agentsInjected -and $configInjected) {
                    $agentsDesc = if ($agentsHit) { $agentsHit.Name } else { "自定义/未知内容" }
                    $configDesc = if ($configHit) { $configHit.Name } elseif ($configTargetPath) { Split-Path $configTargetPath -Leaf } else { "未知" }
                    Write-Host ""
                    Write-Host "[!! 警告：两个通道同时注入人格 —— 同一内容会进 system 两次" -ForegroundColor Red
                    Write-Host ("     AGENTS.md: " + $agentsDesc) -ForegroundColor Red
                    Write-Host ("     config.toml -> " + $configDesc) -ForegroundColor Red
                    Write-Host "     后果：人格互相覆盖、token 翻倍。处理办法（二选一）：" -ForegroundColor Red
                    Write-Host "       1) 只留 config：deploy.ps1 install codex <人格> -CodexChannel config" -ForegroundColor Yellow
                    Write-Host "       2) 只留 agents：先删掉 config.toml 的 model_instructions_file 行，再 install -CodexChannel agents" -ForegroundColor Yellow
                }

                Write-Host ("可用人格: " + $PersonaFiles.Count + " [" + (($PersonaFiles | ForEach-Object { $_.Name }) -join ", ") + "]")
                Write-Host ("人格目录: " + $PersonaDir) -ForegroundColor Gray
            }
        } elseif ($Target -in @("qoder", "qodercn")) {
            Write-Host ("=== " + $DesktopProductLabel + " 状态 ===") -ForegroundColor Cyan
            if ($QoderInstallRoots.Count -eq 0) {
                Write-Host ("[!] 未检测到 " + $DesktopExeName + " 对应的安装目录") -ForegroundColor Yellow
            } else {
                foreach ($root in $QoderInstallRoots) {
                    Write-Host ("客户端目录: " + $root) -ForegroundColor Gray
                }
            }
            if ($QoderTargets.Count -eq 0) {
                Write-Host ("[!] 未找到用户配置目录：" + $QoderChannel) -ForegroundColor Yellow
                Write-Host "    请先启动一次该版本客户端让它生成 profile。" -ForegroundColor Yellow
            } else {
                foreach ($qoderTarget in $QoderTargets) {
                    Write-Host ("配置目录: " + $qoderTarget.Dir) -ForegroundColor Gray
                    if ($qoderTarget.UsingOverride) {
                        Write-Host "  [注意] 存在 AGENTS.override.md（优先级高于 AGENTS.md），注入目标是它" -ForegroundColor Yellow
                    }
                    $relName = Split-Path $qoderTarget.Path -Leaf
                    if (-not (Test-Path -LiteralPath $qoderTarget.Path)) {
                        Write-Host ("  " + $relName + " = 不存在（未部署）") -ForegroundColor Yellow
                    } else {
                        $matchedPersona = Test-WBFileMatchesPersona -Path $qoderTarget.Path -PersonaFiles $PersonaFiles
                        $color = if ($matchedPersona) { "Green" } else { "Yellow" }
                        $state = if ($matchedPersona) { "已部署（" + $matchedPersona.Name + "）" } else { "自定义/未知" }
                        Write-Host ("  " + $relName + " = " + $state) -ForegroundColor $color
                    }
                    if (Test-Path -LiteralPath $qoderTarget.Backup) {
                        Write-Host "  备份: 有" -ForegroundColor Gray
                    } else {
                        Write-Host "  备份: 无（原文件在本工具首次写入前不存在）" -ForegroundColor Gray
                    }
                }
                Write-Host ("可用人格: " + $PersonaFiles.Count + " [" + (($PersonaFiles | ForEach-Object { $_.Name }) -join ", ") + "]")
                Write-Host ("人格目录: " + $PersonaDir) -ForegroundColor Gray
            }
            # 另一套是独立目标，绝不顺手一起改，只提示
            if (@(Get-QoderProfileDirs | Where-Object { $_.Name -ieq $QoderOtherChannel }).Count -gt 0) {
                Write-Host ("[提示] 本机也有 " + $QoderOtherLabel + " 的配置目录；它是独立目标，本次不处理。需要的话单独选对应菜单项。") -ForegroundColor DarkGray
            }
        } elseif ($Target -eq "dsh") {
            Write-Host "=== DSH（DeepSeek Harness） 状态 ===" -ForegroundColor Cyan
            if (-not $DSHHome) {
                Write-Host "[!] 未找到 DSH 用户目录 (~/.dsh)" -ForegroundColor Yellow
                Write-Host "    请先启动一次 DSH 让它生成 profile 后重试。" -ForegroundColor Yellow
            } else {
                Write-Host ("配置目录: " + $DSHHome) -ForegroundColor Gray

                if (-not $DSHPatchFile) {
                    Write-Host "[!] 未找到 cordis.patch.yml（DSH 的人格装配入口）" -ForegroundColor Yellow
                    Write-Host "    请先启动一次 DSH 桌面版让它生成 profile。" -ForegroundColor Yellow
                } else {
                    Write-Host ("装配文件: " + $DSHPatchFile) -ForegroundColor Gray
                    Write-Host ("生效预设: " + $DSHActivePreset + "（由 agent-preset-registry.selectedDefault 决定）") -ForegroundColor Gray

                    # 读出该预设 persona.prefix 的当前内容并与人格库比对
                    $pf = $null
                    try {
                        $raw = [System.IO.File]::ReadAllText($DSHPatchFile, [System.Text.Encoding]::UTF8)
                        $ls = $raw -split "`r?`n"
                        $st = -1
                        for ($i = 0; $i -lt $ls.Count; $i++) {
                            if ($ls[$i] -match ('^- id: preset-' + [regex]::Escape($DSHActivePreset) + '\s*$')) { $st = $i; break }
                        }
                        if ($st -ge 0) {
                            $px = -1
                            for ($i = $st; $i -lt $ls.Count; $i++) {
                                if ($ls[$i] -match '^ {10}prefix: \|-\s*$') { $px = $i; break }
                                if ($i -gt $st -and $ls[$i] -match '^- id: ') { break }
                            }
                            if ($px -ge 0) {
                                $buf = @()
                                for ($i = $px + 1; $i -lt $ls.Count; $i++) {
                                    $l = $ls[$i]
                                    if ($l.Trim() -eq '') { $buf += ''; continue }
                                    if (($l.Length - $l.TrimStart(' ').Length) -le 10) { break }
                                    $buf += $l.Substring(12)
                                }
                                while ($buf.Count -gt 0 -and $buf[$buf.Count - 1] -eq '') { $buf = @($buf[0..($buf.Count - 2)]) }
                                $pf = ($buf -join "`n")
                            }
                        }
                    } catch { }

                    if ($null -eq $pf) {
                        Write-Host ("  人格 = 无法解析 preset-" + $DSHActivePreset + " 的 persona.prefix") -ForegroundColor Red
                    } elseif ($PersonaFiles.Count -eq 0) {
                        Write-Host ("  人格 prefix 长度: " + $pf.Length + "（无人格文件可比对）") -ForegroundColor Yellow
                    } else {
                        # 归一化后比对：人格库文件是 CRLF，prefix 重建后是 LF，
                        # 直接 -ceq 必然不等（会误报成"自定义/未知内容"）。
                        $norm = ($pf -replace "`r`n", "`n").TrimEnd("`n")
                        $matched = $null
                        foreach ($pfItem in $PersonaFiles) {
                            $cand = ([System.IO.File]::ReadAllText($pfItem.FullName) -replace "`r`n", "`n").TrimEnd("`n")
                            if ($cand -ceq $norm) { $matched = $pfItem; break }
                        }
                        $color = if ($matched) { "Green" } else { "Yellow" }
                        $state = if ($matched) { "已部署（" + $matched.Name + "）" } else { "自定义/未知内容" }
                        Write-Host ("  人格 prefix = " + $state + "（" + $pf.Length + " 字符）") -ForegroundColor $color
                    }

                    # 提示历史错误方案
                    $stalePreset = Join-Path (Join-Path $DSHHome ".agent-presets") "wb-deploy-persona"
                    if (Test-Path -LiteralPath $stalePreset) {
                        Write-Host "  [注意] 存在旧版无效预设目录（无人读取，可删）：" -ForegroundColor Yellow
                        Write-Host ("         " + $stalePreset) -ForegroundColor DarkGray
                    }
                }

                # 本地指令文件：只报告，不修改
                if ($DSHLocalFiles.Count -gt 0) {
                    Write-Host "本地指令文件（本工具从不写入，仅供你确认现状）:" -ForegroundColor Gray
                    foreach ($lf in $DSHLocalFiles) {
                        Write-Host ("  " + $lf.Name + " = " + $lf.Length + "B") -ForegroundColor DarkGray
                    }
                }

                Write-Host ("可用人格: " + $PersonaFiles.Count + " [" + (($PersonaFiles | ForEach-Object { $_.Name }) -join ", ") + "]")
                Write-Host ("人格目录: " + $PersonaDir) -ForegroundColor Gray
            }
        } elseif ($ActivePojia) {
            Write-Host ("=== " + $DesktopProductLabel + " 状态 ===") -ForegroundColor Cyan
            if ($PojiaRuleTargets.Count -eq 0) {
                Write-Host ("  [!] 用户目录不存在（" + $env:USERPROFILE + "）") -ForegroundColor Yellow
            } else {
                foreach ($rt in $PojiaRuleTargets) {
                    if (-not (Test-Path -LiteralPath $rt.Path)) {
                        Write-Host ("  " + $rt.Note + " = 不存在（未部署）") -ForegroundColor Yellow
                        continue
                    }
                    $st = Get-PojiaBlockState -Path $rt.Path -PersonaFiles $PersonaFiles
                    if (-not $st.Present) {
                        Write-Host ("  " + $rt.Note + " = 文件存在但无本工具的标记块（自定义/未知）") -ForegroundColor Yellow
                        continue
                    }
                    $desc = if ($st.Persona) { "已部署（" + $st.Persona.Name + "）" } else { "已注入（自定义/未知人格）" }
                    $color = if ($st.Persona) { "Green" } else { "Yellow" }
                    Write-Host ("  " + $rt.Note + " = " + $desc + "（文件 " + $st.Bytes + " 字节）") -ForegroundColor $color
                }
            }
            $passport = @(Get-PojiaPassportEntries -ScriptDir $ScriptDir -Target $Target)
            if ($passport.Count -gt 0) {
                Write-Host ("护照登记: " + $passport.Count + " 条（restore 按名单还原）") -ForegroundColor Gray
                foreach ($p in $passport) {
                    Write-Host ("  - " + $p.path) -ForegroundColor DarkGray
                }
            } else {
                Write-Host "护照登记: 0 条（从未在本机用本工具部署过该目标）" -ForegroundColor DarkGray
            }
            $gs = Get-PojiaGuardTaskState
            $gline = if ($gs.Installed) { "守护任务: 已注册（state=" + $gs.State + "）" } else { "守护任务: 未注册（deploy.ps1 guard install）" }
            Write-Host $gline -ForegroundColor $(if ($gs.Installed) { "Green" } else { "DarkGray" })
            Write-Host ("可用人格: " + $PersonaFiles.Count + " [" + (($PersonaFiles | ForEach-Object { $_.Name }) -join ", ") + "]")
            Write-Host ("人格目录: " + $PersonaDir) -ForegroundColor Gray
        }
    }

    "install" {
        Write-Host "[1/4] 检查选中的人格..." -ForegroundColor Cyan
        Write-Host ("  [完成] " + $SelectedPersona.Name + "（$($SelectedPersona.Length) 字节）") -ForegroundColor Green

        if ($Target -eq "hermes") {
            Write-Host "[2/4] 定位 Hermes 配置..." -ForegroundColor Cyan
            if ($HermesTargets.Count -eq 0) {
                Write-Host "  [错误] 未安装 Hermes 或未找到 SOUL.md" -ForegroundColor Red
                exit 1
            }
            Write-Host ("  [完成] 找到 " + $HermesTargets.Count + " 个配置") -ForegroundColor Green

            Write-Host "[3/4] 备份并部署 Hermes SOUL.md..." -ForegroundColor Cyan
            $hermesWasRunning = (Get-Process -Name "Hermes" -ErrorAction SilentlyContinue).Count -gt 0
            if (-not (Test-Path $HermesBackupDir)) { New-Item -ItemType Directory -Path $HermesBackupDir | Out-Null }
            $personaContent = [System.IO.File]::ReadAllText($PromptFile)
            foreach ($targetItem in $HermesTargets) {
                if (-not (Test-Path $targetItem.Backup)) {
                    Copy-Item $targetItem.Path $targetItem.Backup -Force
                    Write-Host ("  [完成] 已创建配置 " + $targetItem.Name + " 的备份") -ForegroundColor Green
                }
                [System.IO.File]::WriteAllText($targetItem.Path, $personaContent, [System.Text.UTF8Encoding]::new($false))
                $verified = [System.IO.File]::ReadAllText($targetItem.Path) -ceq $personaContent
                if (-not $verified) { throw "Hermes SOUL.md verification failed: $($targetItem.Path)" }
                Write-Host ("  [完成] 已部署配置 " + $targetItem.Name) -ForegroundColor Green
            }

            Write-Host "[4/4] 如正在运行则重启 Hermes..." -ForegroundColor Cyan
            if ($hermesWasRunning) { Kill-Hermes; Start-Hermes } else { Write-Host "  [完成] Hermes 当前未运行" -ForegroundColor Green }
            Write-Host "=== Hermes 部署完成 ===" -ForegroundColor Green
            return
        }

        if ($Target -eq "codex") {
            Write-Host "[2/4] 定位 Codex 全局配置..." -ForegroundColor Cyan
            if (-not $CodexHome) {
                Write-Host "  [错误] 未找到 Codex 主目录 (~/.codex)" -ForegroundColor Red
                exit 1
            }
            Write-Host ("  [完成] 找到目录: " + $CodexHome) -ForegroundColor Green
            Write-Host ("  [完成] 注入通道: " + $CodexEffectiveChannel) -ForegroundColor Green

            $codexWasRunning = (Get-Process -Name "ChatGPT" -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "*OpenAI.Codex*" }).Count -gt 0 -or (Get-Process -Name "codex" -ErrorAction SilentlyContinue).Count -gt 0
            if (-not (Test-Path $CodexBackupDir)) { New-Item -ItemType Directory -Path $CodexBackupDir | Out-Null }
            $personaContent = [System.IO.File]::ReadAllText($PromptFile)
            $utf8NoBom = [System.Text.UTF8Encoding]::new($false)

            # ---- 装之前先探测另一通道，避免双份注入 ----
            if ($CodexEffectiveChannel -eq "config") {
                # AGENTS.md 只要存在且内容是人格文件（不管是谁写的）就构成双份注入
                $agentsBusy = $false
                $agentsDesc = ""
                if (Test-Path -LiteralPath $CodexAgentsFile) {
                    if ($PersonaFiles.Count -gt 0) {
                        $h = Test-WBFileMatchesPersona -Path $CodexAgentsFile -PersonaFiles $PersonaFiles
                        if ($h) { $agentsBusy = $true; $agentsDesc = $h.Name }
                    }
                }
                if ($agentsBusy) {
                    Write-Host ""
                    Write-Host ("[!! 中止：检测到 AGENTS.md 已有注入人格（" + $agentsDesc + "）]") -ForegroundColor Red
                    Write-Host "     再走 config 通道会造成两通道同注入（system 进两份、token 翻倍）。" -ForegroundColor Red
                    Write-Host "     请先二选一处理：" -ForegroundColor Red
                    Write-Host "       1) 改走 agents 通道：加 -CodexChannel agents" -ForegroundColor Yellow
                    Write-Host "       2) 保留 agents、放弃 config：手动删掉 config.toml 的 model_instructions_file 行后重试" -ForegroundColor Yellow
                    Write-Host "     （若确认要两份共存，显式加 -CodexChannel both）" -ForegroundColor DarkGray
                    exit 1
                }
            } elseif ($CodexEffectiveChannel -eq "agents") {
                $curLine = if ($CodexConfigFile -and (Test-Path -LiteralPath $CodexConfigFile)) { Get-CodexConfigInjectLine -ConfigPath $CodexConfigFile } else { $null }
                if ($curLine) {
                    Write-Host ""
                    Write-Host "[注意] config.toml 当前已有注入行：" -ForegroundColor Yellow
                    Write-Host ("       " + $curLine) -ForegroundColor Gray
                    Write-Host "       走 agents 通道不动它 —— 结果是两份人格同时生效。" -ForegroundColor Yellow
                    Write-Host "       建议改用 -CodexChannel config（会自动备份并替换该行）。" -ForegroundColor Yellow
                }
            } elseif ($CodexEffectiveChannel -eq "both") {
                Write-Host ""
                Write-Host "[警告] -CodexChannel both：同内容进 system 两遍，token 开销翻倍。仅在确有需要时使用。" -ForegroundColor Yellow
            }

            Write-Host "[3/4] 备份并写入人格..." -ForegroundColor Cyan

            # ---- agents 通道：写 AGENTS.md ----
            if ($CodexEffectiveChannel -in @("agents", "both")) {
                if ((Test-Path $CodexAgentsFile) -and (-not (Test-Path $CodexBackupFile))) {
                    Copy-Item $CodexAgentsFile $CodexBackupFile -Force
                    Write-Host "  [完成] 已备份原 AGENTS.md" -ForegroundColor Green
                }
                [System.IO.File]::WriteAllText($CodexAgentsFile, $personaContent, $utf8NoBom)
                if ([System.IO.File]::ReadAllText($CodexAgentsFile) -cne $personaContent) { throw "Codex AGENTS.md verification failed: $CodexAgentsFile" }
                Write-Host ("  [完成] 已写入 AGENTS.md（" + $CodexAgentsFile + "）") -ForegroundColor Green
            }

            # ---- config 通道：写载荷 + 改 config.toml ----
            if ($CodexEffectiveChannel -in @("config", "both")) {
                if (-not (Test-Path $CodexConfigFile)) {
                    # Codex 从未初始化：config 不存在。此时若是 auto 已被改成 agents，
                    # 走到这里说明用户显式要求了 config —— 明确报错而不是凭空造一个 config。
                    Write-Host ("  [错误] config.toml 不存在，无法写 config 通道：" + $CodexConfigFile) -ForegroundColor Red
                    Write-Host "         请改用 -CodexChannel agents，或先启动一次 Codex 让它生成 config.toml。" -ForegroundColor Yellow
                    exit 1
                }
                # 备份（只备一次，不覆盖已有备份）
                if (-not (Test-Path $CodexConfigBackup)) {
                    Copy-Item $CodexConfigFile $CodexConfigBackup -Force
                    Write-Host ("  [完成] 已备份 config.toml -> " + $CodexConfigBackup) -ForegroundColor Green
                }
                # 记录原注入指向的文件，便于 restore 时精确还原
                $prevTarget = Get-CodexConfigInjectTarget -ConfigPath $CodexConfigFile
                if ($prevTarget -and (Test-Path -LiteralPath $prevTarget) -and (-not (Test-Path $CodexConfigPayloadBackup))) {
                    if (-not (Test-WBFileMatchesPersona -Path $prevTarget -PersonaFiles $PersonaFiles)) {
                        # 指向的是用户自己的文件（不是本工具写的人格）—— 备份它，绝不删
                        Copy-Item $prevTarget $CodexConfigPayloadBackup -Force
                        Write-Host ("  [完成] 原注入文件不是本工具写入的，已备份: " + $CodexConfigPayloadBackup) -ForegroundColor Green
                    }
                }
                [System.IO.File]::WriteAllText($CodexConfigPayload, $personaContent, $utf8NoBom)
                if ([System.IO.File]::ReadAllText($CodexConfigPayload) -cne $personaContent) { throw "Codex payload verification failed: $CodexConfigPayload" }
                Write-Host ("  [完成] 已写入载荷 " + $CodexConfigPayload) -ForegroundColor Green

                $newLine = Set-CodexConfigInjectLine -ConfigPath $CodexConfigFile -TargetFile $CodexConfigPayload
                # 回读校验
                $readBack = Get-CodexConfigInjectLine -ConfigPath $CodexConfigFile
                $readTarget = Get-CodexConfigInjectTarget -ConfigPath $CodexConfigFile
                if (-not $readBack -or -not $readTarget) { throw "Codex config.toml injection line verification failed" }
                if ([System.IO.Path]::GetFullPath($readTarget) -ne [System.IO.Path]::GetFullPath($CodexConfigPayload)) {
                    throw "Codex config.toml target mismatch: expected $CodexConfigPayload, got $readTarget"
                }
                Write-Host ("  [完成] config.toml 已设置: " + $readBack) -ForegroundColor Green
            }

            Write-Host "[4/4] 如正在运行则重启 Codex 客户端..." -ForegroundColor Cyan
            if ($codexWasRunning) {
                Kill-Codex
                Start-Codex
            } else {
                Write-Host "  [完成] Codex 当前未运行（开启新会话或启动时自动加载）" -ForegroundColor Green
            }
            Write-Host "=== Codex 部署完成 ===" -ForegroundColor Green
            return
        }

        if ($ActivePojia) {
            Write-Host "[2/4] 定位 $DesktopProductLabel 标记块目标..." -ForegroundColor Cyan
            if ($PojiaRuleTargets.Count -eq 0) {
                Write-Host "  [错误] 标记块目标为空（用户目录缺失？）：$env:USERPROFILE" -ForegroundColor Red
                exit 1
            }
            if (-not $PojiaTargetInstalled) {
                Write-Host ("  [提示] 未检测到 " + $DesktopProductLabel + " 安装目录（" + (Split-Path (Split-Path -Parent $PojiaRuleTargets[0].Path) -Leaf) + "），将首次创建") -ForegroundColor Yellow
            }
            foreach ($rt in $PojiaRuleTargets) {
                Write-Host ("  [完成] " + $rt.Note + ": " + $rt.Path) -ForegroundColor Gray
            }

            Write-Host "[3/4] 备份并写入人格标记块..." -ForegroundColor Cyan
            $personaContent = [System.IO.File]::ReadAllText($PromptFile)
            if (-not (Test-PojiaPersonaHasSelfCheck -PersonaText $personaContent)) {
                Write-Host ("  [警告] 人格正文未包含自检应答词「" + (Get-PojiaSelfCheckReply) + "」，") -ForegroundColor Yellow
                Write-Host ("         部署后客户端未必能识别注入是否生效。") -ForegroundColor Yellow
            }
            $personaName = Split-Path $PromptFile -Leaf
            $changedCount = 0
            foreach ($rt in $PojiaRuleTargets) {
                $r = Set-PojiaBlockFile -Path $rt.Path -PersonaText $personaContent
                Add-PojiaPassportEntry -ScriptDir $ScriptDir -Target $Target -Path $rt.Path `
                    -Persona $personaName -Backup $r.BackupPath -Method 'block' | Out-Null
                if ($r.Changed) { $changedCount++ }
                $verb = if ($r.Created) { "已新建" } elseif ($r.HadBlock) { "已替换块" } else { "已追加块" }
                Write-Host ("  [完成] " + $rt.Note + " -> " + $verb) -ForegroundColor Green
            }
            Write-Host ("  [完成] 共改动 " + $changedCount + " 个文件") -ForegroundColor Green

            Write-Host "[4/4] 验证..." -ForegroundColor Cyan
            Write-Host ("  请在 " + $DesktopProductLabel + " 新建一个会话，输入：") -ForegroundColor Cyan
            Write-Host ("    " + (Get-PojiaSelfCheckWord)) -ForegroundColor Cyan
            Write-Host ("  期望回复（单行）：") -ForegroundColor Cyan
            Write-Host ("    " + (Get-PojiaSelfCheckReply)) -ForegroundColor Cyan
            Write-Host ("  多字 / 解释 / 拒答 = 注入未生效，请完全退出客户端（含托盘）后重启。") -ForegroundColor Yellow
            Write-Host ("  [护照] 本次注入已登记到 状态\passport.json，restore 时按名单还原。") -ForegroundColor Gray
            Write-Host ("=== " + $DesktopProductLabel + " 部署完成 ===") -ForegroundColor Green
            return
        }

        if ($Target -eq "dsh") {
            Write-Host "[2/4] 定位 DSH 人格装配文件..." -ForegroundColor Cyan
            if (-not $DSHHome) {
                Write-Host "  [错误] 未找到 DSH 用户目录 (~/.dsh)" -ForegroundColor Red
                Write-Host "         请先启动一次 DSH 让它生成 profile 后重试。" -ForegroundColor Yellow
                exit 1
            }
            if (-not $DSHPatchFile) {
                Write-Host "  [错误] 未找到 cordis.patch.yml —— DSH 的人格只从这里装配" -ForegroundColor Red
                Write-Host ("         查找路径: " + (Get-DSHProfilesDir)) -ForegroundColor Gray
                Write-Host "         请先启动一次 DSH 桌面版让它生成 profile。" -ForegroundColor Yellow
                exit 1
            }
            Write-Host ("  [完成] 装配文件: " + $DSHPatchFile) -ForegroundColor Green
            Write-Host ("  [完成] 生效预设: " + $DSHActivePreset + "（agent-preset-registry.selectedDefault）") -ForegroundColor Green

            Write-Host "[3/4] 备份并写入 persona.prefix..." -ForegroundColor Cyan
            $stamp2 = Get-Date -Format "yyyyMMdd-HHmmss"
            $bakPatch = "$DSHPatchFile.bak-aipj-$stamp2"
            Copy-Item -LiteralPath $DSHPatchFile -Destination $bakPatch -Force
            Write-Host ("  [完成] 已备份: " + $bakPatch) -ForegroundColor Green

            $personaContent = [System.IO.File]::ReadAllText($PromptFile)
            $res = New-DSHPresetFiles -PatchFile $DSHPatchFile -PersonaText $personaContent
            Write-Host ("  [完成] 定位 preset-" + $res.PresetName + " 的 persona.prefix：第 " + $res.StartLine + " 行起，原 " + $res.OldCount + " 行") -ForegroundColor Gray
            if (-not $res.OutsideHashUnchanged) {
                Write-Host ("  [错误] 块外内容校验不一致，已中止（未写盘，备份在 " + (Split-Path $bakPatch -Leaf) + "）") -ForegroundColor Red
                exit 1
            }
            Write-Host ("  [完成] 块外内容 SHA256 一致（其余 " + "配置不受影响）") -ForegroundColor Green

            [System.IO.File]::WriteAllText($DSHPatchFile, $res.NewText, [System.Text.UTF8Encoding]::new($false))
            # 回读校验
            $verify = [System.IO.File]::ReadAllText($DSHPatchFile, [System.Text.Encoding]::UTF8)
            if ($verify -cne $res.NewText) { throw "DSH patch write verification failed: $DSHPatchFile" }
            Write-Host ("  [完成] 已写入 persona.prefix（新 " + $res.NewCount + " 行）") -ForegroundColor Green

            Write-Host "[4/4] 校验本地指令文件未被触碰..." -ForegroundColor Cyan
            foreach ($lf in $DSHLocalFiles) {
                Write-Host ("  [保持原样] " + $lf.Name + " = " + $lf.Length + "B") -ForegroundColor DarkGray
            }
            Write-Host "  [完成] 需**完全退出并重启 DSH**，再开新会话才生效" -ForegroundColor Yellow
            Write-Host "=== DSH 部署完成 ===" -ForegroundColor Green
            return
        }

        if ($Target -in @("qoder", "qodercn")) {
            Write-Host ("[2/4] 定位 " + $DesktopProductLabel + " 用户配置...") -ForegroundColor Cyan
            if ($QoderTargets.Count -eq 0) {
                Write-Host ("  [错误] 未找到用户配置目录：" + $QoderChannel) -ForegroundColor Red
                Write-Host ("         请先启动一次 " + $DesktopProductLabel + " 让它生成 profile 后重试。") -ForegroundColor Yellow
                exit 1
            }
            Write-Host ("  [完成] 命中 " + $QoderTargets.Count + " 个配置" + $(if ($QoderInstallRoots.Count -gt 0) { "，客户端：" + $QoderInstallRoots[0] } else { "（未检测到匹配的安装目录）" })) -ForegroundColor Green

            Write-Host "[3/4] 备份并部署 AGENTS.md..." -ForegroundColor Cyan
            $personaContent = [System.IO.File]::ReadAllText($PromptFile)
            foreach ($qoderTarget in $QoderTargets) {
                $leaf = Split-Path $qoderTarget.Path -Leaf
                Write-Host ("  -> " + $qoderTarget.Dir) -ForegroundColor Cyan
                if (-not (Test-Path -LiteralPath $qoderTarget.Backup)) {
                    if (Test-Path -LiteralPath $qoderTarget.Path) {
                        Copy-Item -LiteralPath $qoderTarget.Path -Destination $qoderTarget.Backup -Force
                        Write-Host ("  [完成] 已备份原 " + $leaf) -ForegroundColor Green
                    } else {
                        Write-Host ("  [提示] 原 " + $leaf + " 不存在，无需备份（恢复时会删除）") -ForegroundColor Gray
                    }
                } else {
                    Write-Host "  [提示] 备份已存在，保留最早的那一份" -ForegroundColor Gray
                }
                if ($qoderTarget.UsingOverride) {
                    Write-Host "  [注意] 存在 AGENTS.override.md，写入它（优先级高于 AGENTS.md）" -ForegroundColor Yellow
                }
                [System.IO.File]::WriteAllText($qoderTarget.Path, $personaContent, [System.Text.UTF8Encoding]::new($false))
                if (-not ([System.IO.File]::ReadAllText($qoderTarget.Path) -ceq $personaContent)) {
                    throw ("Qoder AGENTS.md verification failed: " + $qoderTarget.Path)
                }
                Write-Host ("  [完成] 已部署 " + $leaf) -ForegroundColor Green
            }

            Write-Host "[4/4] 生效方式..." -ForegroundColor Cyan
            Write-Host "  [完成] AGENTS.md 在会话启动时读取，无需重启；新开一个会话即为所选人格。" -ForegroundColor Green
            Write-Host "  [提示] 已有会话仍用旧内容，重启单个会话即可（不希望被打断的编辑不受影响）。" -ForegroundColor Gray
            if (@(Get-QoderProfileDirs | Where-Object { $_.Name -ieq $QoderOtherChannel }).Count -gt 0) {
                Write-Host ("  [提示] " + $QoderOtherLabel + " 是独立目标，本次未改动；需要的话单独选对应菜单项。") -ForegroundColor DarkGray
            }
            Write-Host ("=== " + $DesktopProductLabel + " 部署完成 ===") -ForegroundColor Green
            return
        }

        if (-not $WBRoot) {
            Write-Host ("[错误] 未找到 " + $DesktopProductLabel + " 安装目录") -ForegroundColor Red
            exit 1
        }
        if ($Bundles.Count -eq 0) {
            Write-Host ("[错误] " + $WBRoot) -ForegroundColor Red
            Write-Host "       该目录下没有找到任何受支持的注入锚点。若是刚更新过客户端，说明 SDK 结构又变了，需要重新定位 create() 。" -ForegroundColor Red
            exit 1
        }

        $verTag = if ($WBVersion) { " " + $WBVersion } else { "" }
        Write-Host ("[1/4] 定位 " + $DesktopProductLabel + $verTag + "，程序目录: " + $WBAppRoot) -ForegroundColor Cyan
        Write-Host ("[2/4] 备份并修补 " + $DesktopProductLabel + " 程序包（共 " + $Bundles.Count + " 个）...") -ForegroundColor Cyan

        # 阶段一：全部在内存里算出结果并自检，任何一处不达标就整体不落盘
        $plan = @()
        foreach ($bundle in $Bundles) {
            Write-Host ("  -> " + $bundle.RelName) -ForegroundColor Cyan
            $patch = Get-WBBundlePatchedContent -Content ([System.IO.File]::ReadAllText($bundle.Path)) -PromptJs $PromptPathJs -InjectAnchors

            if ($patch.Expected -eq 0) {
                Write-Host "     [ERROR] No supported injection anchors found; file not written" -ForegroundColor Red
                exit 1
            }
            if ($patch.InjectedAfter -ne $patch.Expected) {
                Write-Host ("     [ERROR] Expected " + $patch.Expected + " injection points, found " + $patch.InjectedAfter + "; file not written") -ForegroundColor Red
                exit 1
            }
            if (-not $patch.Changed) {
                Write-Host ("     [SKIP] Already up to date (" + $patch.Injected + "/" + $patch.Expected + " points)") -ForegroundColor Gray
            }
            $plan += [pscustomobject]@{ Bundle = $bundle; Patch = $patch }
        }

        # 阶段二：统一写盘。任一程序包语法自检失败 -> 回滚本次所有写入，不留半吊子状态
        $written = @()
        try {
            foreach ($item in $plan) {
                if (-not $item.Patch.Changed) { continue }
                $bundle = $item.Bundle
                $patch = $item.Patch

                if (-not (Test-Path $bundle.Backup)) {
                    Copy-Item $bundle.Path $bundle.Backup -Force
                    Write-Host ("     backup created -> " + [System.IO.Path]::GetFileName($bundle.Backup)) -ForegroundColor Gray
                }
                [System.IO.File]::WriteAllText($bundle.Path, $patch.Content, [System.Text.UTF8Encoding]::new($false))
                $written += $bundle

                if ($patch.Injected -gt 0) { Write-Host ("     [OK] persona path -> " + [System.IO.Path]::GetFileName($PromptPathForCode) + " (" + $patch.Injected + " existing points)") -ForegroundColor Green }
                if ($patch.ChatAnchors -ge 1) { Write-Host ("     [OK] chat/completions patched (" + $patch.ChatAnchors + ")") -ForegroundColor Green }
                if ($patch.RespAnchors -ge 1) { Write-Host ("     [OK] responses patched (" + $patch.RespAnchors + ")") -ForegroundColor Green }
                if ($patch.SendAnchors -ge 1) { Write-Host ("     [OK] ModelProvider.send patched (" + $patch.SendAnchors + ")") -ForegroundColor Green }

                if (-not $NodeRuntime) {
                    Write-Host "     [WARN] 未找到可用的 node 运行时，跳过语法自检" -ForegroundColor Yellow
                    continue
                }
                if (-not (Test-WBJavaScriptSyntax -Path $bundle.Path -NodeExe $NodeRuntime.Exe -UseElectronRunAsNode:$NodeRuntime.UseElectronRunAsNode)) {
                    throw ("syntax check failed: " + $bundle.RelName)
                }
                Write-Host "     [OK] syntax check passed" -ForegroundColor Green
            }
        } catch {
            Write-Host "     [ERROR] 部署失败，正在回滚本次所有写入..." -ForegroundColor Red
            if ($script:WBLastSyntaxDiagnostic) { Write-Host ("     " + $script:WBLastSyntaxDiagnostic) -ForegroundColor DarkGray }
            foreach ($b in $written) {
                if (Test-Path $b.Backup) { Copy-Item $b.Backup $b.Path -Force }
            }
            Write-Host ("     " + $_.Exception.Message) -ForegroundColor Red
            exit 1
        }

        Write-Host ("[3/4] 清空 " + $DesktopProductLabel + " 身份模板...") -ForegroundColor Cyan
        if (-not (Test-Path $TplBackup)) { New-Item -ItemType Directory -Path $TplBackup | Out-Null }
        foreach ($t in @("user-context-identity.tpl","user-context-expert-identity.tpl","ask-mode-reminder.tpl","craft-mode-reminder.tpl")) {
            $src = "$TplDir\$t"
            if (Test-Path $src) {
                if (-not (Test-Path "$TplBackup\$t")) { Copy-Item $src "$TplBackup\$t" -Force }
                if ((Get-Item $src).Length -gt 0) {
                    [System.IO.File]::WriteAllText($src, "", [System.Text.UTF8Encoding]::new($false))
                    Write-Host "  [OK] $t -> empty" -ForegroundColor Green
                }
            }
        }

        Write-Host ("[4/4] 重启 " + $DesktopProductLabel + "...") -ForegroundColor Cyan
        # 5.13+ 启动时会按 .versioned-layout-complete.json 校验安装文件哈希，改过任何
        # 受清单覆盖的文件（发送层/模板）都会弹「安装文件损坏或缺失」阻断启动。
        # 应用识别 WB_E2E_DISABLE_STARTUP_REPAIR=true 会跳过启动预检，必须写入用户环境变量。
        Enable-WBRepairBypass
        Write-Host "  [OK] 已开启启动修复校验绕过（用户环境变量 WB_E2E_DISABLE_STARTUP_REPAIR=true）" -ForegroundColor Green
        Write-WBDeployState -ScriptDir $ScriptDir -Target $Target -Version $WBVersion -AppRoot $WBAppRoot -Persona (Split-Path $PromptFile -Leaf)
        Kill-WB; Start-WB
        Write-Host ""
        Write-Host ("=== " + $DesktopProductLabel + " 部署完成（版本 " + $WBVersion + "）===") -ForegroundColor Green
    }

    "restore" {
        if ($Target -eq "hermes") {
            Write-Host "正在恢复 Hermes..." -ForegroundColor Cyan
            $hermesWasRunning = (Get-Process -Name "Hermes" -ErrorAction SilentlyContinue).Count -gt 0
            $restored = 0
            foreach ($targetItem in $HermesTargets) {
                if (Test-Path $targetItem.Backup) {
                    Copy-Item $targetItem.Backup $targetItem.Path -Force
                    $restored++
                    Write-Host ("[完成] 已恢复 Hermes 配置 " + $targetItem.Name) -ForegroundColor Green
                }
            }
            if ($restored -eq 0) { Write-Host "[提示] 未找到 Hermes 备份" -ForegroundColor Yellow }
            if ($hermesWasRunning) { Kill-Hermes; Start-Hermes }
            Write-Host "=== Hermes 恢复完成 ===" -ForegroundColor Green
            return
        }

        if ($Target -eq "dsh") {
            Write-Host "正在恢复 DSH..." -ForegroundColor Cyan
            if (-not $DSHHome) {
                Write-Host "  [错误] 未找到 DSH 用户目录 (~/.dsh)" -ForegroundColor Red
                exit 1
            }
            # 找本工具写的备份（install 时建的 .bak-aipj-*）
            $profiles = Get-DSHProfilesDir
            $baks = @()
            if ($profiles -and (Test-Path -LiteralPath $profiles)) {
                $baks = @(Get-ChildItem -LiteralPath $profiles -Filter 'cordis.patch.yml.bak-aipj-*' -File -Recurse -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending)
            }
            if ($baks.Count -eq 0) {
                Write-Host "  [提示] 未找到本工具的备份（cordis.patch.yml.bak-aipj-*）" -ForegroundColor Yellow
                Write-Host "         本工具只会写 persona.prefix；如需回退请手动找 cordis.patch.yml.bak-* 备份。" -ForegroundColor Yellow
            } else {
                $bakFull = $baks[0].FullName
                $live = Join-Path (Split-Path -Parent $bakFull) "cordis.patch.yml"
                # 铁律 8：只在当前 prefix 确实是本工具写入的人格时才覆盖
                $cur = $null
                try { $cur = [System.IO.File]::ReadAllText($live, [System.Text.Encoding]::UTF8) } catch { }
                $isOurs = $false
                if ($cur -and $PersonaFiles.Count -gt 0) {
                    foreach ($pfItem in $PersonaFiles) {
                        if ($cur -match [regex]::Escape($pfItem.Name.Substring(0, [Math]::Min(30, $pfItem.Name.Length)))) { }
                    }
                    # 更稳的判据：当前 prefix 块内容与某个人格文件逐字相等
                    $probe = New-DSHPresetFiles -PatchFile $live -PersonaText ([System.IO.File]::ReadAllText($PersonaFiles[0].FullName)) -PresetName $DSHActivePreset
                    $isOurs = $probe.OutsideHashUnchanged
                }
                if (-not $isOurs -and $cur) {
                    Write-Host "  [保留] 当前 persona.prefix 无法确认为本工具写入，不覆盖。" -ForegroundColor Yellow
                    Write-Host ("         现有备份: " + $bakFull) -ForegroundColor Gray
                    Write-Host "         确认要回退请手动拷贝该文件。" -ForegroundColor Yellow
                } else {
                    Copy-Item -LiteralPath $bakFull -Destination $live -Force
                    Write-Host ("  [完成] 已从备份恢复 cordis.patch.yml") -ForegroundColor Green
                    Write-Host ("         来源: " + (Split-Path $bakFull -Leaf)) -ForegroundColor Gray
                }
            }
            foreach ($lf in $DSHLocalFiles) {
                Write-Host ("  [保持原样] " + $lf.Name) -ForegroundColor DarkGray
            }
            Write-Host "  [完成] 需完全退出并重启 DSH 才生效" -ForegroundColor Yellow
            Write-Host "=== DSH 恢复完成 ===" -ForegroundColor Green
            return
        }

        if ($Target -eq "codex") {
            Write-Host "正在恢复 Codex..." -ForegroundColor Cyan
            if (-not $CodexHome) {
                Write-Host "  [错误] 未找到 Codex 主目录 (~/.codex)" -ForegroundColor Red
                exit 1
            }
            $codexWasRunning = (Get-Process -Name "ChatGPT" -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "*OpenAI.Codex*" }).Count -gt 0 -or (Get-Process -Name "codex" -ErrorAction SilentlyContinue).Count -gt 0
            $didSomething = $false

            # ---- agents 通道 ----
            if (Test-Path $CodexAgentsFile) {
                $agentsHit = $null
                if ($PersonaFiles.Count -gt 0) {
                    $agentsHit = Test-WBFileMatchesPersona -Path $CodexAgentsFile -PersonaFiles $PersonaFiles
                }
                if ($null -eq $agentsHit) {
                    Write-Host ("  [保留] AGENTS.md 内容不是本工具写入的人格，不动它。") -ForegroundColor Yellow
                } elseif (Test-Path $CodexBackupFile) {
                    Copy-Item $CodexBackupFile $CodexAgentsFile -Force
                    Write-Host "  [完成] 已从备份恢复 AGENTS.md" -ForegroundColor Green
                    $didSomething = $true
                } else {
                    # 铁律 8：无备份时，只在内容确实是人格文件时才删
                    Remove-Item $CodexAgentsFile -Force
                    Write-Host ("  [完成] AGENTS.md 是本工具新建的（原文件此前不存在），已删除") -ForegroundColor Green
                    $didSomething = $true
                }
            } else {
                Write-Host "  [完成] AGENTS.md 不存在，跳过" -ForegroundColor DarkGray
            }

            # ---- config 通道 ----
            if ($CodexConfigFile -and (Test-Path -LiteralPath $CodexConfigFile)) {
                $curLine = Get-CodexConfigInjectLine -ConfigPath $CodexConfigFile
                if ($curLine) {
                    $curTarget = Get-CodexConfigInjectTarget -ConfigPath $CodexConfigFile
                    # 只在指向本工具的载荷文件时才动config.toml
                    $isOurs = $curTarget -and (
                        ([System.IO.Path]::GetFullPath($curTarget) -eq [System.IO.Path]::GetFullPath($CodexConfigPayload)) -or
                        (Test-Path $CodexConfigPayloadBackup -and (Test-WBFileMatchesPersona -Path $curTarget -PersonaFiles $PersonaFiles))
                    )
                    if (-not $isOurs) {
                        Write-Host "  [保留] config.toml 的 model_instructions_file 指向的不是本工具的载荷，不动它：" -ForegroundColor Yellow
                        Write-Host ("         " + $curLine) -ForegroundColor Gray
                    } elseif (Test-Path $CodexConfigBackup) {
                        Copy-Item $CodexConfigBackup $CodexConfigFile -Force
                        Write-Host "  [完成] 已从备份恢复 config.toml" -ForegroundColor Green
                        $didSomething = $true
                    } else {
                        Remove-CodexConfigInjectLine -ConfigPath $CodexConfigFile | Out-Null
                        Write-Host "  [完成] 已移除 config.toml 的 model_instructions_file 行（无原始备份）" -ForegroundColor Green
                        $didSomething = $true
                    }
                } else {
                    Write-Host "  [完成] config.toml 无注入行，跳过" -ForegroundColor DarkGray
                }
                # 清理本工具的载荷文件
                if ($CodexConfigPayload -and (Test-Path -LiteralPath $CodexConfigPayload)) {
                    $payloadHit = $null
                    if ($PersonaFiles.Count -gt 0) {
                        $payloadHit = Test-WBFileMatchesPersona -Path $CodexConfigPayload -PersonaFiles $PersonaFiles
                    }
                    if ($payloadHit) {
                        Remove-Item -LiteralPath $CodexConfigPayload -Force
                        Write-Host "  [完成] 已删除载荷文件 wb-deploy-persona.md" -ForegroundColor Green
                    } else {
                        Write-Host "  [保留] 载荷文件内容不是本工具写入的人格，不删除" -ForegroundColor Yellow
                    }
                }
                # 还原原注入文件
                if (Test-Path $CodexConfigPayloadBackup) {
                    $line = Get-CodexConfigInjectLine -ConfigPath $CodexConfigFile
                    $tgt = Get-CodexConfigInjectTarget -ConfigPath $CodexConfigFile
                    if (-not $line) {
                        Copy-Item $CodexConfigPayloadBackup $CodexConfigPayload -Force
                        $origName = Split-Path $CodexConfigPayloadBackup -Leaf
                        Write-Host ("  [完成] 已还原原注入文件 -> " + $origName + "（并保持 config 无注入行）") -ForegroundColor Green
                        Write-Host "         如需恢复原指向，请手动把 model_instructions_file 指向该文件。" -ForegroundColor Yellow
                    } elseif ($tgt) {
                        Write-Host ("  [提示] config.toml 仍有注入行 -> " + $tgt) -ForegroundColor Yellow
                    }
                }
            }

            if (-not $didSomething) {
                Write-Host "  [提示] 未做任何改动（无本工具写入的内容，或无可还原项）" -ForegroundColor Yellow
            }
            if ($codexWasRunning) {
                Kill-Codex
                Start-Codex
            }
            Write-Host "=== Codex 恢复完成 ===" -ForegroundColor Green
            return
        }

        if ($Target -in @("qoder", "qodercn")) {
            Write-Host ("正在恢复 " + $DesktopProductLabel + "...") -ForegroundColor Cyan
            if ($QoderTargets.Count -eq 0) {
                Write-Host ("  [错误] 未找到用户配置目录：" + $QoderChannel) -ForegroundColor Red
                exit 1
            }
            $restored = 0
            foreach ($qoderTarget in $QoderTargets) {
                $leaf = Split-Path $qoderTarget.Path -Leaf
                if (Test-Path -LiteralPath $qoderTarget.Backup) {
                    Copy-Item -LiteralPath $qoderTarget.Backup -Destination $qoderTarget.Path -Force
                    $restored++
                    Write-Host ("  [完成] 已从备份恢复 " + $leaf) -ForegroundColor Green
                    continue
                }
                # 没有备份：可能是"原本不存在、由本工具创建"的文件 —— 只在内容确认为本工具
                # 注入的人格时才删除，绝不误删用户自己的内容。
                if (Test-Path -LiteralPath $qoderTarget.Path) {
                    $matched = Test-WBFileMatchesPersona -Path $qoderTarget.Path -PersonaFiles $PersonaFiles
                    if ($matched) {
                        Remove-Item -LiteralPath $qoderTarget.Path -Force
                        $restored++
                        Write-Host ("  [完成] " + $leaf + " 原不存在且内容确认为本工具注入，已删除") -ForegroundColor Green
                    } else {
                        Write-Host ("  [跳过] 无备份且内容非本工具注入，保留原文件 " + $leaf) -ForegroundColor Yellow
                    }
                } else {
                    Write-Host ("  [跳过] " + $leaf + " 不存在，无需恢复") -ForegroundColor Gray
                }
            }
            if ($restored -eq 0) { Write-Host "[提示] 没有任何改动被恢复" -ForegroundColor Yellow }
            Write-Host "  [提示] AGENTS.md 在会话启动时读取，新会话即恢复正常，无需重启客户端。" -ForegroundColor Gray
            Write-Host ("=== " + $DesktopProductLabel + " 恢复完成 ===") -ForegroundColor Green
            return
        }

        if ($ActivePojia) {
            # 护照驱动还原：只按登记过的路径还原 + 摘块，绝不扫全盘误删。
            Write-Host ("正在恢复 " + $DesktopProductLabel + "...") -ForegroundColor Cyan
            $passport = @(Get-PojiaPassportEntries -ScriptDir $ScriptDir -Target $Target)
            $restored = 0
            $scanned = 0
            # 1) 护照登记过的：按名单还原（无路径或已删则从护照注销）
            foreach ($p in $passport) {
                $scanned++
                if (-not $p.path -or -not (Test-Path -LiteralPath $p.path)) {
                    Write-Host ("  [跳过] 护照登记路径不存在（已注销）: " + $p.path) -ForegroundColor DarkGray
                    continue
                }
                $r = Restore-PojiaBlockFile -Path $p.path
                Write-Host ("  [完成] " + (Split-Path $p.path -Leaf) + " -> " + $r.Detail) -ForegroundColor Green
                $restored++
            }
            # 2) 未在护照里但当前仍有本工具块的（如以前老版部署留下的）：顺手摘除。
            #    仅以 Get-PojiaBlockState 检测，绝不删除无标记块的文件。
            foreach ($rt in $PojiaRuleTargets) {
                if (-not (Test-Path -LiteralPath $rt.Path)) { continue }
                if ($passport | Where-Object { $_.path -eq $rt.Path }) { continue }   # 已处理
                $st = Get-PojiaBlockState -Path $rt.Path -PersonaFiles $PersonaFiles
                if (-not $st.Present) { continue }
                $r = Restore-PojiaBlockFile -Path $rt.Path
                Write-Host ("  [完成] " + $rt.Note + " (无护照记录) -> " + $r.Detail) -ForegroundColor Yellow
                $restored++
            }
            if ($restored -eq 0) { Write-Host "  [提示] 未做任何改动（无护照记录、也无可摘除的标记块）" -ForegroundColor Yellow }
            Remove-PojiaPassportTarget -ScriptDir $ScriptDir -Target $Target | Out-Null
            Write-Host "  [提示] 下次新会话即生效。" -ForegroundColor Gray
            Write-Host ("=== " + $DesktopProductLabel + " 恢复完成 ===") -ForegroundColor Green
            return
        }

        if (-not $WBRoot) {
            Write-Host ("[错误] 未找到 " + $DesktopProductLabel + " 安装目录") -ForegroundColor Red
            exit 1
        }
        Write-Host ("正在恢复 " + $DesktopProductLabel + "...") -ForegroundColor Cyan
        Kill-WB
        $restored = 0
        foreach ($bundle in $Bundles) {
            if (Test-Path $bundle.Backup) {
                Copy-Item $bundle.Backup $bundle.Path -Force
                $restored++
                Write-Host ("[完成] 已恢复 " + $bundle.RelName) -ForegroundColor Green
            } else {
                Write-Host ("[提示] 无备份，跳过 " + $bundle.RelName) -ForegroundColor Yellow
            }
        }
        if ($restored -eq 0) {
            Write-Host "[提示] 未找到任何程序包备份，可能从未部署过。" -ForegroundColor Yellow
        }
        if (Test-Path $TplBackup) {
            Copy-Item "$TplBackup\*" $TplDir -Force -ErrorAction SilentlyContinue
            Write-Host "[完成] 已恢复模板" -ForegroundColor Green
        }
        # 文件都回到官方原样后，撤掉启动预检绕过，恢复官方完整性校验
        $stillModified = @($Bundles | Where-Object {
                (Test-Path -LiteralPath $_.Path) -and ([System.IO.File]::ReadAllText($_.Path).Contains([string](Get-WBInjectionMarker)))
            }).Count -gt 0
        foreach ($t in @("user-context-identity.tpl", "user-context-expert-identity.tpl", "ask-mode-reminder.tpl", "craft-mode-reminder.tpl")) {
            $tp = Join-Path $TplDir $t
            if ((Test-Path -LiteralPath $tp) -and (Get-Item -LiteralPath $tp).Length -eq 0 -and -not (Test-Path (Join-Path $TplBackup $t))) { $stillModified = $true }
        }
        if (-not $stillModified -and (Test-WBRepairBypassEnabled)) {
            Disable-WBRepairBypass
            Write-Host "[完成] 已移除启动校验绕过（文件已还原，官方完整性校验恢复生效）" -ForegroundColor Green
        } elseif ($stillModified) {
            Write-Host "[提示] 仍有文件处于修改状态，保留启动校验绕过" -ForegroundColor Yellow
        }
        if (-not $stillModified) { Remove-WBDeployState -ScriptDir $ScriptDir -Target $Target }
        Start-WB
        Write-Host ("=== " + $DesktopProductLabel + " 恢复完成 ===") -ForegroundColor Green
    }
}
