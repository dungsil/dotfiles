# Windows Terminal settings.json 병합 스크립트
#
# 관리 항목:
#   - defaultProfile: 설치된 PowerShell 7 프로필로 변경
#   - disabledProfileSources: Azure Cloud Shell / Visual Studio 프로필 생성기 비활성화
#
# winget configuration의 PSDscResources/Script 리소스가 호출한다.
#   -Check : 변경이 필요하면 $true, 이미 원하는 상태면 $false 출력
#   -Get   : 현재 상태 요약 출력
# (옵션 없음): settings.json에 병합 적용
#
# winget이 호스팅하는 Windows PowerShell 5.1에서도 동작해야 하므로
# ConvertFrom-Json(주석/후행 쉼표 미지원) 대신 JSONC를 직접 정리해서 파싱한다.

[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Get
)

$ErrorActionPreference = 'Stop'

# Windows Terminal이 PowerShell 7 중 최적(best) 프로필에 부여하는 고정 GUID.
# 터미널을 한 번도 실행하지 않아 프로필이 아직 생성되지 않은 환경에서도 사용할 수 있다.
$powerShell7Guid = '{574e775e-4f2a-5b96-ac1e-a2962a402336}'

$disabledSources = @(
    'Windows.Terminal.Azure'        # Azure Cloud Shell
    'Windows.Terminal.VisualStudio'  # Visual Studio 개발자 프로필 생성기
)

function Get-TerminalSettingsPath {
    # 설정 파일이 이미 있으면 해당 경로를, 없으면 안정판(패키지) 경로를 반환한다.
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'),
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json')
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    return $candidates[0]
}

function ConvertFrom-Jsonc {
    # 문자열 밖의 //, /* */ 주석을 제거한 뒤 후행 쉼표를 정리해 JSON으로 파싱한다.
    param([string]$Text)

    $builder = New-Object System.Text.StringBuilder
    $inString = $false
    $escaped = $false

    for ($i = 0; $i -lt $Text.Length; $i++) {
        $char = $Text[$i]

        if ($inString) {
            [void]$builder.Append($char)
            if ($escaped) {
                $escaped = $false
            } elseif ($char -eq '\') {
                $escaped = $true
            } elseif ($char -eq '"') {
                $inString = $false
            }
            continue
        }

        if ($char -eq '"') {
            $inString = $true
            [void]$builder.Append($char)
            continue
        }

        if ($char -eq '/' -and $i + 1 -lt $Text.Length) {
            $next = $Text[$i + 1]
            if ($next -eq '/') {
                while ($i -lt $Text.Length -and $Text[$i] -ne "`n") { $i++ }
                [void]$builder.Append("`n")
                continue
            }
            if ($next -eq '*') {
                $i += 2
                while ($i + 1 -lt $Text.Length -and -not ($Text[$i] -eq '*' -and $Text[$i + 1] -eq '/')) { $i++ }
                $i++
                continue
            }
        }

        [void]$builder.Append($char)
    }

    $json = [regex]::Replace($builder.ToString(), ',\s*([}\]])', '$1')
    return ($json | ConvertFrom-Json)
}

function Get-Prop {
    # StrictMode에서도 존재하지 않는 속성 접근이 예외가 되지 않도록 안전하게 값을 읽는다.
    param($Object, [string]$Name)

    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

$settingsPath = Get-TerminalSettingsPath
$exists = Test-Path -LiteralPath $settingsPath

if ($exists) {
    $settings = ConvertFrom-Jsonc -Text ([IO.File]::ReadAllText($settingsPath))
} else {
    $settings = [pscustomobject]@{}
}

# PowerShell 7 프로필 GUID 탐색. 프로필이 없으면 알려진 고정 GUID를 사용한다.
$pwshGuid = $powerShell7Guid
$profileList = @()
$profiles = Get-Prop $settings 'profiles'
if ($profiles) {
    $list = Get-Prop $profiles 'list'
    if ($list) { $profileList = @($list) }
}

$candidates = @($profileList) | Where-Object {
    $guid = Get-Prop $_ 'guid'
    if (-not $guid) { return $false }
    $source = Get-Prop $_ 'source'
    $commandline = Get-Prop $_ 'commandline'
    return ($source -eq 'Windows.Terminal.PowershellCore') -or ($commandline -and $commandline -match 'pwsh')
}
$best = $candidates | Where-Object { (Get-Prop $_ 'guid') -eq $powerShell7Guid } | Select-Object -First 1
if (-not $best) { $best = $candidates | Select-Object -First 1 }
$bestGuid = Get-Prop $best 'guid'
if ($bestGuid) { $pwshGuid = $bestGuid }

$currentDefaultProfile = Get-Prop $settings 'defaultProfile'
$currentSources = @()
$disabled = Get-Prop $settings 'disabledProfileSources'
if ($disabled) { $currentSources = @($disabled) }
$missingSources = @($disabledSources | Where-Object { $currentSources -notcontains $_ })

$needsChange =
    (-not $exists) -or
    ($currentDefaultProfile -ne $pwshGuid) -or
    ($missingSources.Count -gt 0)

if ($Get) {
    $summary = 'path={0}; defaultProfile={1}; disabledProfileSources=[{2}]' -f `
        $settingsPath, $currentDefaultProfile, ($currentSources -join ', ')
    return @{ Result = $summary }
}

if ($Check) {
    return [bool]$needsChange
}

if (-not $needsChange) {
    return
}

# 기존 순서는 유지하고 누락된 생성기만 뒤에 추가한다.
$mergedSources = @($currentSources + $missingSources | Select-Object -Unique)

$settings | Add-Member -NotePropertyName 'defaultProfile' -NotePropertyValue $pwshGuid -Force
$settings | Add-Member -NotePropertyName 'disabledProfileSources' -NotePropertyValue $mergedSources -Force

$directory = Split-Path -Parent $settingsPath
if (-not (Test-Path -LiteralPath $directory)) {
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
}

$json = $settings | ConvertTo-Json -Depth 100
[IO.File]::WriteAllText($settingsPath, $json, (New-Object System.Text.UTF8Encoding($false)))
