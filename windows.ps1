[CmdletBinding()]
param(
    [ValidateSet('apply', 'test', 'validate', 'show')]
    [string]$Action = 'apply',

    [ValidateSet('all', 'system', 'packages', 'scoop')]
    [string]$Target = 'all',

    # 동의 프롬프트를 직접 확인하려면 이 스위치를 사용한다.
    # 지정하지 않으면 WinGet 구성 동의는 자동으로 수락된다.
    [switch]$PromptAgreements,

    # 이전 버전과의 호환용. 동의는 기본으로 수락되므로 동작에는 영향이 없다.
    [switch]$AcceptAgreements
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$acceptAgreements = -not $PromptAgreements

# Windows PowerShell 5.1 환경에서 TLS 1.2 사용 보장
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-PSStringLiteral {
    param([Parameter(Mandatory)][string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

function Receive-ProcessLog {
    # 승격된 자식 프로세스가 기록하는 로그를 읽어 현재 콘솔에 이어서 출력한다.
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process
    )

    $stream = $null
    $reader = $null
    try {
        $deadline = (Get-Date).AddSeconds(10)
        while (-not (Test-Path -LiteralPath $Path)) {
            if ($Process.HasExited -or (Get-Date) -gt $deadline) { return }
            Start-Sleep -Milliseconds 50
        }

        $stream = [System.IO.File]::Open(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete)
        )
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8, $true)
        $buffer = [char[]]::new(4096)

        while (-not $Process.HasExited) {
            $count = $reader.Read($buffer, 0, $buffer.Length)
            if ($count -gt 0) {
                [Console]::Out.Write($buffer, 0, $count)
                [Console]::Out.Flush()
            } else {
                Start-Sleep -Milliseconds 100
            }
        }

        while (($count = $reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [Console]::Out.Write($buffer, 0, $count)
        }
        [Console]::Out.Flush()
    } finally {
        if ($reader) { $reader.Dispose() }
        elseif ($stream) { $stream.Dispose() }
    }
}

function Invoke-ElevatedSelf {
    # apply/test는 시스템 변경 또는 관리자 전용 조회가 포함되므로
    # 스크립트 전체를 관리자 권한으로 한 번만 다시 실행한다.
    if ([string]::IsNullOrWhiteSpace($PSCommandPath)) {
        throw '관리자 권한이 필요합니다. 관리자 PowerShell에서 windows.ps1을 다시 실행해 주세요.'
    }

    Write-Host '==> 관리자 권한이 필요한 구성이 포함되어 있습니다. UAC 프롬프트를 한 번만 수락해 주세요.' -ForegroundColor Yellow

    # 동의 확인 모드에서는 사용자가 프롬프트를 보고 입력해야 하므로
    # 숨김 창 대신 별도 창에서 실행한다.
    if ($PromptAgreements) {
        $elevatedArgs = @(
            '-NoProfile'
            '-ExecutionPolicy', 'Bypass'
            '-File', ('"{0}"' -f $PSCommandPath)
            '-Action', $Action
            '-Target', $Target
            '-PromptAgreements'
        )
        Write-Host '    동의 확인 모드에서는 별도 창에서 실행됩니다.' -ForegroundColor DarkGray
        try {
            $elevated = Start-Process -FilePath (Get-Process -Id $PID).Path `
                -ArgumentList $elevatedArgs `
                -WorkingDirectory $PSScriptRoot `
                -Verb RunAs `
                -PassThru `
                -Wait `
                -ErrorAction Stop
            Write-Host "==> 관리자 권한 실행이 종료되었습니다 (종료 코드: $($elevated.ExitCode))." -ForegroundColor Cyan
            return $elevated.ExitCode
        } catch {
            Write-Warning "관리자 권한 승격이 취소되었거나 실패했습니다: $($_.Exception.Message)"
            return 1
        }
    }

    $logPath = Join-Path ([IO.Path]::GetTempPath()) ("windows-elevated-" + [Guid]::NewGuid().ToString('N') + ".log")
    $errorLogPath = $logPath + '.error'

    $scriptLiteral = ConvertTo-PSStringLiteral $PSCommandPath
    $actionLiteral = ConvertTo-PSStringLiteral $Action
    $targetLiteral = ConvertTo-PSStringLiteral $Target
    $logLiteral = ConvertTo-PSStringLiteral $logPath
    $errorLogLiteral = ConvertTo-PSStringLiteral $errorLogPath

    # 자식 프로세스의 모든 출력을 로그로 보내고, 부모가 그 로그를 실시간으로 출력한다.
    # 종료 오류는 별도 파일에 기록해 부모가 실행 후 표시한다.
    $command = 'try { & ' + $scriptLiteral + ' -Action ' + $actionLiteral + ' -Target ' + $targetLiteral +
        ' *>&1 | Tee-Object -FilePath ' + $logLiteral +
        ' } catch { Set-Content -LiteralPath ' + $errorLogLiteral + ' -Value ($_ | Out-String); throw }'
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))

    Write-Host '    승격된 실행의 출력은 이 창에 이어서 표시됩니다.' -ForegroundColor DarkGray
    try {
        $elevated = Start-Process -FilePath (Get-Process -Id $PID).Path `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encodedCommand) `
            -WorkingDirectory $PSScriptRoot `
            -Verb RunAs `
            -WindowStyle Hidden `
            -PassThru `
            -ErrorAction Stop

        Receive-ProcessLog -Path $logPath -Process $elevated
        $elevated.WaitForExit()

        if (Test-Path -LiteralPath $errorLogPath) {
            $errorText = Get-Content -LiteralPath $errorLogPath -Raw -ErrorAction SilentlyContinue
            if (-not [string]::IsNullOrWhiteSpace($errorText)) {
                Write-Host $errorText.TrimEnd() -ForegroundColor Red
            }
        }

        Write-Host "==> 관리자 권한 실행이 종료되었습니다 (종료 코드: $($elevated.ExitCode))." -ForegroundColor Cyan
        return $elevated.ExitCode
    } catch {
        Write-Warning "관리자 권한 승격이 취소되었거나 실패했습니다: $($_.Exception.Message)"
        return 1
    } finally {
        Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $errorLogPath -Force -ErrorAction SilentlyContinue
    }
}

