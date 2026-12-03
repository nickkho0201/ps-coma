& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $makuApiUrl = 'https://api.github.com/repos/MarkAdderly/MakuTweaker/releases/latest'
    $makuUserAgent = 'PS-COMA'
    $makuRestartGraceSeconds = 5

    function Write-MakuNotice {
        param([string]$Message)
        Write-Host "MakuTweaker: $Message"
    }

    function Write-MakuWarning {
        param([string]$Message)
        Write-Host "MakuTweaker: $Message" -ForegroundColor Yellow
    }

    function Write-MakuError {
        param([string]$Message)
        Write-Host "MakuTweaker: $Message" -ForegroundColor Red
    }

    function Invoke-MakuJson {
        param(
            [string]$Uri,
            [string]$Source = 'GitHub'
        )
        try {
            Invoke-RestMethod -Uri $Uri -Headers @{ 'User-Agent' = $makuUserAgent } -UseBasicParsing -TimeoutSec 30
        }
        catch {
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { }
            if ($status -eq 403 -or $status -eq 429) {
                throw "$Source ограничил частоту запросов. Повторите попытку позже."
            }
            throw "Не удалось получить данные ${Source}: $($_.Exception.Message)"
        }
    }

    function Save-MakuDownload {
        param(
            [string]$Uri,
            [string]$Path
        )
        try {
            Invoke-WebRequest -Uri $Uri -OutFile $Path -UseBasicParsing -TimeoutSec 600 -Headers @{ 'User-Agent' = $makuUserAgent }
        }
        catch {
            $status = 0
            try { $status = [int]$_.Exception.Response.StatusCode } catch { }
            if ($status -eq 403 -or $status -eq 429) {
                throw 'GitHub ограничил частоту запросов при скачивании архива. Повторите попытку позже.'
            }
            throw "Не удалось скачать архив MakuTweaker: $($_.Exception.Message)"
        }
    }

    function Get-MakuSha256 {
        param([string]$Path)
        $stream = [IO.File]::OpenRead($Path)
        try {
            $sha = [Security.Cryptography.SHA256]::Create()
            try {
                $hash = $sha.ComputeHash($stream)
            }
            finally {
                $sha.Dispose()
            }
            return ([BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
        }
        finally {
            $stream.Dispose()
        }
    }

    function Get-MakuPeMachine {
        param([string]$Path)
        $stream = $null
        try {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            $reader = [IO.BinaryReader]::new($stream)
            if ($reader.ReadUInt16() -ne 0x5A4D) { return $null }
            $stream.Position = 0x3C
            $peOffset = $reader.ReadInt32()
            if ($peOffset -lt 0 -or $peOffset -gt ($stream.Length - 6)) { return $null }
            $stream.Position = $peOffset
            if ($reader.ReadUInt32() -ne 0x00004550) { return $null }
            return [int]$reader.ReadUInt16()
        }
        catch {
            return $null
        }
        finally {
            if ($null -ne $stream) { $stream.Dispose() }
        }
    }

    function Get-MakuX64Dotnet {
        $candidates = @()
        if (-not [string]::IsNullOrWhiteSpace($env:DOTNET_ROOT_X64)) {
            $candidates += (Join-Path $env:DOTNET_ROOT_X64 'dotnet.exe')
        }
        if (-not [string]::IsNullOrWhiteSpace($env:ProgramW6432)) {
            $candidates += (Join-Path $env:ProgramW6432 'dotnet\dotnet.exe')
            $candidates += (Join-Path $env:ProgramW6432 'dotnet\x64\dotnet.exe')
        }
        if (-not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
            $candidates += (Join-Path $env:ProgramFiles 'dotnet\dotnet.exe')
        }
        $command = Get-Command dotnet.exe -ErrorAction SilentlyContinue
        if ($null -ne $command -and -not [string]::IsNullOrWhiteSpace($command.Source)) {
            $candidates += $command.Source
        }
        foreach ($candidate in @($candidates | Select-Object -Unique)) {
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
            if ((Get-MakuPeMachine $candidate) -eq 0x8664) { return $candidate }
        }
        return $null
    }

    function Get-MakuRuntimeList {
        param([string]$DotnetPath)
        $runtimes = @()
        $lines = @(& $DotnetPath --list-runtimes 2>$null)
        foreach ($line in $lines) {
            if ($line -match '^(?<name>Microsoft\.(?:NETCore|WindowsDesktop)\.App)\s+(?<version>\d+\.\d+\.\d+)(?:[^\s]*)\s+\[') {
                $runtimes += [pscustomobject]@{
                    Name    = $matches['name']
                    Version = [version]$matches['version']
                }
            }
        }
        return $runtimes
    }

    function Get-MakuRuntimeDirectories {
        param([string]$Root)
        $runtimes = @()
        foreach ($framework in @('Microsoft.NETCore.App', 'Microsoft.WindowsDesktop.App')) {
            $directory = Join-Path (Join-Path $Root 'shared') $framework
            if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
            foreach ($versionDirectory in @(Get-ChildItem -LiteralPath $directory -Directory -ErrorAction SilentlyContinue)) {
                if ($versionDirectory.Name -match '^(?<version>\d+\.\d+\.\d+)') {
                    $runtimes += [pscustomobject]@{
                        Name    = $framework
                        Version = [version]$matches['version']
                    }
                }
            }
        }
        return $runtimes
    }

    function Get-MakuRuntimeState {
        $globalRoot = $null
        if (-not [string]::IsNullOrWhiteSpace($env:ProgramW6432)) {
            $globalRoot = Join-Path $env:ProgramW6432 'dotnet'
        }
        $dotnet = Get-MakuX64Dotnet
        if ($null -ne $dotnet) {
            $runtimes = @(Get-MakuRuntimeList $dotnet)
            if ($runtimes.Count -gt 0) {
                $mechanism = 'global'
                if (-not [string]::IsNullOrWhiteSpace($env:DOTNET_ROOT_X64)) {
                    $customRoot = $env:DOTNET_ROOT_X64.TrimEnd('\')
                    $isCustom = $dotnet.StartsWith($customRoot, [StringComparison]::OrdinalIgnoreCase)
                    if ($isCustom -and ($null -eq $globalRoot -or -not $dotnet.StartsWith($globalRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase))) {
                        $mechanism = 'DOTNET_ROOT_X64'
                    }
                }
                return [pscustomobject]@{
                    DotnetPath = $dotnet
                    Runtimes   = $runtimes
                    Error      = $null
                    Mechanism  = $mechanism
                }
            }
        }

        $roots = @()
        if (-not [string]::IsNullOrWhiteSpace($env:DOTNET_ROOT_X64)) {
            $roots += $env:DOTNET_ROOT_X64
        }
        $osArchitecture = $env:PROCESSOR_ARCHITECTURE
        try {
            $osArchitecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
        }
        catch {
            if (-not [string]::IsNullOrWhiteSpace($env:PROCESSOR_ARCHITEW6432)) {
                $osArchitecture = $env:PROCESSOR_ARCHITEW6432
            }
        }
        if ([Environment]::Is64BitOperatingSystem -and $osArchitecture -notmatch 'Arm64') {
            if (-not [string]::IsNullOrWhiteSpace($env:ProgramW6432)) {
                $roots += (Join-Path $env:ProgramW6432 'dotnet')
            }
            if ([Environment]::Is64BitProcess -and -not [string]::IsNullOrWhiteSpace($env:ProgramFiles)) {
                $roots += (Join-Path $env:ProgramFiles 'dotnet')
            }
        }

        foreach ($root in @($roots | Select-Object -Unique)) {
            $runtimes = @(Get-MakuRuntimeDirectories $root)
            if ($runtimes.Count -gt 0) {
                $mechanism = 'global'
                if (-not [string]::IsNullOrWhiteSpace($env:DOTNET_ROOT_X64)) {
                    $customRoot = $env:DOTNET_ROOT_X64.TrimEnd('\')
                    $isCustom = [string]::Equals($root.TrimEnd('\'), $customRoot, [StringComparison]::OrdinalIgnoreCase)
                    if ($isCustom -and ($null -eq $globalRoot -or -not [string]::Equals($root.TrimEnd('\'), $globalRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase))) {
                        $mechanism = 'DOTNET_ROOT_X64'
                    }
                }
                return [pscustomobject]@{
                    DotnetPath = $null
                    Runtimes   = $runtimes
                    Error      = $null
                    Mechanism  = $mechanism
                }
            }
        }

        return [pscustomobject]@{
            DotnetPath = $null
            Runtimes   = @()
            Error      = 'Не удалось надёжно определить установленный x64 .NET Runtime.'
            Mechanism  = $null
        }
    }

    function Test-MakuRuntimeRequirement {
        param(
            $RuntimeState,
            $RequiredFrameworks,
            [string]$RollForward
        )
        if ($null -eq $RuntimeState -or $RuntimeState.Runtimes.Count -eq 0) { return $false }
        foreach ($required in @($RequiredFrameworks)) {
            $compatible = @($RuntimeState.Runtimes | Where-Object {
                $_.Name -eq $required.Name -and
                (
                    ($RollForward -in @('Major', 'LatestMajor') -and $_.Version -ge $required.Version) -or
                    ($_.Version.Major -eq $required.Version.Major -and $_.Version -ge $required.Version)
                )
            })
            if ($compatible.Count -eq 0) { return $false }
        }
        return $true
    }

    function Get-MakuInstalledRuntimeSummary {
        param($RuntimeState)
        if ($null -eq $RuntimeState -or $RuntimeState.Runtimes.Count -eq 0) { return 'не найдены' }
        $parts = @()
        foreach ($name in @('Microsoft.NETCore.App', 'Microsoft.WindowsDesktop.App')) {
            $versions = @($RuntimeState.Runtimes |
                Where-Object { $_.Name -eq $name } |
                ForEach-Object { $_.Version.ToString() } |
                Sort-Object -Unique)
            if ($versions.Count -gt 0) {
                $parts += ("{0}: {1}" -f $name, ($versions -join ', '))
            }
        }
        return ($parts -join '; ')
    }

    function Get-MakuRequiredRuntimeFromProject {
        param([string]$Tag)
        if ([string]::IsNullOrWhiteSpace($Tag)) { return $null }
        $uri = 'https://raw.githubusercontent.com/MarkAdderly/MakuTweaker/{0}/MakuTweakerNew.csproj' -f [Uri]::EscapeDataString($Tag)
        try {
            $project = Invoke-RestMethod -Uri $uri -Headers @{ 'User-Agent' = $makuUserAgent } -UseBasicParsing -TimeoutSec 20
        }
        catch {
            return $null
        }
        if ([string]$project -match '<SelfContained>\s*true\s*</SelfContained>') {
            return $null
        }
        $versions = @()
        $tfmRegex = [regex]'^net(?<major>\d+)\.(?<minor>\d+)-windows'
        foreach ($match in [regex]::Matches([string]$project, '<TargetFrameworks?>\s*(?<tfms>[^<]+)</TargetFrameworks?>')) {
            foreach ($tfm in ($match.Groups['tfms'].Value -split ';')) {
                $tfmMatch = $tfmRegex.Match($tfm.Trim())
                if ($tfmMatch.Success) {
                    $versions += ('{0}.{1}' -f $tfmMatch.Groups['major'].Value, $tfmMatch.Groups['minor'].Value)
                }
            }
        }
        $uniqueVersions = @($versions | Select-Object -Unique)
        if ($uniqueVersions.Count -ne 1) { return $null }
        $versionMatch = [regex]::Match($uniqueVersions[0], '^(?<major>\d+)\.(?<minor>\d+)$')
        $requiredVersion = [version]('{0}.{1}.0' -f $versionMatch.Groups['major'].Value, $versionMatch.Groups['minor'].Value)
        return @(
            [pscustomobject]@{ Name = 'Microsoft.NETCore.App'; Version = $requiredVersion }
            [pscustomobject]@{ Name = 'Microsoft.WindowsDesktop.App'; Version = $requiredVersion }
        )
    }

    function Get-MakuRequiredFrameworks {
        param([string]$RuntimeConfigPath)
        $config = Get-Content -LiteralPath $RuntimeConfigPath -Raw | ConvertFrom-Json
        $frameworks = @()
        foreach ($framework in @($config.runtimeOptions.frameworks)) {
            if ($null -eq $framework) { continue }
            if ($framework.name -notin @('Microsoft.NETCore.App', 'Microsoft.WindowsDesktop.App')) { continue }
            $versionMatch = [regex]::Match([string]$framework.version, '^(?<version>\d+\.\d+\.\d+)')
            if (-not $versionMatch.Success) { continue }
            $frameworks += [pscustomobject]@{
                Name    = [string]$framework.name
                Version = [version]$versionMatch.Groups['version'].Value
            }
        }
        return [pscustomobject]@{
            Frameworks  = $frameworks
            RollForward = [string]$config.runtimeOptions.rollForward
        }
    }

    function Get-MakuSupportStatus {
        param([int]$Major, [int]$Minor)
        try {
            $metadata = Invoke-MakuJson -Uri ('https://builds.dotnet.microsoft.com/dotnet/release-metadata/{0}.{1}/releases.json' -f $Major, $Minor) -Source 'Microsoft'
            $phase = [string]$metadata.'support-phase'
            $eolDate = [string]$metadata.'eol-date'
            $isEol = $phase -eq 'eol'
            if (-not $isEol -and -not [string]::IsNullOrWhiteSpace($eolDate)) {
                try {
                    $parsedDate = [datetime]::Parse($eolDate, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal)
                    $isEol = $parsedDate -lt [datetime]::UtcNow
                }
                catch {
                }
            }
            return [pscustomobject]@{
                Phase   = $phase
                EolDate = $eolDate
                IsEol   = $isEol
            }
        }
        catch {
            return $null
        }
    }

    function Select-MakuPortableAsset {
        param($Release)
        $assets = @($Release.assets | Where-Object { $null -ne $_ })
        $zips = @($assets | Where-Object {
            $_.state -eq 'uploaded' -and
            $_.name -match '(?i)^MakuTweaker.*\.zip$' -and
            $_.name -notmatch '(?i)(setup|installer|source|src)'
        })
        if ($zips.Count -eq 0) {
            throw "В релизе $($Release.tag_name) нет официального portable ZIP-архива MakuTweaker."
        }
        if ($zips.Count -eq 1) { return $zips[0] }
        $preferred = @($zips | Where-Object { $_.name -notmatch '(?i)(x86|arm64|aarch64|legacy)' })
        if ($preferred.Count -eq 1) { return $preferred[0] }
        $names = ($zips | ForEach-Object { $_.name }) -join ', '
        throw "В релизе $($Release.tag_name) несколько подходящих ZIP-архивов: $names. Не удалось однозначно выбрать portable-архив."
    }

    function Write-MakuRuntimeDiagnostic {
        param(
            $RequiredFrameworks,
            $RuntimeState,
            $Support,
            [string]$ReleaseLabel
        )
        $desktopRequired = @($RequiredFrameworks | Where-Object { $_.Name -eq 'Microsoft.WindowsDesktop.App' })[0]
        if ($null -eq $desktopRequired) { $desktopRequired = @($RequiredFrameworks)[0] }
        $major = $desktopRequired.Version.Major
        $minor = $desktopRequired.Version.Minor

        Write-MakuError "не найден совместимый .NET Desktop Runtime x64 для $ReleaseLabel."
        Write-Host ("Требуется .NET Desktop Runtime {0}.{1} (x64)." -f $major, $minor)
        Write-Host ("Обнаружено: {0}" -f (Get-MakuInstalledRuntimeSummary $RuntimeState))
        Write-Host ("Установите Desktop Runtime: https://dotnet.microsoft.com/download/dotnet/{0}.{1}" -f $major, $minor)
        if ($null -ne $RuntimeState -and -not [string]::IsNullOrWhiteSpace($RuntimeState.Error)) {
            Write-Host $RuntimeState.Error
        }
        if ($null -ne $Support -and $Support.IsEol) {
            $eolText = if ([string]::IsNullOrWhiteSpace($Support.EolDate)) { '' } else { " (дата окончания поддержки: $($Support.EolDate))" }
            Write-MakuWarning "внимание: .NET $major.$minor больше не поддерживается$eolText. Обновления безопасности для этого канала не выпускаются."
        }
    }

    # QueryFullProcessImageName with PROCESS_QUERY_LIMITED_INFORMATION is enough
    # to read an image path; unlike MainModule it does not require PROCESS_VM_READ.
    function Initialize-MakuProcessNative {
        if ('PsComa.MakuProcessNative' -as [type]) { return }
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace PsComa
{
    public static class MakuProcessNative
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct FileTime
        {
            public uint Low;
            public uint High;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern IntPtr OpenProcess(uint access, bool inherit, int processId);

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        public static extern bool QueryFullProcessImageName(IntPtr handle, uint flags, StringBuilder name, ref int size);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetProcessTimes(IntPtr handle, out FileTime creation, out FileTime exit, out FileTime kernel, out FileTime user);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr handle);
    }
}
'@
    }

    function ConvertTo-MakuNormalizedPath {
        param([string]$Path)
        if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
        try {
            $separators = [char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
            return [IO.Path]::GetFullPath($Path).TrimEnd($separators)
        }
        catch {
            return $null
        }
    }

    function Get-MakuProcessIdentity {
        param(
            [int]$ProcessId,
            [int]$SessionId
        )
        $identity = [pscustomobject]@{
            Id           = $ProcessId
            SessionId    = $SessionId
            Path         = $null
            CreationTime = $null
            Error        = $null
        }
        try {
            Initialize-MakuProcessNative
        }
        catch {
            $identity.Error = "Не удалось подготовить проверку путей процессов: $($_.Exception.Message)"
            return $identity
        }

        $handle = [PsComa.MakuProcessNative]::OpenProcess(0x1000, $false, $ProcessId)
        if ($handle -eq [IntPtr]::Zero) {
            $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
            $identity.Error = "OpenProcess (PID $ProcessId) вернул ошибку ${code}: $([ComponentModel.Win32Exception]::new($code).Message)"
            return $identity
        }

        try {
            $buffer = [Text.StringBuilder]::new(32768)
            $size = $buffer.Capacity
            if (-not [PsComa.MakuProcessNative]::QueryFullProcessImageName($handle, 0, $buffer, [ref]$size)) {
                $code = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                $identity.Error = "QueryFullProcessImageName (PID $ProcessId) вернул ошибку ${code}: $([ComponentModel.Win32Exception]::new($code).Message)"
                return $identity
            }
            $identity.Path = $buffer.ToString()

            $creation = [PsComa.MakuProcessNative+FileTime]::new()
            $exitTime = [PsComa.MakuProcessNative+FileTime]::new()
            $kernel = [PsComa.MakuProcessNative+FileTime]::new()
            $user = [PsComa.MakuProcessNative+FileTime]::new()
            if ([PsComa.MakuProcessNative]::GetProcessTimes($handle, [ref]$creation, [ref]$exitTime, [ref]$kernel, [ref]$user)) {
                $ticks = ([long]$creation.High -shl 32) -bor [long]$creation.Low
                if ($ticks -gt 0) {
                    $identity.CreationTime = [datetime]::FromFileTimeUtc($ticks)
                }
            }
        }
        catch {
            $identity.Error = "Не удалось получить сведения о процессе PID $($ProcessId): $($_.Exception.Message)"
        }
        finally {
            $null = [PsComa.MakuProcessNative]::CloseHandle($handle)
        }
        return $identity
    }

    function Test-MakuProcessIdentity {
        param(
            $Identity,
            [string]$NormalizedExecutablePath,
            [int]$SessionId
        )
        if ($null -eq $Identity -or -not [string]::IsNullOrWhiteSpace($Identity.Error)) { return $false }
        if ($Identity.SessionId -ne $SessionId) { return $false }
        $candidatePath = ConvertTo-MakuNormalizedPath $Identity.Path
        if ([string]::IsNullOrWhiteSpace($candidatePath)) { return $false }
        return [string]::Equals($candidatePath, $NormalizedExecutablePath, [StringComparison]::OrdinalIgnoreCase)
    }

    function Get-MakuSessionCandidates {
        param([string]$ProcessName)
        $candidates = @()
        foreach ($candidate in @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)) {
            $candidateSession = $null
            $sessionError = $null
            try {
                $candidateSession = $candidate.SessionId
            }
            catch {
                $sessionError = $_.Exception.Message
            }
            $candidates += [pscustomobject]@{
                Id           = $candidate.Id
                SessionId    = $candidateSession
                SessionError = $sessionError
            }
        }
        return $candidates
    }

    # PIDs are not treated as stable identity: every poll resolves the image path
    # again, so a reused PID with another executable is ignored. CreationTime is
    # kept in the identity for diagnostics and to distinguish process instances.
    function Wait-MakuTweakerSession {
        param(
            $Process,
            [string]$ExecutablePath,
            [string]$ProcessName,
            [int]$SessionId,
            [int]$RestartGraceSeconds = 10
        )
        $normalizedExecutablePath = ConvertTo-MakuNormalizedPath $ExecutablePath
        if ([string]::IsNullOrWhiteSpace($normalizedExecutablePath)) {
            return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = 'Не удалось нормализовать путь запуска MakuTweaker.' }
        }

        try {
            $everConfirmed = $false
            $initialProcess = Get-Process -Id $Process.Id -ErrorAction SilentlyContinue
            if ($null -ne $initialProcess) {
                $initialSession = $null
                $initialSessionError = $null
                try {
                    $initialSession = $initialProcess.SessionId
                }
                catch {
                    $initialSessionError = $_.Exception.Message
                }
                if ($null -eq $initialSession) {
                    try { $Process.WaitForExit() } catch { }
                    return [pscustomobject]@{
                        Safe          = $false
                        EverConfirmed = $false
                        Reason        = "Не удалось определить сеанс запущенного процесса: $initialSessionError"
                    }
                }
                if ($initialSession -ne $SessionId) {
                    try { $Process.WaitForExit() } catch { }
                    return [pscustomobject]@{
                        Safe          = $false
                        EverConfirmed = $false
                        Reason        = "Запущенный процесс находится в другом сеансе Windows: $initialSession."
                    }
                }
                $initialIdentity = Get-MakuProcessIdentity -ProcessId $Process.Id -SessionId $initialSession
                if (-not [string]::IsNullOrWhiteSpace($initialIdentity.Error)) {
                    if ($null -ne (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue)) {
                        try { $Process.WaitForExit() } catch { }
                        return [pscustomobject]@{
                            Safe          = $false
                            EverConfirmed = $false
                            Reason        = "Не удалось получить полный путь запущенного процесса: $($initialIdentity.Error)"
                        }
                    }
                }
                elseif (Test-MakuProcessIdentity -Identity $initialIdentity -NormalizedExecutablePath $normalizedExecutablePath -SessionId $initialSession) {
                    $everConfirmed = $true
                }
            }
            try { $Process.WaitForExit() } catch { }
            $emptySince = $null
            while ($true) {
                $confirmed = @()
                $unknown = @()
                foreach ($candidate in @(Get-MakuSessionCandidates -ProcessName $ProcessName)) {
                    if ($null -ne $candidate.SessionError -or $null -eq $candidate.SessionId) {
                        $errorText = if ($null -ne $candidate.SessionError) { $candidate.SessionError } else { 'идентификатор сеанса недоступен' }
                        $unknown += [pscustomobject]@{
                            Id           = $candidate.Id
                            SessionId    = $null
                            Path         = $null
                            CreationTime = $null
                            Error        = "Не удалось определить сеанс процесса: $errorText"
                        }
                        continue
                    }
                    if ($candidate.SessionId -ne $SessionId) { continue }
                    $identity = Get-MakuProcessIdentity -ProcessId $candidate.Id -SessionId $candidate.SessionId
                    if (-not [string]::IsNullOrWhiteSpace($identity.Error)) {
                        $unknown += $identity
                        continue
                    }
                    if (Test-MakuProcessIdentity -Identity $identity -NormalizedExecutablePath $normalizedExecutablePath -SessionId $SessionId) {
                        $confirmed += $identity
                    }
                }

                if ($confirmed.Count -gt 0) {
                    $everConfirmed = $true
                    $emptySince = $null
                    Start-Sleep -Milliseconds 500
                    continue
                }
                if ($unknown.Count -gt 0) {
                    $details = ($unknown | ForEach-Object { "PID $($_.Id): $($_.Error)" }) -join '; '
                    return [pscustomobject]@{
                        Safe          = $false
                        EverConfirmed = $everConfirmed
                        Reason        = "Не удалось получить полный путь процесса: $details"
                    }
                }
                if ($null -eq $emptySince) { $emptySince = Get-Date }
                if (((Get-Date) - $emptySince).TotalSeconds -ge $RestartGraceSeconds) {
                    return [pscustomobject]@{
                        Safe          = $true
                        EverConfirmed = $everConfirmed
                        Reason        = $null
                    }
                }
                Start-Sleep -Milliseconds 300
            }
        }
        catch {
            return [pscustomobject]@{
                Safe          = $false
                EverConfirmed = $false
                Reason        = "Ошибка мониторинга MakuTweaker: $($_.Exception.Message)"
            }
        }
    }

    $originalTls = [Net.ServicePointManager]::SecurityProtocol
    $tempDir = $null
    $supportWarningShown = $false
    $runtimeMechanismWarningShown = $false
    $cleanupAllowed = $true

    try {
        try {
            [Net.ServicePointManager]::SecurityProtocol = $originalTls -bor [Net.SecurityProtocolType]::Tls12
        }
        catch {
        }

        Write-MakuNotice 'получение последнего стабильного релиза...'
        $release = Invoke-MakuJson -Uri $makuApiUrl -Source 'GitHub'
        if ($null -eq $release -or [string]::IsNullOrWhiteSpace([string]$release.tag_name)) {
            throw 'GitHub вернул некорректные данные о последнем релизе.'
        }
        if ($release.draft -or $release.prerelease) {
            throw 'Последний релиз помечен как черновик или предварительный.'
        }
        Write-MakuNotice ("последний стабильный релиз: {0}" -f $release.tag_name)

        $asset = Select-MakuPortableAsset $release
        $digestMatch = [regex]::Match([string]$asset.digest, '^sha256:(?<hash>[0-9a-fA-F]{64})$')
        if (-not $digestMatch.Success) {
            throw "В метаданных релиза нет корректного SHA-256 для $($asset.name)."
        }
        $expectedHash = $digestMatch.Groups['hash'].Value

        $earlyRequiredFrameworks = Get-MakuRequiredRuntimeFromProject $release.tag_name
        $runtimeState = Get-MakuRuntimeState
        $support = $null

        if ($null -ne $earlyRequiredFrameworks) {
            $desktopRequired = @($earlyRequiredFrameworks | Where-Object { $_.Name -eq 'Microsoft.WindowsDesktop.App' })[0]
            $support = Get-MakuSupportStatus $desktopRequired.Version.Major $desktopRequired.Version.Minor
            if (-not (Test-MakuRuntimeRequirement -RuntimeState $runtimeState -RequiredFrameworks $earlyRequiredFrameworks -RollForward '')) {
                Write-MakuRuntimeDiagnostic -RequiredFrameworks $earlyRequiredFrameworks -RuntimeState $runtimeState -Support $support -ReleaseLabel $release.tag_name
                return
            }
            Write-MakuNotice ("найден .NET Desktop Runtime x64: {0}" -f (Get-MakuInstalledRuntimeSummary $runtimeState))
            if ($runtimeState.Mechanism -eq 'DOTNET_ROOT_X64') {
                Write-MakuWarning 'совместимый Runtime найден через DOTNET_ROOT_X64; при штатном повышении прав Windows может не передать эту переменную приложению. Если запуск не удастся, установите .NET Desktop Runtime x64 системно.'
                $runtimeMechanismWarningShown = $true
            }
            if ($null -ne $support -and $support.IsEol) {
                $eolText = if ([string]::IsNullOrWhiteSpace($support.EolDate)) { '' } else { " (дата окончания поддержки: $($support.EolDate))" }
                Write-MakuWarning ("внимание: .NET {0}.{1} больше не поддерживается{2}." -f $desktopRequired.Version.Major, $desktopRequired.Version.Minor, $eolText)
                $supportWarningShown = $true
            }
        }

        try {
            Initialize-MakuProcessNative
        }
        catch {
            Write-MakuError "не удалось подготовить мониторинг процессов MakuTweaker: $($_.Exception.Message)"
            return
        }

        $tempDir = Join-Path ([IO.Path]::GetTempPath()) ('ps-coma-makutweaker-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tempDir -ErrorAction Stop | Out-Null
        $zipPath = Join-Path $tempDir 'MakuTweaker.zip'

        Write-MakuNotice ("скачивание {0}..." -f $asset.name)
        Save-MakuDownload -Uri $asset.browser_download_url -Path $zipPath
        $actualHash = Get-MakuSha256 $zipPath
        if (-not [string]::Equals($actualHash, $expectedHash, [StringComparison]::OrdinalIgnoreCase)) {
            throw "SHA-256 не совпал: ожидался $expectedHash, получен $actualHash. Архив не будет распакован."
        }
        Write-MakuNotice 'SHA-256 совпал.'

        $extractDir = Join-Path $tempDir 'app'
        New-Item -ItemType Directory -Path $extractDir -ErrorAction Stop | Out-Null
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop | Out-Null
            [IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extractDir)
        }
        catch {
            throw "Не удалось распаковать архив: $($_.Exception.Message)"
        }

        $exeFiles = @(Get-ChildItem -LiteralPath $extractDir -Recurse -File -Filter 'MakuTweaker.exe' -ErrorAction SilentlyContinue)
        if ($exeFiles.Count -ne 1) {
            throw "В архиве ожидался один MakuTweaker.exe, найдено: $($exeFiles.Count)."
        }
        $exePath = $exeFiles[0].FullName
        $appDir = $exeFiles[0].DirectoryName
        foreach ($requiredFile in @('MakuTweaker.dll', 'MakuTweaker.runtimeconfig.json', 'MakuTweaker.deps.json')) {
            if (-not (Test-Path -LiteralPath (Join-Path $appDir $requiredFile) -PathType Leaf)) {
                throw "В архиве отсутствует $requiredFile рядом с MakuTweaker.exe."
            }
        }
        if ((Get-MakuPeMachine $exePath) -ne 0x8664) {
            throw 'MakuTweaker.exe не является x64-приложением; эта сборка не поддерживается.'
        }
        if (-not [Environment]::Is64BitOperatingSystem) {
            throw 'MakuTweaker требует 64-битную версию Windows.'
        }

        $runtimeConfig = Get-MakuRequiredFrameworks (Join-Path $appDir 'MakuTweaker.runtimeconfig.json')
        if ($runtimeConfig.Frameworks.Count -gt 0) {
            $desktopRequired = @($runtimeConfig.Frameworks | Where-Object { $_.Name -eq 'Microsoft.WindowsDesktop.App' })[0]
            if ($null -eq $desktopRequired) { $desktopRequired = @($runtimeConfig.Frameworks)[0] }
            if ($null -eq $support) {
                $support = Get-MakuSupportStatus $desktopRequired.Version.Major $desktopRequired.Version.Minor
            }
            if (-not (Test-MakuRuntimeRequirement -RuntimeState $runtimeState -RequiredFrameworks $runtimeConfig.Frameworks -RollForward $runtimeConfig.RollForward)) {
                Write-MakuRuntimeDiagnostic -RequiredFrameworks $runtimeConfig.Frameworks -RuntimeState $runtimeState -Support $support -ReleaseLabel $release.tag_name
                return
            }
            if ($runtimeState.Mechanism -eq 'DOTNET_ROOT_X64' -and -not $runtimeMechanismWarningShown) {
                Write-MakuWarning 'совместимый Runtime найден через DOTNET_ROOT_X64; при штатном повышении прав Windows может не передать эту переменную приложению. Если запуск не удастся, установите .NET Desktop Runtime x64 системно.'
                $runtimeMechanismWarningShown = $true
            }
            if ($null -ne $support -and $support.IsEol -and -not $supportWarningShown) {
                $eolText = if ([string]::IsNullOrWhiteSpace($support.EolDate)) { '' } else { " (дата окончания поддержки: $($support.EolDate))" }
                Write-MakuWarning ("внимание: .NET {0}.{1} больше не поддерживается{2}." -f $desktopRequired.Version.Major, $desktopRequired.Version.Minor, $eolText)
                $supportWarningShown = $true
            }
        }

        $processName = [IO.Path]::GetFileNameWithoutExtension($exePath)
        $sessionId = [Diagnostics.Process]::GetCurrentProcess().SessionId
        $normalizedExePath = ConvertTo-MakuNormalizedPath $exePath

        $ownExisting = @()
        $otherExisting = @()
        $unknownExisting = @()
        foreach ($candidate in @(Get-MakuSessionCandidates -ProcessName $processName)) {
            if ($null -ne $candidate.SessionError -or $null -eq $candidate.SessionId) {
                $errorText = if ($null -ne $candidate.SessionError) { $candidate.SessionError } else { 'идентификатор сеанса недоступен' }
                $unknownExisting += [pscustomobject]@{
                    Id           = $candidate.Id
                    SessionId    = $null
                    Path         = $null
                    CreationTime = $null
                    Error        = "Не удалось определить сеанс процесса: $errorText"
                }
                continue
            }
            if ($candidate.SessionId -ne $sessionId) { continue }
            $identity = Get-MakuProcessIdentity -ProcessId $candidate.Id -SessionId $candidate.SessionId
            if (-not [string]::IsNullOrWhiteSpace($identity.Error)) {
                $unknownExisting += $identity
            }
            elseif (Test-MakuProcessIdentity -Identity $identity -NormalizedExecutablePath $normalizedExePath -SessionId $sessionId) {
                $ownExisting += $identity
            }
            else {
                $otherExisting += $identity
            }
        }
        if ($ownExisting.Count -gt 0) {
            Write-MakuWarning 'этот экземпляр MakuTweaker уже запущен. Закройте его и повторите запуск.'
            return
        }
        if ($otherExisting.Count -gt 0) {
            Write-MakuNotice 'обнаружен другой экземпляр MakuTweaker; новый экземпляр может завершиться из-за single-instance.'
        }
        if ($unknownExisting.Count -gt 0) {
            Write-MakuWarning 'не удалось проверить путь уже запущенного процесса MakuTweaker; новый экземпляр может завершиться из-за single-instance.'
        }

        Write-MakuNotice 'запуск MakuTweaker...'
        $startInfo = [Diagnostics.ProcessStartInfo]::new($exePath)
        $startInfo.UseShellExecute = $true
        $startInfo.WorkingDirectory = $appDir
        $startInfo.Verb = 'open'
        $cleanupAllowed = $false
        try {
            $process = [Diagnostics.Process]::Start($startInfo)
        }
        catch [System.ComponentModel.Win32Exception] {
            if ($_.Exception.NativeErrorCode -eq 1223) {
                $cleanupAllowed = $true
                Write-MakuWarning 'запуск отменён в окне UAC.'
                return
            }
            throw "Не удалось запустить MakuTweaker: $($_.Exception.Message)"
        }
        if ($null -eq $process) {
            throw 'Windows не вернул процесс MakuTweaker после запуска.'
        }

        $waitResult = Wait-MakuTweakerSession -Process $process -ExecutablePath $exePath -ProcessName $processName -SessionId $sessionId -RestartGraceSeconds $makuRestartGraceSeconds
        if ($waitResult.Safe) {
            $cleanupAllowed = $true
            if ($waitResult.EverConfirmed) {
                Write-MakuNotice 'приложение завершено.'
            }
            else {
                Write-MakuWarning 'MakuTweaker завершился сразу; возможно, уже запущен другой экземпляр.'
            }
        }
        else {
            Write-MakuWarning 'не удалось безопасно подтвердить завершение MakuTweaker.'
            Write-MakuWarning ("причина: {0}" -f $waitResult.Reason)
            Write-MakuWarning 'временный каталог не будет удалён автоматически, чтобы не затронуть работающий экземпляр.'
        }
    }
    catch {
        Write-MakuError $_.Exception.Message
    }
    finally {
        try {
            [Net.ServicePointManager]::SecurityProtocol = $originalTls
        }
        catch {
        }
        if (-not [string]::IsNullOrWhiteSpace($tempDir) -and (Test-Path -LiteralPath $tempDir)) {
            if (-not $cleanupAllowed) {
                Write-MakuWarning "временный каталог оставлен: $tempDir"
            }
            else {
                $removed = $false
                for ($attempt = 0; $attempt -lt 10; $attempt++) {
                    try {
                        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction Stop
                        $removed = $true
                        break
                    }
                    catch {
                        Start-Sleep -Milliseconds 300
                    }
                }
                if (-not $removed) {
                    Write-MakuWarning "не удалось удалить временные файлы: $tempDir"
                }
            }
        }
    }
}