# system 구성(개발자 모드, WSL 기능 등)은 관리자 권한이 필요하다.
# UAC 자동 승격 대신, 관리자 모드 PowerShell에서 다시 실행하도록 안내하고 종료한다.
if ((-not (Test-IsAdministrator)) -and ($Target -in @('all', 'system')) -and ($Action -in @('apply', 'test'))) {
    Write-Host '==> 오류: system 구성은 관리자 권한이 필요합니다.' -ForegroundColor Red
    Write-Host '    PowerShell을 관리자 모드로 실행한 뒤 다시 실행해 주세요.' -ForegroundColor Yellow
    Write-Host '    패키지만 설치하려면: .\windows.ps1 -Target packages' -ForegroundColor DarkGray
    exit 1
}

function Import-AppxCompat {
    # PowerShell 7+에서는 Appx 모듈을 Windows PowerShell 호환 모드로 로드
    if ($PSVersionTable.PSVersion.Major -ge 7) {
        Import-Module Appx -UseWindowsPowerShell -WarningAction SilentlyContinue
    }
}

function Update-SessionPath {
    # 레지스트리의 시스템/사용자 PATH와 WindowsApps 경로를 현재 세션에 반영
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $windowsApps = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'

    $segments = @()
    foreach ($raw in @($machinePath, $userPath, $windowsApps)) {
        if ([string]::IsNullOrWhiteSpace($raw)) { continue }
        foreach ($entry in ($raw -split ';')) {
            $trimmed = $entry.Trim()
            if ($trimmed -and ($segments -notcontains $trimmed)) {
                $segments += $trimmed
            }
        }
    }

    $env:Path = $segments -join ';'
}

function Get-ScoopRoot {
    # Scoop 공식 위치 변수(SCOOP)의 기준 경로. 사용자 프로필 직속이 아니라 %APPDATA%\scoop 이다.
    if ([string]::IsNullOrWhiteSpace($env:APPDATA)) {
        throw 'APPDATA 환경 변수가 없습니다. Scoop 설치 위치를 정할 수 없습니다.'
    }
    return (Join-Path $env:APPDATA 'scoop').TrimEnd('\')
}

function ConvertTo-NormalizedWin32Path {
    param([AllowNull()][string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $value = $Path.Trim().Trim('"')
    if ($value.StartsWith('\\?\')) { $value = $value.Substring(4) }
    if ($value.StartsWith('\??\')) { $value = $value.Substring(4) }
    return $value
}

function Test-ScoopPathPrefix {
    param([AllowNull()][string]$Path, [Parameter(Mandatory)][string]$Prefix)
    $pathNorm = (ConvertTo-NormalizedWin32Path $Path).TrimEnd('\')
    $prefixNorm = (ConvertTo-NormalizedWin32Path $Prefix).TrimEnd('\')
    if (-not $pathNorm -or -not $prefixNorm) { return $false }
    if ($pathNorm.Equals($prefixNorm, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $pathNorm.StartsWith($prefixNorm + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Update-ScoopRootText {
    # 단일 백슬래시, 레지스트리의 이중 백슬래시, 슬래시 경로를 경계에서만 바꾼다.
    param(
        [AllowNull()][string]$Text,
        [string[]]$OldRoots,
        [Parameter(Mandatory)][string]$NewRoot
    )
    if ([string]::IsNullOrEmpty($Text)) { return $Text }

    $newNorm = (ConvertTo-NormalizedWin32Path $NewRoot).TrimEnd('\')
    $legacy = (Join-Path $env:USERPROFILE 'scoop').TrimEnd('\')
    $ordered = @($OldRoots | ForEach-Object { (ConvertTo-NormalizedWin32Path $_).TrimEnd('\') } | Where-Object { $_ } | Sort-Object Length -Descending)

    foreach ($oldRoot in $ordered) {
        if ($oldRoot.Equals($newNorm, [StringComparison]::OrdinalIgnoreCase)) { continue }

        $variants = @(
            @{ Old = $oldRoot.Replace('\', '\\'); New = $newNorm.Replace('\', '\\'); Look = '(?=\\\\|$)' },
            @{ Old = $oldRoot.Replace('\', '/'); New = $newNorm.Replace('\', '/'); Look = '(?=/|$)' },
            @{ Old = $oldRoot; New = $newNorm; Look = '(?=\\|$)' }
        )
        if ($oldRoot.Equals($legacy, [StringComparison]::OrdinalIgnoreCase)) {
            $variants += @{ Old = '%USERPROFILE%\scoop'; New = $newNorm; Look = '(?=\\|$)' }
        }

        foreach ($variant in $variants) {
            $pattern = [regex]::Escape($variant.Old) + $variant.Look
            $replacement = $variant.New
            $evaluator = { param($match) $replacement }.GetNewClosure()
            $Text = [regex]::Replace(
                $Text,
                $pattern,
                [System.Text.RegularExpressions.MatchEvaluator]$evaluator,
                [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
            )
        }
    }

    return $Text
}

function Get-ScoopTextEncoding {
    param([byte[]]$Bytes)
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) {
        return New-Object System.Text.UnicodeEncoding $false, $true
    }
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF) {
        return New-Object System.Text.UnicodeEncoding $true, $true
    }
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
        return New-Object System.Text.UTF8Encoding $true
    }
    return New-Object System.Text.UTF8Encoding $false
}

function Update-ScoopRootInFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$OldRoots,
        [Parameter(Mandatory)][string]$NewRoot
    )

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -gt 2MB) {
        Write-Warning "파일이 너무 커서 Scoop 경로를 바꾸지 않습니다: $Path"
        return $false
    }

    $encoding = Get-ScoopTextEncoding $bytes
    $preamble = $encoding.GetPreamble()
    $offset = 0
    if ($preamble.Length -gt 0 -and $bytes.Length -ge $preamble.Length) {
        $hasPreamble = $true
        for ($i = 0; $i -lt $preamble.Length; $i++) {
            if ($bytes[$i] -ne $preamble[$i]) { $hasPreamble = $false; break }
        }
        if ($hasPreamble) { $offset = $preamble.Length }
    }

    $text = $encoding.GetString($bytes, $offset, $bytes.Length - $offset)
    $updated = Update-ScoopRootText -Text $text -OldRoots $OldRoots -NewRoot $NewRoot
    if ($updated -ceq $text) { return $false }

    [System.IO.File]::WriteAllText($Path, $updated, $encoding)
    return $true
}

function Update-ScoopJunction {
    param(
        [Parameter(Mandatory)][string]$Entry,
        [string[]]$OldRoots,
        [Parameter(Mandatory)][string]$NewRoot
    )

    $item = Get-Item -LiteralPath $Entry -Force
    if ($item.LinkType -ne 'Junction') {
        if ($item.LinkType) {
            Write-Warning "정션이 아닌 링크는 그대로 둡니다: $Entry ($($item.LinkType))"
        }
        return
    }

    $target = ConvertTo-NormalizedWin32Path (@($item.Target)[0])
    $updated = Update-ScoopRootText -Text $target -OldRoots $OldRoots -NewRoot $NewRoot
    if ($updated -ceq $target) { return }
    if (-not (Test-Path -LiteralPath $updated)) {
        throw "정션 대상이 없습니다: $updated (원래: $target)"
    }

    & attrib.exe -R /L $Entry | Out-Null
    & cmd.exe /c "rmdir `"$Entry`""
    if ($LASTEXITCODE -ne 0) {
        throw "정션을 바꾸지 못했습니다: $Entry"
    }
    New-Item -ItemType Junction -Path $Entry -Target $updated | Out-Null
}

function Update-ScoopInstallLayout {
    # current 정션은 절대 경로를 담으므로, 디렉터리를 옮긴 뒤 링크와 shim을 다시 쓴다.
    # scoop reset 은 실행 중인 앱을 건너뛰므로 여기서 직접 고친다.
    param(
        [Parameter(Mandatory)][string]$Root,
        [string[]]$OldRoots,
        [Parameter(Mandatory)][string]$NewRoot
    )

    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($Root)
    $regFiles = New-Object System.Collections.Generic.List[string]
    $rootNorm = $Root.TrimEnd('\')

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $entries = $null
        try {
            # 정션을 바꾸는 동안 디렉터리가 바뀌므로, 이름을 먼저 모두 읽는다.
            $entries = @([System.IO.Directory]::EnumerateFileSystemEntries($dir))
        } catch {
            Write-Warning "디렉터리를 열지 못했습니다: $dir ($($_.Exception.Message))"
            continue
        }

        foreach ($entry in $entries) {
            $attr = [System.IO.File]::GetAttributes($entry)
            $isReparse = [bool]($attr -band [System.IO.FileAttributes]::ReparsePoint)
            $isDir = [bool]($attr -band [System.IO.FileAttributes]::Directory)

            if ($isReparse) {
                Update-ScoopJunction -Entry $entry -OldRoots $OldRoots -NewRoot $NewRoot
                continue
            }

            if ($isDir) {
                $name = [System.IO.Path]::GetFileName($entry)
                if ($name -eq 'cache' -and $dir.TrimEnd('\').Equals($rootNorm, [StringComparison]::OrdinalIgnoreCase)) {
                    continue
                }
                $stack.Push($entry)
                continue
            }

            $ext = [System.IO.Path]::GetExtension($entry).ToLowerInvariant()
            $inShims = $dir.TrimEnd('\').Equals((Join-Path $rootNorm 'shims'), [StringComparison]::OrdinalIgnoreCase)
            $isReg = $ext -eq '.reg' -and ([System.IO.Path]::GetFileName($entry) -like 'install-*.reg')
            if (-not $inShims -and -not $isReg) { continue }
            if ($inShims -and $ext -in @('.exe', '.dll')) { continue }

            if (Update-ScoopRootInFile -Path $entry -OldRoots $OldRoots -NewRoot $NewRoot) {
                if ($isReg) { $regFiles.Add($entry) }
            }
        }
    }

    return @($regFiles)
}

function Import-ScoopRegistryFile {
    param([Parameter(Mandatory)][string]$Path)

    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & reg.exe import $Path 2>&1 | Out-Null
        $regExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousPreference
    }
    if ($regExitCode -ne 0) {
        Write-Warning "레지스트리 파일을 가져오지 못했습니다: $Path"
    }
}

function Update-UserAndProcessScoopPaths {
    param([string[]]$OldRoots, [Parameter(Mandatory)][string]$NewRoot)

    $snapshot = [Environment]::GetEnvironmentVariables('User')
    foreach ($key in @($snapshot.Keys)) {
        $value = $snapshot[$key]
        if ($value -isnot [string] -or [string]::IsNullOrEmpty($value)) { continue }
        $updated = Update-ScoopRootText -Text $value -OldRoots $OldRoots -NewRoot $NewRoot
        if ($updated -ceq $value) { continue }
        [Environment]::SetEnvironmentVariable($key, $updated, 'User')
        # Path는 프로세스에 시스템 경로까지 들어 있으므로 사용자 Path로 통째로 덮지 않는다.
        if ($key -ne 'Path') {
            Set-Item -Path "Env:$key" -Value $updated
        }
    }

    $processPath = Update-ScoopRootText -Text $env:Path -OldRoots $OldRoots -NewRoot $NewRoot
    if ($processPath -cne $env:Path) {
        $env:Path = $processPath
    }
}

function Update-ScoopShortcutPaths {
    param([string[]]$OldRoots, [Parameter(Mandatory)][string]$NewRoot)

    $shortcutRoots = @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu'),
        (Join-Path $env:USERPROFILE 'Desktop')
    )
    $wsh = New-Object -ComObject WScript.Shell
    foreach ($shortcutRoot in $shortcutRoots) {
        if (-not (Test-Path -LiteralPath $shortcutRoot)) { continue }
        Get-ChildItem -LiteralPath $shortcutRoot -Filter *.lnk -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $shortcut = $wsh.CreateShortcut($_.FullName)
            $changed = $false

            foreach ($property in @('TargetPath', 'WorkingDirectory')) {
                $current = [string]$shortcut.$property
                $updated = Update-ScoopRootText -Text $current -OldRoots $OldRoots -NewRoot $NewRoot
                if ($updated -cne $current) {
                    $shortcut.$property = $updated
                    $changed = $true
                }
            }

            $icon = [string]$shortcut.IconLocation
            if ($icon -match '^(.*),(\d+)$') {
                $iconPath = Update-ScoopRootText -Text $Matches[1] -OldRoots $OldRoots -NewRoot $NewRoot
                if ($iconPath -cne $Matches[1]) {
                    $shortcut.IconLocation = $iconPath + ',' + $Matches[2]
                    $changed = $true
                }
            }

            $arguments = [string]$shortcut.Arguments
            $updatedArguments = Update-ScoopRootText -Text $arguments -OldRoots $OldRoots -NewRoot $NewRoot
            if ($updatedArguments -cne $arguments) {
                $shortcut.Arguments = $updatedArguments
                $changed = $true
            }

            if ($changed) { $shortcut.Save() }
        }
    }
}

function Update-KnownScoopConfigFiles {
    param([string[]]$OldRoots, [Parameter(Mandatory)][string]$NewRoot)

    $candidates = @(
        (Join-Path $env:USERPROFILE '.gitconfig')
    )
    if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
        $candidates += Join-Path $PSScriptRoot '.gitconfig'
    }

    $seen = @{}
    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        $key = $candidate.TrimEnd('\').ToLowerInvariant()
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        if (Update-ScoopRootInFile -Path $candidate -OldRoots $OldRoots -NewRoot $NewRoot) {
            Write-Host "==> Scoop 경로를 갱신했습니다: $candidate" -ForegroundColor Cyan
        }
    }
}

function Get-ScoopMigrationSources {
    param([Parameter(Mandatory)][string]$Root)

    $candidates = New-Object System.Collections.Generic.List[string]
    foreach ($value in @(
        $env:SCOOP,
        [Environment]::GetEnvironmentVariable('SCOOP', 'User'),
        (Join-Path $env:USERPROFILE 'scoop')
    )) {
        $norm = (ConvertTo-NormalizedWin32Path $value).TrimEnd('\')
        if (-not $norm) { continue }
        if ($norm.Equals($Root, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($candidates -contains $norm) { continue }
        $candidates.Add($norm)
    }

    $sources = @()
    foreach ($candidate in $candidates) {
        if (-not (Test-Path -LiteralPath $candidate)) { continue }
        $item = Get-Item -LiteralPath $candidate -Force
        if ($item.LinkType) {
            $linkTarget = ConvertTo-NormalizedWin32Path (@($item.Target)[0])
            if (-not (Test-ScoopPathPrefix $linkTarget $Root)) {
                throw "Scoop 경로 '$candidate' 가 '$linkTarget' 를 가리킵니다. '$Root' 로 자동으로 옮기지 않습니다."
            }
            continue
        }
        if (Test-Path -LiteralPath (Join-Path $candidate 'apps\scoop')) {
            $sources += $candidate
        }
    }
    return @($sources)
}

function Remove-ScoopTree {
    # 정션 대상을 따라 지우지 않는다. persist를 가리키는 링크는 링크만 제거한다.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }

    $item = Get-Item -LiteralPath $Path -Force
    if ($item.LinkType) {
        & attrib.exe -R /L $Path | Out-Null
        & cmd.exe /c "rmdir `"$Path`"" | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "링크를 지우지 못했습니다: $Path"
        }
        return
    }

    if ($item.PSIsContainer) {
        foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force)) {
            Remove-ScoopTree -Path $child.FullName
        }
        Remove-Item -LiteralPath $Path -Force
        return
    }

    Remove-Item -LiteralPath $Path -Force
}

function Get-ScoopInstallUsers {
    param([Parameter(Mandatory)][string]$Root)
    $prefix = $Root.TrimEnd('\') + '\'
    return @(Get-CimInstance Win32_Process | Where-Object {
        $_.ExecutablePath -and $_.ExecutablePath.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
}

function Copy-ScoopDirectory {
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination
    )

    Write-Host "==> 디렉터리 이름을 바꿀 수 없어 Scoop을 복사 중..." -ForegroundColor Cyan
    & robocopy.exe $Source $Destination '/E' '/COPY:DAT' '/DCOPY:DAT' '/SJ' '/SL' '/R:1' '/W:1' '/NFL' '/NDL' '/NP'
    $code = $LASTEXITCODE
    # robocopy는 성공이어도 0이 아닌 종료 코드를 쓴다. 8 미만이면 성공이다.
    if ($code -ge 8) {
        throw "Scoop 복사에 실패했습니다 (robocopy 종료 코드: $code)."
    }
    if (-not (Test-Path -LiteralPath (Join-Path $Destination 'apps\scoop'))) {
        throw "Scoop 복사 후에도 설치가 없습니다: $Destination"
    }
}

function Move-ScoopToAppData {
    $root = Get-ScoopRoot
    $legacy = (Join-Path $env:USERPROFILE 'scoop').TrimEnd('\')
    $sources = @(Get-ScoopMigrationSources -Root $root)
    $movedFrom = $null
    $sourceLeftInUse = $false

    if ($sources.Count -gt 1) {
        throw "Scoop 설치가 여러 곳에 있습니다: $($sources -join ', '). 자동으로 합치지 않습니다."
    }

    $previousNative = $null
    $hasNativePreference = Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue
    if ($hasNativePreference) {
        $previousNative = $PSNativeCommandUseErrorActionPreference
        $PSNativeCommandUseErrorActionPreference = $false
    }

    try {
        if ($sources.Count -eq 1) {
            $source = $sources[0]
            $targetReady = Test-Path -LiteralPath (Join-Path $root 'apps\scoop')
            $renamed = $false

            if (-not $targetReady) {
                if (Test-Path -LiteralPath $root) {
                    Write-Warning "완료되지 않은 대상 경로를 지웁니다: $root"
                    Remove-ScoopTree -Path $root
                }

                Write-Host "==> Scoop 설치를 $root 으로 이동 중..." -ForegroundColor Cyan
                $parent = Split-Path -Parent $root
                if (-not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }

                try {
                    # Move-Item은 정션을 따라 복사한 뒤 원본을 지우려다 실패한다.
                    # Directory.Move는 같은 볼륨에서 디렉터리 이름만 바꾼다.
                    [System.IO.Directory]::Move($source, $root)
                    $renamed = $true
                } catch {
                    Write-Warning "디렉터리 이름을 바꾸지 못했습니다: $($_.Exception.Message)"
                    Copy-ScoopDirectory -Source $source -Destination $root
                }

                if ($renamed) {
                    # 실행 중인 프로세스가 이전 절대 경로로 파일을 열 수 있게 바로 연결한다.
                    New-Item -ItemType Junction -Path $source -Target $root | Out-Null
                }
                $movedFrom = $source
            }

            if (Test-Path -LiteralPath (Join-Path $root 'apps\scoop')) {
                Write-Host '==> Scoop 정션과 shim 경로를 갱신 중...' -ForegroundColor Cyan
                $regFiles = @(Update-ScoopInstallLayout -Root $root -OldRoots @($source, $legacy) -NewRoot $root)
                foreach ($regFile in $regFiles) {
                    Import-ScoopRegistryFile -Path $regFile
                }
                Update-ScoopShortcutPaths -OldRoots @($source, $legacy) -NewRoot $root
            }

            $sourceItem = Get-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue
            if ($sourceItem -and -not $sourceItem.LinkType) {
                $users = @(Get-ScoopInstallUsers -Root $source)
                if ($users.Count -gt 0) {
                    $sourceLeftInUse = $true
                    $names = ($users | ForEach-Object { "$($_.Name) ($($_.ProcessId))" }) -join ', '
                    Write-Warning "이전 설치 '$source' 가 사용 중이라 남겨 두었습니다: $names. 종료한 뒤 .\windows.ps1 -Target scoop 을 다시 실행하면 이전 경로를 정션으로 바꿉니다."
                } else {
                    Write-Host '==> 이전 설치의 이후 변경분을 반영 중...' -ForegroundColor Cyan
                    & robocopy.exe $source $root '/E' '/COPY:DAT' '/DCOPY:DAT' '/SJ' '/SL' '/XO' '/R:1' '/W:1' '/NFL' '/NDL' '/NP'
                    $syncCode = $LASTEXITCODE
                    if ($syncCode -ge 8) {
                        throw "이전 설치를 동기화하지 못했습니다 (robocopy 종료 코드: $syncCode)."
                    }

                    $regFiles = @(Update-ScoopInstallLayout -Root $root -OldRoots @($source, $legacy) -NewRoot $root)
                    foreach ($regFile in $regFiles) {
                        Import-ScoopRegistryFile -Path $regFile
                    }

                    Write-Host '==> 이전 Scoop 디렉터리를 정션으로 바꾸는 중...' -ForegroundColor Cyan
                    Remove-ScoopTree -Path $source
                    New-Item -ItemType Junction -Path $source -Target $root | Out-Null
                    $movedFrom = $source
                }
            }
        }
    } finally {
        if ($hasNativePreference) {
            $PSNativeCommandUseErrorActionPreference = $previousNative
        }
    }

    $oldRoots = @($legacy)
    if ($movedFrom -and -not $movedFrom.Equals($legacy, [StringComparison]::OrdinalIgnoreCase)) {
        $oldRoots += $movedFrom
    }

    $currentScoop = [Environment]::GetEnvironmentVariable('SCOOP', 'User')
    if ($currentScoop -ne $root) {
        [Environment]::SetEnvironmentVariable('SCOOP', $root, 'User')
    }
    $env:SCOOP = $root

    Update-UserAndProcessScoopPaths -OldRoots $oldRoots -NewRoot $root
    Update-KnownScoopConfigFiles -OldRoots $oldRoots -NewRoot $root

    if ($movedFrom -and -not $sourceLeftInUse) {
        Write-Host "==> Scoop 이동 완료: $movedFrom -> $root" -ForegroundColor Green
        Write-Host "    이전 경로는 $root 를 가리키는 정션으로 남겨 두었습니다." -ForegroundColor DarkGray
    } elseif ($movedFrom) {
        Write-Host "==> Scoop 설치를 $root 에 복사했습니다." -ForegroundColor Green
        Write-Host "    사용 중인 이전 폴더는 아직 남아 있습니다." -ForegroundColor DarkGray
    }
}

function Add-ScoopToPath {
    # Scoop shims 디렉터리를 현재 세션 PATH에 추가
    $shims = Join-Path (Get-ScoopRoot) 'shims'
    if (-not (Test-Path -LiteralPath $shims)) {
        return
    }

    $segments = @($env:Path -split ';' | Where-Object { $_ })
    if ($segments -notcontains $shims) {
        $env:Path = "$shims;$env:Path"
    }
}

function Invoke-Scoop {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$ScoopArgs)

    & scoop @ScoopArgs
    if ($LASTEXITCODE -ne 0) {
        throw "scoop $($ScoopArgs -join ' ') 실행이 실패했습니다 (종료 코드: $LASTEXITCODE)"
    }
}

function Ensure-ScoopReady {
    Move-ScoopToAppData
    Add-ScoopToPath

    if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
        Write-Host '==> Scoop 설치 중...' -ForegroundColor Cyan
        try {
            Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force
        } catch {
            Write-Warning "실행 정책을 변경하지 못했습니다: $($_.Exception.Message)"
        }

        $installer = Invoke-RestMethod -Uri 'https://get.scoop.sh'
        $installerBlock = [ScriptBlock]::Create($installer)
        # 관리자 세션에서는 Scoop 설치 스크립트가 기본적으로 거부하므로 -RunAsAdmin 전달
        if (Test-IsAdministrator) {
            & $installerBlock -RunAsAdmin
        } else {
            & $installerBlock
        }

        Add-ScoopToPath
        if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
            throw 'Scoop 설치 후에도 scoop 명령을 찾을 수 없습니다.'
        }
    }

    Write-Host '==> Scoop 필수 패키지 설치 중...' -ForegroundColor Cyan
    Invoke-Scoop install git aria2

    $assocReg = Join-Path (Get-ScoopRoot) 'apps\git\current\install-associations.reg'
    if (Test-Path -LiteralPath $assocReg) {
        # reg.exe는 성공해도 상태 메시지를 stderr로 출력하고, stderr를 리다이렉션하면
        # ErrorRecord가 되어 Stop 정책에서 예외로 이어진다. 잠시 정책을 풀고 종료 코드로 판단한다.
        $previousPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & reg import $assocReg 2>&1 | Out-Null
            $regExitCode = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previousPreference
        }
        if ($regExitCode -ne 0) {
            Write-Warning "Git 연결 설정을 가져오지 못했습니다: $assocReg"
        }
    } else {
        Write-Warning "Git 연결 설정 파일을 찾지 못했습니다: $assocReg"
    }

    Invoke-Scoop config aria2-warning-enabled false
    Invoke-Scoop install opencode
}

function Install-ScoopDevTools {
    # GitHub/GitLab/Gitea CLI. gitea-cli 패키지가 gt 실행 파일을 제공한다.
    Write-Host '==> Scoop 개발 도구 설치 중 (gh, glab, gt)...' -ForegroundColor Cyan
    Invoke-Scoop install gh glab gitea-cli
}

function Resolve-WinGetPath {
    $cmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }

    Update-SessionPath
    $cmd = Get-Command winget -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }

    $localAlias = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $localAlias) {
        return $localAlias
    }

    # 실행 별칭이 없는 관리자/서비스 세션 대비 Program Files 경로 탐색
    $programFilesCandidate = Get-ChildItem -Path (Join-Path $env:ProgramFiles 'WindowsApps') `
        -Filter 'Microsoft.DesktopAppInstaller_*_8wekyb3d8bbwe' -Directory -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending |
        Select-Object -First 1

    if ($programFilesCandidate) {
        $exePath = Join-Path $programFilesCandidate.FullName 'winget.exe'
        if (Test-Path -LiteralPath $exePath) {
            return $exePath
        }
    }

    return $null
}

function Test-WinGetWorking {
    param([string]$WinGetPath)

    if (-not $WinGetPath) {
        return $false
    }

    try {
        $version = & $WinGetPath --version 2>$null
        return ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($version))
    } catch {
        return $false
    }
}

function Get-ArchFolderName {
    switch ($env:PROCESSOR_ARCHITECTURE.ToLowerInvariant()) {
        'arm64' { return 'arm64' }
        'x86'   { return 'x86' }
        default { return 'x64' }
    }
}

function Install-WinGetFromPSGallery {
    param([bool]$IsAdmin)

    $scope = if ($IsAdmin) { 'AllUsers' } else { 'CurrentUser' }
    Write-Host '==> Microsoft.WinGet.Client(PSGallery)로 WinGet 설치 중...' -ForegroundColor Cyan

    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope $scope | Out-Null
    Install-Module -Name Microsoft.WinGet.Client -Force -Repository PSGallery -Scope $scope -AllowClobber | Out-Null
    Import-Module -Name Microsoft.WinGet.Client -Force

    if ($IsAdmin) {
        Repair-WinGetPackageManager -AllUsers -Force -Latest | Out-Null
    } else {
        Repair-WinGetPackageManager -Force -Latest | Out-Null
    }
}

function Install-WinGetFromGitHub {
    param([bool]$IsAdmin)

    Write-Host '==> GitHub Releases에서 WinGet 직접 설치로 폴백합니다 (Store 비의존)...' -ForegroundColor Cyan
    Import-AppxCompat

    $headers = @{ 'User-Agent' = 'dotfiles-winget-bootstrap' }
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/microsoft/winget-cli/releases/latest' -Headers $headers

    $bundleAsset = $release.assets | Where-Object { $_.name -eq 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle' } | Select-Object -First 1
    $depsAsset = $release.assets | Where-Object { $_.name -eq 'DesktopAppInstaller_Dependencies.zip' } | Select-Object -First 1
    $licenseAsset = $release.assets | Where-Object { $_.name -like '*_License1.xml' } | Select-Object -First 1

    if (-not $bundleAsset -or -not $depsAsset) {
        throw 'GitHub 릴리스에서 필수 WinGet 설치 파일을 찾지 못했습니다.'
    }

    $tempDir = Join-Path ([IO.Path]::GetTempPath()) ("winget-bootstrap-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    try {
        $bundlePath = Join-Path $tempDir $bundleAsset.name
        $depsZipPath = Join-Path $tempDir $depsAsset.name
        $depsExtractDir = Join-Path $tempDir 'deps'

        Write-Host "    다운로드 중: $($bundleAsset.name)"
        Invoke-WebRequest -Uri $bundleAsset.browser_download_url -OutFile $bundlePath -UseBasicParsing

        Write-Host "    다운로드 중: $($depsAsset.name)"
        Invoke-WebRequest -Uri $depsAsset.browser_download_url -OutFile $depsZipPath -UseBasicParsing

        Expand-Archive -Path $depsZipPath -DestinationPath $depsExtractDir -Force

        $arch = Get-ArchFolderName
        $archDir = Join-Path $depsExtractDir $arch
        $searchRoot = if (Test-Path -LiteralPath $archDir) { $archDir } else { $depsExtractDir }
        $depFiles = @(Get-ChildItem -Path $searchRoot -Recurse -File | Where-Object { $_.Extension -in @('.appx', '.msix') })
        $depPaths = @($depFiles | ForEach-Object { $_.FullName })

        $licensePath = $null
        if ($licenseAsset) {
            $licensePath = Join-Path $tempDir $licenseAsset.name
            Write-Host "    다운로드 중: $($licenseAsset.name)"
            Invoke-WebRequest -Uri $licenseAsset.browser_download_url -OutFile $licensePath -UseBasicParsing
        }

        # 관리자 권한이고 라이선스 파일이 있으면 전체 사용자 대상으로 프로비저닝 시도
        if ($IsAdmin -and $licensePath -and (Get-Command Add-AppxProvisionedPackage -ErrorAction SilentlyContinue)) {
            try {
                Write-Host '    전체 사용자 대상으로 WinGet 프로비저닝 중...'
                $provisionParams = @{
                    Online      = $true
                    PackagePath = $bundlePath
                    LicensePath = $licensePath
                }
                if ($depPaths.Count -gt 0) {
                    $provisionParams['DependencyPackagePath'] = $depPaths
                }
                Add-AppxProvisionedPackage @provisionParams | Out-Null
            } catch {
                Write-Warning "전체 사용자 프로비저닝 실패 ($($_.Exception.Message)); 현재 사용자 설치로 전환합니다."
            }
        }

        # 의존성 패키지 먼저 설치
        foreach ($depPath in $depPaths) {
            try {
                Add-AppxPackage -Path $depPath -ErrorAction Stop | Out-Null
            } catch {
                Write-Verbose "의존성 패키지 건너뜀 (이미 설치됨 또는 불필요): $depPath ($($_.Exception.Message))"
            }
        }

        Write-Host '    DesktopAppInstaller 패키지 등록 중...'
        if ($depPaths.Count -gt 0) {
            Add-AppxPackage -Path $bundlePath -DependencyPath $depPaths | Out-Null
        } else {
            Add-AppxPackage -Path $bundlePath | Out-Null
        }
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Ensure-NuGetProvider {
    # WinGet Configuration이 PSGallery에서 DSC 모듈을 내려받으려면 NuGet 공급자가 필요하다.
    if (Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue) {
        return
    }

    $scope = if (Test-IsAdministrator) { 'AllUsers' } else { 'CurrentUser' }
    Write-Host '==> NuGet 패키지 공급자 설치 중...' -ForegroundColor Cyan
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope $scope | Out-Null
}

function Ensure-WinGetReady {
    $wingetPath = Resolve-WinGetPath
    $justInstalled = $false

    if (-not (Test-WinGetWorking -WinGetPath $wingetPath)) {
        Write-Host 'WinGet이 감지되지 않았습니다. Microsoft Store 없이 자동 설치를 진행합니다...' -ForegroundColor Yellow
        $isAdmin = Test-IsAdministrator
        $installed = $false

        try {
            Install-WinGetFromPSGallery -IsAdmin $isAdmin
            Update-SessionPath
            $wingetPath = Resolve-WinGetPath
            $installed = Test-WinGetWorking -WinGetPath $wingetPath
        } catch {
            Write-Warning "Microsoft.WinGet.Client 설치 실패: $($_.Exception.Message)"
        }

        if (-not $installed) {
            Install-WinGetFromGitHub -IsAdmin $isAdmin
            Update-SessionPath
            $wingetPath = Resolve-WinGetPath
            $installed = Test-WinGetWorking -WinGetPath $wingetPath
        }

        if (-not $installed) {
            throw 'WinGet 설치는 완료되었으나 winget.exe를 실행할 수 없습니다. 새 PowerShell 창에서 다시 시도해 주세요.'
        }

        Write-Host 'WinGet Configuration 활성화'
        & $wingetPath configure --enable 2>$null | Out-Null

        Write-Host "WinGet 준비 완료: $(& $wingetPath --version)" -ForegroundColor Green
        $justInstalled = $true
    }

    # WinGet 신규 설치 직후 또는 적용 시 winget/msstore 소스 약관 및 캐시 초기화
    # (msstore 소스는 Microsoft Store GUI 앱 없이도 REST API로 무료 앱 설치 가능)
    if ($justInstalled -or ($Action -eq 'apply' -and $acceptAgreements)) {
        Write-Host '==> WinGet 소스 초기화 중...' -ForegroundColor Cyan
        & $wingetPath source update --disable-interactivity | Out-Null
        if ($acceptAgreements) {
            & $wingetPath list --source msstore --accept-source-agreements --disable-interactivity 2>$null | Out-Null
        }
    }

    return $wingetPath
}

function Ensure-CloudInitJunction {
    $sourceDir = Join-Path $PSScriptRoot 'cloud-init'
    if (-not (Test-Path -LiteralPath $sourceDir)) {
        return
    }

    $resolvedSource = (Resolve-Path -LiteralPath $sourceDir).ProviderPath
    $linkPath = Join-Path $env:USERPROFILE '.cloud-init'

    if (Test-Path -LiteralPath $linkPath) {
        $item = Get-Item -LiteralPath $linkPath -Force
        if ($item.LinkType -in @('Junction', 'SymbolicLink')) {
            $currentTarget = @($item.Target)[0]
            if ($currentTarget -and ($currentTarget.TrimEnd('\') -ieq $resolvedSource.TrimEnd('\'))) {
                & attrib.exe +h /L $linkPath | Out-Null
                return
            }
            [IO.Directory]::Delete($linkPath)
        } else {
            Write-Warning "기존 '$linkPath' 경로가 디렉터리(또는 파일)로 존재하여 정션을 생성하지 않았습니다."
            return
        }
    }

    Write-Host "==> cloud-init 정션 생성: $linkPath -> $resolvedSource" -ForegroundColor Cyan
    New-Item -ItemType Junction -Path $linkPath -Target $resolvedSource | Out-Null
    & attrib.exe +h /L $linkPath | Out-Null
}

if ($Target -eq 'scoop') {
    if ($Action -eq 'apply') {
        Move-ScoopToAppData
    }
    $scoopRoot = Get-ScoopRoot
    $scoopInstalled = Test-Path -LiteralPath (Join-Path $scoopRoot 'apps\scoop')
    Write-Host ("Scoop 루트: {0} (설치됨: {1})" -f $scoopRoot, $scoopInstalled)
    return
}

# winget 작업 전에 Scoop 및 cloud-init 준비
if ($Action -eq 'apply') {
    Ensure-CloudInitJunction
    Ensure-ScoopReady
    Install-ScoopDevTools
}

$wingetCmd = Ensure-WinGetReady

if ($Action -in @('apply', 'test')) {
    Ensure-NuGetProvider
}

$wingetDir = Join-Path $PSScriptRoot 'bootstrap\windows\winget'
$files = switch ($Target) {
    'system'   { @('system.dsc.yaml') }
    'packages' { @('packages.dsc.yaml') }
    'all'      { @('system.dsc.yaml', 'packages.dsc.yaml') }
}

foreach ($file in $files) {
    $configPath = Join-Path $wingetDir $file
    if (-not (Test-Path -LiteralPath $configPath)) {
        throw "구성 파일을 찾을 수 없습니다: $configPath"
    }

    $argsList = @('configure')
    if ($Action -ne 'apply') {
        $argsList += $Action
    }
    $argsList += @('-f', $configPath)
    if ($Action -eq 'apply' -and $acceptAgreements) {
        $argsList += '--accept-configuration-agreements'
    }

    Write-Host "==> winget $($argsList -join ' ')" -ForegroundColor Cyan
    # winget은 출력을 UTF-8로 내보내므로 한글 콘솔 코드페이지(예: 949)에서 캡처하면 깨진다.
    # 실행 동안만 콘솔 출력 인코딩을 UTF-8로 맞춘 뒤 원래대로 복원한다.
    $previousOutputEncoding = [Console]::OutputEncoding
    try {
        [Console]::OutputEncoding = [Text.Encoding]::UTF8
        & $wingetCmd @argsList
        $wingetExitCode = $LASTEXITCODE
    } finally {
        [Console]::OutputEncoding = $previousOutputEncoding
    }
    if ($wingetExitCode -ne 0) {
        throw "$file 에 대한 winget configure ($Action) 실행이 실패했습니다 (종료 코드: $wingetExitCode)"
    }
}
