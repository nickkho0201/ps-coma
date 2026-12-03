& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $cdiReleaseUrl = 'https://sourceforge.net/projects/crystaldiskinfo/best_release.json'
    $cdiDownloadBase = 'https://downloads.sourceforge.net/project/crystaldiskinfo'
    $cdiUserAgent = 'PS-COMA'
    $cdiMaxMetadataBytes = 2MB
    $cdiMaxArchiveBytes = 200MB
    $cdiMaxExtractedBytes = 300MB
    $cdiMaxEntries = 5000
    $cdiMaxEntryBytes = 32MB
    $cdiGraceSeconds = 5
    $cdiHttpTimeout = [TimeSpan]::FromMinutes(15)

    function Write-CdiNotice {
        param([string]$Message)
        Write-Host "CrystalDiskInfo: $Message"
    }

    function Write-CdiWarning {
        param([string]$Message)
        Write-Host "CrystalDiskInfo: $Message" -ForegroundColor Yellow
    }

    function Write-CdiError {
        param([string]$Message)
        Write-Host "CrystalDiskInfo: $Message" -ForegroundColor Red
    }

    # SourceForge redirects the project path to a mirror under *.dl.sourceforge.net.
    function Test-CdiTrustedUri {
        param($Uri)
        if ($Uri -isnot [System.Uri]) { return $false }
        if ($Uri.Scheme -ne 'https') { return $false }
        if ($Uri.Port -ne 443) { return $false }
        if (-not [string]::IsNullOrEmpty($Uri.UserInfo)) { return $false }
        $hostName = $Uri.Host.ToLowerInvariant()
        if ($hostName -eq 'sourceforge.net') { return $true }
        if ($hostName.EndsWith('.sourceforge.net')) { return $true }
        return $false
    }

    # Cancellation bounds both the response headers and every body read; the
    # HttpClient.Timeout alone does not cover a streamed body.
    function Invoke-CdiHttpsBytes {
        param(
            [string]$Uri,
            [string]$PathPrefix,
            [int64]$MaxBytes,
            [int]$MaxRedirects = 5
        )
        $current = [System.Uri]$Uri
        for ($attempt = 0; $attempt -le $MaxRedirects; $attempt++) {
            if (-not (Test-CdiTrustedUri $current)) {
                throw "Адрес вне разрешённого списка SourceForge: $($current.AbsoluteUri)"
            }
            if (-not [string]::IsNullOrWhiteSpace($PathPrefix) -and
                -not $current.AbsolutePath.StartsWith($PathPrefix, [StringComparison]::Ordinal)) {
                throw "Неожидаемый путь SourceForge: $($current.AbsolutePath)"
            }
            $cancellation = [System.Threading.CancellationTokenSource]::new($cdiHttpTimeout)
            try {
                $response = $cdiClient.GetAsync($current, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead, $cancellation.Token).GetAwaiter().GetResult()
                try {
                    $status = [int]$response.StatusCode
                    if ($status -ge 300 -and $status -lt 400) {
                        $location = $response.Headers.Location
                        if ($null -eq $location) {
                            throw 'SourceForge вернул перенаправление без адреса.'
                        }
                        if ($location.IsAbsoluteUri) {
                            $current = $location
                        }
                        else {
                            $current = [System.Uri]::new($current, $location)
                        }
                        continue
                    }
                    if ($status -ne 200) {
                        throw "SourceForge ответил кодом ${status}."
                    }
                    $mediaType = ''
                    if ($null -ne $response.Content.Headers.ContentType) {
                        $mediaType = [string]$response.Content.Headers.ContentType.MediaType
                    }
                    if ($mediaType -match '^(?i)text/' -or $mediaType -match '(?i)html') {
                        throw "SourceForge вернул $mediaType вместо файла."
                    }
                    $declaredLength = $response.Content.Headers.ContentLength
                    if ($null -eq $declaredLength) {
                        throw 'SourceForge не сообщил размер ответа.'
                    }
                    if ([int64]$declaredLength -gt $MaxBytes) {
                        throw 'Ответ SourceForge больше допустимого размера.'
                    }
                    $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
                    try {
                        $memory = [System.IO.MemoryStream]::new()
                        try {
                            $buffer = [byte[]]::new(81920)
                            [int64]$total = 0
                            $deadline = [datetime]::UtcNow.Add($cdiHttpTimeout)
                            while ($true) {
                                $remaining = ($deadline - [datetime]::UtcNow).TotalMilliseconds
                                if ($remaining -le 0) {
                                    throw 'Истёк срок ожидания ответа SourceForge.'
                                }
                                $readTask = $stream.ReadAsync($buffer, 0, $buffer.Length)
                                if (-not $readTask.Wait([int][Math]::Min($remaining, [int]::MaxValue))) {
                                    throw 'Истёк срок ожидания ответа SourceForge.'
                                }
                                $read = $readTask.Result
                                if ($read -le 0) { break }
                                $total += $read
                                if ($total -gt $MaxBytes) {
                                    throw 'Ответ SourceForge больше допустимого размера.'
                                }
                                $memory.Write($buffer, 0, $read)
                            }
                            if ($total -ne [int64]$declaredLength) {
                                throw 'Размер ответа SourceForge не совпал с заголовком.'
                            }
                            return [pscustomobject]@{
                                Bytes     = $memory.ToArray()
                                Length    = $total
                                MediaType = $mediaType
                            }
                        }
                        finally {
                            $memory.Dispose()
                        }
                    }
                    finally {
                        $stream.Dispose()
                    }
                }
                finally {
                    $response.Dispose()
                }
            }
            catch [System.OperationCanceledException] {
                throw 'Истёк срок ожидания ответа SourceForge.'
            }
            finally {
                $cancellation.Dispose()
            }
        }
        throw 'SourceForge перенаправлял запрос слишком много раз.'
    }

    function Invoke-CdiRestJson {
        param([string]$Uri)
        $payload = Invoke-CdiHttpsBytes -Uri $Uri -MaxBytes $cdiMaxMetadataBytes
        $text = [System.Text.Encoding]::UTF8.GetString($payload.Bytes)
        if ([string]::IsNullOrWhiteSpace($text)) {
            throw 'SourceForge вернул пустой ответ с метаданными.'
        }
        if ($text.TrimStart().StartsWith('<')) {
            throw 'SourceForge вернул HTML вместо JSON с метаданными.'
        }
        try {
            return ($text | ConvertFrom-Json)
        }
        catch {
            throw "Не удалось разобрать JSON SourceForge: $($_.Exception.Message)"
        }
    }

    function Select-CdiReleaseAsset {
        param($Metadata)
        if ($null -eq $Metadata) { throw 'SourceForge не вернул метаданные релиза.' }
        $release = $Metadata.release
        if ($null -eq $release) { throw 'В ответе SourceForge нет блока release.' }

        $fileNameInfo = [string]$release.filename
        $match = [regex]::Match($fileNameInfo, '^/(?<version>\d+\.\d+\.\d+)/CrystalDiskInfo(?<parts>\d+_\d+_\d+)\.zip$')
        if (-not $match.Success) {
            throw "Неожидаемое имя файла релиза: $fileNameInfo"
        }
        $version = $match.Groups['version'].Value
        $parts = $match.Groups['parts'].Value
        if ($parts -ne ($version -replace '\.', '_')) {
            throw "Имя файла $fileNameInfo не совпадает с версией $version."
        }
        $fileName = 'CrystalDiskInfo' + $parts + '.zip'

        $sha256 = ([string]$release.sha256sum).ToLowerInvariant()
        if ($sha256 -notmatch '^[0-9a-f]{64}$') {
            throw 'В метаданных релиза нет корректного SHA-256.'
        }
        $bytes = 0
        if (-not [int64]::TryParse([string]$release.bytes, [ref]$bytes)) {
            throw 'В метаданных релиза нет корректного размера файла.'
        }
        if ($bytes -le 0 -or $bytes -gt $cdiMaxArchiveBytes) {
            throw "Неожидаемый размер архива в метаданных: $bytes байт."
        }
        if ([string]$release.mime_type -notmatch '(?i)zip' -or [string]$release.file_type -notmatch '(?i)zip') {
            throw 'Метаданные релиза не описывают ZIP-архив.'
        }

        $declaredUrl = [string]$release.url
        $expectedPath = "/projects/crystaldiskinfo/files/$version/$fileName/download"
        $declaredUri = $null
        if (-not [System.Uri]::TryCreate($declaredUrl, [System.UriKind]::Absolute, [ref]$declaredUri)) {
            throw 'В метаданных релиза нет корректного адреса.'
        }
        if ($declaredUri.Scheme -ne 'https' -or $declaredUri.Host -ne 'sourceforge.net' -or $declaredUri.AbsolutePath -ne $expectedPath) {
            throw "Адрес релиза в метаданных не совпадает с ожидаемым: $declaredUrl"
        }

        return [pscustomobject]@{
            Version  = $version
            FileName = $fileName
            Sha256   = $sha256
            Bytes    = [int64]$bytes
            Uri      = "$cdiDownloadBase/$version/$fileName"
        }
    }

    function Save-CdiDownload {
        param(
            [string]$Uri,
            [string]$Path,
            [int64]$ExpectedBytes
        )
        $payload = Invoke-CdiHttpsBytes -Uri $Uri -PathPrefix '/project/crystaldiskinfo/' -MaxBytes $ExpectedBytes
        if ($payload.Length -ne $ExpectedBytes) {
            throw "Размер архива не совпал: ожидался $ExpectedBytes, получен $($payload.Length)."
        }
        $file = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $file.Write($payload.Bytes, 0, $payload.Bytes.Length)
        }
        finally {
            $file.Dispose()
        }
        if ((Get-Item -LiteralPath $Path).Length -ne $ExpectedBytes) {
            throw 'Размер скачанного архива не совпал с метаданными.'
        }
    }

    function Get-CdiSha256 {
        param([string]$Path)
        $stream = [System.IO.File]::OpenRead($Path)
        try {
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $hash = $sha.ComputeHash($stream)
            }
            finally {
                $sha.Dispose()
            }
            return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
        }
        finally {
            $stream.Dispose()
        }
    }

    function Get-CdiPeMachine {
        param([string]$Path)
        $stream = $null
        try {
            $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $reader = [System.IO.BinaryReader]::new($stream)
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

    # The publisher is proven by the exact subject identity, not by a thumbprint.
    function Test-CdiSignature {
        param([string]$Path)
        $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        if ($null -eq $signature -or $signature.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
            return $false
        }
        $certificate = $signature.SignerCertificate
        if ($null -eq $certificate) { return $false }
        $simpleName = $null
        try {
            $simpleName = $certificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false)
        }
        catch {
            return $false
        }
        if ($simpleName -ne 'CrystalMark Inc.') { return $false }
        $distinguishedName = $null
        try {
            $distinguishedName = [System.Security.Cryptography.X509Certificates.X500DistinguishedName]::new($certificate.Subject).Name
        }
        catch {
            return $false
        }
        if ($distinguishedName -notmatch '(^|,\s*)CN=CrystalMark Inc\.(,|$)') { return $false }
        if ($distinguishedName -notmatch '(^|,\s*)O=CrystalMark Inc\.(,|$)') { return $false }
        return $true
    }

    function Test-CdiApplicationLayout {
        param(
            [string]$Directory,
            [string]$Version
        )
        $expectedMachines = @{
            'DiskInfo32.exe'  = 0x014C
            'DiskInfo64.exe'  = 0x8664
            'DiskInfoA64.exe' = 0xAA64
        }
        foreach ($name in @('DiskInfo32.exe', 'DiskInfo64.exe', 'DiskInfoA64.exe')) {
            $path = Join-Path $Directory $name
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                throw "В архиве отсутствует $name."
            }
            $machine = Get-CdiPeMachine $path
            if ($machine -ne $expectedMachines[$name]) {
                throw ("Файл {0} имеет неожидаемую архитектуру PE (0x{1:X4})." -f $name, $machine)
            }
            if (-not (Test-CdiSignature $path)) {
                throw "Подпись $name недействительна или издатель не CrystalMark Inc."
            }
            $versionInfo = (Get-Item -LiteralPath $path).VersionInfo
            if ([string]$versionInfo.ProductName -ne 'CrystalDiskInfo') {
                throw "Неожидаемое имя продукта в $name."
            }
            if (-not ([string]$versionInfo.FileVersion).StartsWith($Version, [StringComparison]::Ordinal)) {
                throw "Версия $name не совпадает с версией релиза $Version."
            }
        }
        if (-not (Test-Path -LiteralPath (Join-Path $Directory 'ReadMe.txt') -PathType Leaf)) {
            throw 'В архиве отсутствует ReadMe.txt.'
        }
        foreach ($relative in @('CdiResource\AlertMail.exe', 'CdiResource\opus\opusdec.exe')) {
            if (-not (Test-Path -LiteralPath (Join-Path $Directory $relative) -PathType Leaf)) {
                throw "В архиве отсутствует $relative."
            }
        }
        foreach ($relative in @('CdiResource\dialog', 'CdiResource\language', 'CdiResource\themes', 'CdiResource\dll', 'License')) {
            if (-not (Test-Path -LiteralPath (Join-Path $Directory $relative) -PathType Container)) {
                throw "В архиве отсутствует каталог $relative."
            }
        }
        $languages = @(Get-ChildItem -LiteralPath (Join-Path $Directory 'CdiResource\language') -Filter '*.lang' -File -ErrorAction SilentlyContinue)
        if ($languages.Count -eq 0) {
            throw 'В архиве нет файлов языковых ресурсов.'
        }
        foreach ($relative in @('DiskInfo32.exe', 'DiskInfo64.exe', 'DiskInfoA64.exe', 'ReadMe.txt')) {
            $item = Get-Item -LiteralPath (Join-Path $Directory $relative) -Force
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Файл $relative является точкой повторной обработки."
            }
        }
    }

    function Get-CdiArchitectureName {
        param([int]$Machine)
        switch ($Machine) {
            0x014C { return 'x86' }
            0x8664 { return 'x64' }
            0xAA64 { return 'ARM64' }
            default { return $null }
        }
    }

    # SYSTEM_INFO.wProcessorArchitecture uses PROCESSOR_ARCHITECTURE_* values
    # (AMD64=9, ARM64=12, INTEL=0), not PE machine ids.
    function Get-CdiProcessorArchitectureName {
        param([int]$Architecture)
        switch ($Architecture) {
            0 { return 'x86' }
            9 { return 'x64' }
            12 { return 'ARM64' }
            default { return $null }
        }
    }

    # IsWow64Process2 is authoritative for the native architecture. Only when the
    # API is absent (before Windows 10 1709) is GetNativeSystemInfo used, and a
    # failing API is never replaced by environment guesses.
    function Get-CdiNativeArchitecture {
        $nativeMachine = [uint16]0
        $processMachine = [uint16]0
        try {
            if ([PsComa.CdiNative]::IsWow64Process2([PsComa.CdiNative]::GetCurrentProcess(), [ref]$processMachine, [ref]$nativeMachine)) {
                $name = Get-CdiArchitectureName ([int]$nativeMachine)
                if ($null -eq $name) {
                    throw ("Windows сообщил неизвестную нативную архитектуру: 0x{0:X4}." -f $nativeMachine)
                }
                return [pscustomobject]@{ Architecture = $name; Source = 'IsWow64Process2' }
            }
            $error = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw "IsWow64Process2 вернул ошибку ${error}."
        }
        catch [System.EntryPointNotFoundException] {
            $info = New-Object PsComa.CdiNative+SystemInfo
            [PsComa.CdiNative]::GetNativeSystemInfo([ref]$info)
            $name = Get-CdiProcessorArchitectureName ([int]$info.ProcessorArchitecture)
            if ($null -eq $name) {
                throw ("GetNativeSystemInfo вернул неизвестную архитектуру: 0x{0:X4}." -f $info.ProcessorArchitecture)
            }
            return [pscustomobject]@{ Architecture = $name; Source = 'GetNativeSystemInfo' }
        }
        catch [System.DllNotFoundException] {
            $info = New-Object PsComa.CdiNative+SystemInfo
            [PsComa.CdiNative]::GetNativeSystemInfo([ref]$info)
            $name = Get-CdiProcessorArchitectureName ([int]$info.ProcessorArchitecture)
            if ($null -eq $name) {
                throw ("GetNativeSystemInfo вернул неизвестную архитектуру: 0x{0:X4}." -f $info.ProcessorArchitecture)
            }
            return [pscustomobject]@{ Architecture = $name; Source = 'GetNativeSystemInfo' }
        }
    }

    function Select-CdiExecutable {
        param([string]$Architecture)
        switch ($Architecture) {
            'x86' { return [pscustomobject]@{ Name = 'DiskInfo32.exe'; Machine = 0x014C } }
            'x64' { return [pscustomobject]@{ Name = 'DiskInfo64.exe'; Machine = 0x8664 } }
            'ARM64' { return [pscustomobject]@{ Name = 'DiskInfoA64.exe'; Machine = 0xAA64 } }
            default { throw "Неподдерживаемая архитектура Windows: $Architecture" }
        }
    }

    function Test-CdiRegistryKeyPresent {
        param(
            [string]$Path,
            [Microsoft.Win32.RegistryHive]$Hive
        )
        foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($Hive, $view)
            try {
                $key = $base.OpenSubKey($Path, $false)
                if ($null -ne $key) {
                    $key.Dispose()
                    return $true
                }
            }
            catch [System.Security.SecurityException] {
                throw "Нет доступа к разделу реестра ${Path}: $($_.Exception.Message)"
            }
            catch [System.UnauthorizedAccessException] {
                throw "Нет доступа к разделу реестра ${Path}: $($_.Exception.Message)"
            }
            finally {
                $base.Dispose()
            }
        }
        return $false
    }

    function Get-CdiRegistryValue {
        param(
            [string]$Path,
            [string]$Name,
            [Microsoft.Win32.RegistryHive]$Hive
        )
        $values = @()
        foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($Hive, $view)
            try {
                $key = $base.OpenSubKey($Path, $false)
                if ($null -eq $key) {
                    $values += $null
                }
                else {
                    try {
                        $values += $key.GetValue($Name, $null)
                    }
                    finally {
                        $key.Dispose()
                    }
                }
            }
            catch [System.Security.SecurityException] {
                throw "Нет доступа к разделу реестра ${Path}: $($_.Exception.Message)"
            }
            catch [System.UnauthorizedAccessException] {
                throw "Нет доступа к разделу реестра ${Path}: $($_.Exception.Message)"
            }
            finally {
                $base.Dispose()
            }
        }
        if ($null -eq $values[0] -and $null -eq $values[1]) { return $null }
        if ($null -eq $values[0] -or $null -eq $values[1]) {
            throw "Представления реестра для ${Path}\${Name} различаются; значение не определено однозначно."
        }
        if ([string]$values[0] -ne [string]$values[1]) {
            throw "Представления реестра для ${Path}\${Name} различаются; значение не определено однозначно."
        }
        return $values[0]
    }

    # UAC policies are documented as REG_DWORD. A value of another type in
    # either registry view is refused instead of being coerced.
    function Get-CdiRegistryDword {
        param(
            [string]$Path,
            [string]$Name
        )
        $values = @()
        foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
            try {
                $key = $base.OpenSubKey($Path, $false)
                if ($null -eq $key) {
                    $values += $null
                }
                else {
                    try {
                        $value = $key.GetValue($Name, $null)
                        if ($null -eq $value) {
                            $values += $null
                        }
                        else {
                            $kind = $key.GetValueKind($Name)
                            if ($kind -ne [Microsoft.Win32.RegistryValueKind]::DWord) {
                                throw "Значение ${Path}\${Name} имеет тип $kind, ожидался DWORD."
                            }
                            $values += [int]$value
                        }
                    }
                    finally {
                        $key.Dispose()
                    }
                }
            }
            catch [System.Security.SecurityException] {
                throw "Нет доступа к разделу реестра ${Path}: $($_.Exception.Message)"
            }
            catch [System.UnauthorizedAccessException] {
                throw "Нет доступа к разделу реестра ${Path}: $($_.Exception.Message)"
            }
            finally {
                $base.Dispose()
            }
        }
        if ($null -eq $values[0] -and $null -eq $values[1]) {
            return [pscustomobject]@{ Present = $false; Value = $null }
        }
        if ($null -eq $values[0] -or $null -eq $values[1] -or $values[0] -ne $values[1]) {
            throw "Представления реестра для ${Path}\${Name} различаются; значение не определено однозначно."
        }
        return [pscustomobject]@{ Present = $true; Value = [int]$values[0] }
    }

    function Get-CdiUacPolicy {
        param(
            [string]$Name,
            [int]$Default
        )
        $path = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
        $policy = Get-CdiRegistryDword -Path $path -Name $Name
        if (-not $policy.Present) {
            return [pscustomobject]@{ Present = $false; Value = $Default }
        }
        return [pscustomobject]@{ Present = $true; Value = $policy.Value }
    }

    #region PsComa.StagingCore
    #
    # Переносимая основа защищённого временного каталога. Блок самодостаточен:
    # использует только System.IO, System.Security.AccessControl и Win32 из
    # PsComa.StagingNative. Внешние функции скрипта не вызываются, поэтому блок
    # можно целиком перенести в другой загрузчик.
    #
    # Публичный интерфейс (границы блока):
    #   Initialize-PsComaStagingNative            подготовка типа PsComa.StagingNative
    #   Get-PsComaStagingParent                    проверенный родительский каталог
    #   New-PsComaStagingDirectory -Parent -Prefix создание защищённого каталога
    #   Test-PsComaStagingState -State             повторная проверка перед Shell/очисткой
    #   Expand-PsComaStagingArchive                безопасная распаковка ZIP
    #   Test-PsComaStagingExtractedSet             проверка распакованного набора
    #   Remove-PsComaStagingDirectory -State       удаление только своего каталога
    #
    # Модель доверия: защищаемся от других непривилегированных SID и небезопасного
    # расположения. Тот же SID, SYSTEM и администраторы доверены. Существующие ACL
    # не изменяются: проверка только читает дескрипторы.

    function Initialize-PsComaStagingNative {
        if ('PsComa.StagingNative' -as [type]) { return }
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace PsComa
{
    public static class StagingNative
    {
        public const uint FileAttributeReadOnly = 0x1;
        public const uint FileAttributeDirectory = 0x10;
        public const uint FileAttributeReparsePoint = 0x400;

        [StructLayout(LayoutKind.Sequential)]
        public struct ByHandleFileInformation
        {
            public uint FileAttributes;
            public uint CreationTimeLow;
            public uint CreationTimeHigh;
            public uint LastAccessTimeLow;
            public uint LastAccessTimeHigh;
            public uint LastWriteTimeLow;
            public uint LastWriteTimeHigh;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct SecurityAttributes
        {
            public uint Length;
            public IntPtr Descriptor;
            public int InheritHandle;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr attributes, uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(IntPtr handle, out ByHandleFileInformation information);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFileAttributesW(string name);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateDirectoryW(string path, IntPtr attributes);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr handle);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetFinalPathNameByHandleW(IntPtr handle, StringBuilder path, uint length, uint flags);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetDriveTypeW(string root);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumeInformationW(string root, StringBuilder name, uint nameLength, out uint serial, out uint maxComponent, out uint flags, StringBuilder fsName, uint fsNameLength);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool GetVolumePathNameW(string path, StringBuilder volumePath, uint length);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool QueryDosDeviceW(string name, StringBuilder target, uint length);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        private static extern int SHGetKnownFolderPath(ref Guid folderId, uint flags, IntPtr token, out IntPtr path);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern uint GetSecurityInfo(IntPtr handle, int objectType, uint securityInfo, out IntPtr owner, out IntPtr group, out IntPtr dacl, out IntPtr sacl, out IntPtr descriptor);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool ConvertStringSecurityDescriptorToSecurityDescriptorW(string sddl, uint revision, out IntPtr descriptor, IntPtr size);

        [DllImport("advapi32.dll")]
        private static extern uint GetSecurityDescriptorLength(IntPtr descriptor);

        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr memory);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetTokenInformation(IntPtr token, int infoClass, IntPtr info, uint length, out uint returnLength);

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        public static string GetLocalAppDataPath()
        {
            Guid identifier = new Guid("F1B32785-6FBA-4FCF-9D55-7B8E7F157091");
            IntPtr buffer;
            int result = SHGetKnownFolderPath(ref identifier, 0, IntPtr.Zero, out buffer);
            if (result != 0) { throw Marshal.GetExceptionForHR(result); }
            try { return Marshal.PtrToStringUni(buffer); }
            finally { Marshal.FreeCoTaskMem(buffer); }
        }

        public static string GetProcessUserSid()
        {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            try
            {
                uint size;
                GetTokenInformation(token, 1, IntPtr.Zero, 0, out size);
                if (size == 0) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                IntPtr buffer = Marshal.AllocHGlobal((int)size);
                try
                {
                    if (!GetTokenInformation(token, 1, buffer, size, out size))
                    {
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                    IntPtr sid = Marshal.ReadIntPtr(buffer);
                    return new System.Security.Principal.SecurityIdentifier(sid).Value;
                }
                finally { Marshal.FreeHGlobal(buffer); }
            }
            finally { CloseHandle(token); }
        }

        public static string GetProcessOwnerSid()
        {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            try
            {
                uint size;
                GetTokenInformation(token, 4, IntPtr.Zero, 0, out size);
                if (size == 0) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
                IntPtr buffer = Marshal.AllocHGlobal((int)size);
                try
                {
                    if (!GetTokenInformation(token, 4, buffer, size, out size))
                    {
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                    IntPtr sid = Marshal.ReadIntPtr(buffer);
                    return new System.Security.Principal.SecurityIdentifier(sid).Value;
                }
                finally { Marshal.FreeHGlobal(buffer); }
            }
            finally { CloseHandle(token); }
        }

        public static IntPtr OpenPath(string path, bool openReparsePoint, uint access, uint share)
        {
            uint flags = 0x02000000; // FILE_FLAG_BACKUP_SEMANTICS
            if (openReparsePoint) { flags = flags | 0x00200000; }
            IntPtr handle = CreateFileW(path, access, share, IntPtr.Zero, 3, flags, IntPtr.Zero);
            if (handle == new IntPtr(-1))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return handle;
        }

        public static uint GetAttributes(string path)
        {
            uint value = GetFileAttributesW(path);
            if (value == 0xFFFFFFFFu)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return value;
        }

        public static uint GetHandleAttributes(IntPtr handle)
        {
            ByHandleFileInformation information;
            if (!GetFileInformationByHandle(handle, out information))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return information.FileAttributes;
        }

        public static string GetFileIdentity(IntPtr handle)
        {
            ByHandleFileInformation information;
            if (!GetFileInformationByHandle(handle, out information))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            ulong index = ((ulong)information.FileIndexHigh << 32) | information.FileIndexLow;
            return information.VolumeSerialNumber.ToString("x8") + ":" + index.ToString("x16");
        }

        public static string GetFinalPath(IntPtr handle)
        {
            StringBuilder buffer = new StringBuilder(1024);
            uint length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
            if (length == 0) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            if (length >= (uint)buffer.Capacity)
            {
                buffer = new StringBuilder((int)length + 1);
                length = GetFinalPathNameByHandleW(handle, buffer, (uint)buffer.Capacity, 0);
                if (length == 0 || length >= (uint)buffer.Capacity)
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
            }
            return buffer.ToString();
        }

        public static int GetDriveTypeNumber(string root)
        {
            return (int)GetDriveTypeW(root);
        }

        public static string GetVolumeRoot(string path)
        {
            StringBuilder buffer = new StringBuilder(512);
            if (!GetVolumePathNameW(path, buffer, (uint)buffer.Capacity))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return buffer.ToString();
        }

        public static string GetVolumeFileSystem(string root)
        {
            StringBuilder name = new StringBuilder(261);
            StringBuilder fileSystem = new StringBuilder(261);
            uint serial;
            uint maxComponent;
            uint flags;
            if (!GetVolumeInformationW(root, name, (uint)name.Capacity, out serial, out maxComponent, out flags, fileSystem, (uint)fileSystem.Capacity))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return fileSystem.ToString();
        }

        public static uint GetVolumeFlags(string root)
        {
            StringBuilder name = new StringBuilder(261);
            StringBuilder fileSystem = new StringBuilder(261);
            uint serial;
            uint maxComponent;
            uint flags;
            if (!GetVolumeInformationW(root, name, (uint)name.Capacity, out serial, out maxComponent, out flags, fileSystem, (uint)fileSystem.Capacity))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return flags;
        }

        public static string GetVolumeSerial(string root)
        {
            StringBuilder name = new StringBuilder(261);
            StringBuilder fileSystem = new StringBuilder(261);
            uint serial;
            uint maxComponent;
            uint flags;
            if (!GetVolumeInformationW(root, name, (uint)name.Capacity, out serial, out maxComponent, out flags, fileSystem, (uint)fileSystem.Capacity))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return serial.ToString("x8");
        }

        public static string GetDosDeviceTarget(string device)
        {
            StringBuilder buffer = new StringBuilder(1024);
            if (!QueryDosDeviceW(device, buffer, (uint)buffer.Capacity))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return buffer.ToString();
        }

        public static byte[] GetSecurityDescriptorBytes(IntPtr handle)
        {
            IntPtr owner;
            IntPtr group;
            IntPtr dacl;
            IntPtr sacl;
            IntPtr descriptor;
            uint result = GetSecurityInfo(handle, 1, 0x00000001u | 0x00000004u, out owner, out group, out dacl, out sacl, out descriptor);
            if (result != 0) { throw new Win32Exception((int)result); }
            try
            {
                uint length = GetSecurityDescriptorLength(descriptor);
                byte[] bytes = new byte[length];
                Marshal.Copy(descriptor, bytes, 0, (int)length);
                return bytes;
            }
            finally { LocalFree(descriptor); }
        }

        public static void CreateDirectoryWithSddl(string path, string sddl)
        {
            IntPtr descriptor;
            if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl, 1, out descriptor, IntPtr.Zero))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            try
            {
                SecurityAttributes attributes = new SecurityAttributes();
                attributes.Length = (uint)Marshal.SizeOf(typeof(SecurityAttributes));
                attributes.Descriptor = descriptor;
                attributes.InheritHandle = 0;
                IntPtr pointer = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(SecurityAttributes)));
                try
                {
                    Marshal.StructureToPtr(attributes, pointer, false);
                    if (!CreateDirectoryW(path, pointer))
                    {
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                }
                finally { Marshal.FreeHGlobal(pointer); }
            }
            finally { LocalFree(descriptor); }
        }
    }
}
'@
    }

    function Get-PsComaStagingErrorCode {
        param($Exception)
        $current = $Exception
        $depth = 0
        while ($null -ne $current -and $depth -lt 8) {
            if ($current -is [System.ComponentModel.Win32Exception]) { return $current.NativeErrorCode }
            $current = $current.InnerException
            $depth++
        }
        return 0
    }

    function Get-PsComaStagingTrustedSids {
        $sid = [PsComa.StagingNative]::GetProcessUserSid()
        if ([string]::IsNullOrWhiteSpace($sid)) {
            throw 'Не удалось определить SID текущего пользователя.'
        }
        # Текущий пользователь, SYSTEM, администраторы и TrustedInstaller:
        # последний штатно владеет корнем системного тома.
        return @($sid, 'S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
    }

    function ConvertTo-PsComaStagingEffectiveMask {
        param([int64]$Mask)
        # Windows PowerShell 5.1 не преобразует отрицательный int в uint32.
        [uint64]$value = [uint64]($Mask -band 0xFFFFFFFF)
        if (($value -band 0x10000000) -ne 0) { $value = $value -bor 0x001F01FF }
        if (($value -band 0x40000000) -ne 0) { $value = $value -bor 0x00120116 }
        if (($value -band 0x20000000) -ne 0) { $value = $value -bor 0x001200A0 }
        if (($value -band 0x80000000) -ne 0) { $value = $value -bor 0x00120089 }
        return [uint32]($value -band 0x001FFFFF)
    }

    function Get-PsComaStagingAclReport {
        param(
            [IntPtr]$Handle,
            [string]$Purpose,
            [uint32]$DangerMask,
            [string[]]$TrustedSids,
            [string]$RequiredOwner,
            [switch]$RequireProtected
        )
        $report = [pscustomobject]@{
            Safe      = $false
            Reason    = $null
            OwnerSid  = $null
            Protected = $false
            Findings  = @()
        }
        try {
            $bytes = [PsComa.StagingNative]::GetSecurityDescriptorBytes($Handle)
        }
        catch {
            $report.Reason = "не удалось прочитать дескриптор безопасности ${Purpose}: $($_.Exception.Message)"
            return $report
        }
        $descriptor = $null
        try {
            $descriptor = [System.Security.AccessControl.RawSecurityDescriptor]::new($bytes, 0)
        }
        catch {
            $report.Reason = "не удалось разобрать дескриптор безопасности ${Purpose}: $($_.Exception.Message)"
            return $report
        }
        if ($null -ne $descriptor.Owner -and -not [string]::IsNullOrWhiteSpace($descriptor.Owner.Value)) {
            $report.OwnerSid = $descriptor.Owner.Value
        }
        if ([string]::IsNullOrWhiteSpace($report.OwnerSid)) {
            $report.Reason = "не удалось определить владельца ${Purpose}"
            return $report
        }
        if (-not [string]::IsNullOrWhiteSpace($RequiredOwner)) {
            if (-not [string]::Equals($report.OwnerSid, $RequiredOwner, [StringComparison]::OrdinalIgnoreCase)) {
                $report.Reason = "владелец ${Purpose} не совпадает с ожидаемым: $($report.OwnerSid)"
                return $report
            }
        }
        elseif ($TrustedSids -notcontains $report.OwnerSid) {
            $report.Reason = "владелец ${Purpose} не является доверенным: $($report.OwnerSid)"
            return $report
        }
        $flags = [System.Security.AccessControl.ControlFlags]$descriptor.ControlFlags
        if ((([int]$flags) -band [int][System.Security.AccessControl.ControlFlags]::DiscretionaryAclProtected) -ne 0) {
            $report.Protected = $true
        }
        if ($RequireProtected -and -not $report.Protected) {
            $report.Reason = "DACL ${Purpose} не защищён от наследования"
            return $report
        }
        $dacl = $descriptor.DiscretionaryAcl
        if ($null -eq $dacl) {
            $report.Reason = "у ${Purpose} отсутствует DACL (доступ открыт всем)"
            return $report
        }
        $findings = New-Object System.Collections.Generic.List[string]
        foreach ($ace in $dacl) {
            if ($ace.AceType -eq [System.Security.AccessControl.AceType]::AccessDenied) { continue }
            if ($ace.AceType -ne [System.Security.AccessControl.AceType]::AccessAllowed) {
                $report.Reason = "в DACL ${Purpose} есть ACE неподдерживаемого типа ($($ace.AceType)); консервативный отказ"
                $report.Findings = @($findings)
                return $report
            }
            if ((([int]$ace.AceFlags) -band 8) -ne 0) { continue }
            $qualified = $ace -as [System.Security.AccessControl.QualifiedAce]
            if ($null -eq $qualified) {
                $report.Reason = "в DACL ${Purpose} есть ACE без субъекта; консервативный отказ"
                return $report
            }
            $effective = ConvertTo-PsComaStagingEffectiveMask -Mask ([int64]$qualified.AccessMask)
            if (($effective -band $DangerMask) -eq 0) { continue }
            $sid = $qualified.SecurityIdentifier.Value
            if ($TrustedSids -contains $sid) { continue }
            $findings.Add(("субъект {0} имеет маску 0x{1:x}" -f $sid, ($effective -band $DangerMask)))
        }
        if ($findings.Count -gt 0) {
            $report.Reason = ("посторонние права на {0} ({1}): {2}" -f $Purpose, $Handle, ($findings -join '; '))
            $report.Findings = @($findings)
            return $report
        }
        $report.Safe = $true
        return $report
    }

    function ConvertTo-PsComaStagingFinalPath {
        param([string]$Path)
        if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
        if ($Path.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) { return $null }
        if ($Path.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $Path.Substring(4) }
        return $Path
    }

    function Test-PsComaStagingPathLevel {
        param(
            [string]$Path,
            [string]$Purpose,
            [uint32]$DangerMask,
            [string[]]$TrustedSids
        )
        try {
            $attributes = [PsComa.StagingNative]::GetAttributes($Path)
        }
        catch {
            return [pscustomobject]@{ Safe = $false; Reason = "не удалось прочитать ${Purpose} ($Path): $($_.Exception.Message)"; OwnerSid = $null }
        }
        if (($attributes -band 0x400) -ne 0) {
            return [pscustomobject]@{ Safe = $false; Reason = "точка повторной обработки в пути размещения: $Path"; OwnerSid = $null }
        }
        $handle = [IntPtr]::Zero
        try {
            $handle = [PsComa.StagingNative]::OpenPath($Path, $true, 0x00020080, 0x00000007)
        }
        catch {
            return [pscustomobject]@{ Safe = $false; Reason = "не удалось открыть ${Purpose} ($Path): $($_.Exception.Message)"; OwnerSid = $null }
        }
        try {
            $final = ConvertTo-PsComaStagingFinalPath ([PsComa.StagingNative]::GetFinalPath($handle))
            if ([string]::IsNullOrWhiteSpace($final) -or -not [string]::Equals($final, $Path, [StringComparison]::OrdinalIgnoreCase)) {
                return [pscustomobject]@{ Safe = $false; Reason = "путь ${Purpose} разворачивается в другое место: $final"; OwnerSid = $null }
            }
            $report = Get-PsComaStagingAclReport -Handle $handle -Purpose $Purpose -DangerMask $DangerMask -TrustedSids $TrustedSids
            return [pscustomobject]@{ Safe = $report.Safe; Reason = $report.Reason; OwnerSid = $report.OwnerSid }
        }
        catch {
            return [pscustomobject]@{ Safe = $false; Reason = "ошибка проверки ${Purpose} ($Path): $($_.Exception.Message)"; OwnerSid = $null }
        }
        finally {
            if ($handle -ne [IntPtr]::Zero) { $null = [PsComa.StagingNative]::CloseHandle($handle) }
        }
    }

    function Get-PsComaStagingParent {
        Initialize-PsComaStagingNative
        $path = [PsComa.StagingNative]::GetLocalAppDataPath()
        if ([string]::IsNullOrWhiteSpace($path)) {
            throw 'Не удалось определить Known Folder LocalAppData.'
        }
        if ($path -notmatch '^[A-Za-z]:\\[^\\]') {
            throw "LocalAppData не является локальным путём на диске: $path"
        }
        $path = [IO.Path]::GetFullPath($path).TrimEnd('\')
        if ($path.IndexOf('\..\') -ge 0 -or $path.EndsWith('\..', [StringComparison]::Ordinal)) {
            throw "LocalAppData содержит переход вверх по дереву: $path"
        }
        $volumeRoot = [PsComa.StagingNative]::GetVolumeRoot($path)
        $driveRoot = [IO.Path]::GetPathRoot($path)
        if (-not [string]::Equals($volumeRoot.TrimEnd('\'), $driveRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
            throw "LocalAppData расположен на смонтированном томе ($volumeRoot), это не поддержано."
        }
        $driveType = [PsComa.StagingNative]::GetDriveTypeNumber($volumeRoot)
        if ($driveType -ne 3) {
            throw "Том LocalAppData не является локальным фиксированным диском (тип $driveType)."
        }
        $fileSystem = [PsComa.StagingNative]::GetVolumeFileSystem($volumeRoot)
        if ($fileSystem -notin @('NTFS', 'ReFS')) {
            throw "Файловая система тома LocalAppData не поддерживает постоянные ACL: $fileSystem"
        }
        $volumeFlags = [PsComa.StagingNative]::GetVolumeFlags($volumeRoot)
        if (($volumeFlags -band 0x00000008) -eq 0) {
            throw 'Том LocalAppData не сообщает поддержку постоянных ACL (FILE_PERSISTENT_ACLS).'
        }
        $deviceTarget = [PsComa.StagingNative]::GetDosDeviceTarget($volumeRoot.Substring(0, 2))
        if ($deviceTarget -notmatch '^\\Device\\(HarddiskVolume|Volume\{)') {
            throw "Диск LocalAppData не является локальным томом: $deviceTarget"
        }
        $volumeSerial = [PsComa.StagingNative]::GetVolumeSerial($volumeRoot)

        $trusted = @(Get-PsComaStagingTrustedSids)
        $levels = New-Object System.Collections.Generic.List[object]
        $current = $path
        $guard = 0
        while ($true) {
            $guard++
            if ($guard -gt 64) { throw 'Слишком глубокая цепочка каталогов LocalAppData.' }
            # Опасные права предка: DELETE (удалить сам компонент), FILE_DELETE_CHILD
            # (удалить наш каталог изнутри предка), WRITE_DAC/WRITE_OWNER (переписать
            # DACL или владельца и тем самым получить удаление), FILE_WRITE_ATTRIBUTES
            # и FILE_WRITE_EA (изменить синхронизируемые атрибуты/EA компонента,
            # включая скрытие и метки; FSCTL_SET_REPARSE_POINT требует записи данных,
            # поэтому сюда не входит). Право создать соседний объект (FILE_WRITE_DATA
            # на каталоге) и чтение заменой не считаются.
            $level = Test-PsComaStagingPathLevel -Path $current -Purpose "каталог $current" -DangerMask 0xD0150 -TrustedSids $trusted
            if (-not $level.Safe) {
                throw "Каталог размещения небезопасен: $($level.Reason)"
            }
            $levels.Add($level)
            if ([string]::Equals($current.TrimEnd('\'), $volumeRoot.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) { break }
            $parent = [IO.Path]::GetDirectoryName($current)
            if ([string]::IsNullOrEmpty($parent) -or $parent -eq $current) {
                throw "Не удалось подняться до корня тома от $current."
            }
            $current = $parent
        }
        return [pscustomobject]@{
            Path         = $path
            VolumeRoot   = $volumeRoot
            VolumeSerial = $volumeSerial
            FileSystem   = $fileSystem
            OwnerSid     = $levels[0].OwnerSid
            LevelCount   = $levels.Count
            Levels       = $levels
        }
    }

    function New-PsComaStagingDirectory {
        param(
            $Parent,
            [string]$Prefix
        )
        Initialize-PsComaStagingNative
        if ($null -eq $Parent -or [string]::IsNullOrWhiteSpace($Parent.Path)) {
            throw 'Не передан проверенный родительский каталог размещения.'
        }
        if ($Prefix -notmatch '^[a-z0-9][a-z0-9-]{2,40}$') {
            throw "Недопустимый префикс каталога размещения: $Prefix"
        }
        $parentPath = [IO.Path]::GetFullPath($Parent.Path).TrimEnd('\')
        $userSid = [PsComa.StagingNative]::GetProcessUserSid()
        # Владелец по умолчанию — это TokenOwner: у повышенного администратора
        # им может быть BUILTIN\Administrators, а не SID пользователя.
        $ownerSid = [PsComa.StagingNative]::GetProcessOwnerSid()
        if ([string]::IsNullOrWhiteSpace($ownerSid)) { $ownerSid = $userSid }
        $name = $Prefix + '-' + [Guid]::NewGuid().ToString('N')
        $path = [IO.Path]::Combine($parentPath, $name)
        if (-not [string]::Equals([IO.Path]::GetDirectoryName($path), $parentPath, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Каталог размещения оказался вне LocalAppData: $path"
        }
        # Защищённый наследуемый DACL задаётся прямо при создании: дочерние
        # объекты получают только доверенные субъекты, наследование от
        # LocalAppData не применяется.
        $sddl = 'D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;FA;;;' + $userSid + ')'
        try {
            [PsComa.StagingNative]::CreateDirectoryWithSddl($path, $sddl)
        }
        catch {
            $code = Get-PsComaStagingErrorCode $_.Exception
            if ($code -eq 183) {
                throw "Каталог размещения уже существует, продолжение невозможно: $path"
            }
            throw "Не удалось атомарно создать каталог размещения $path (код ${code}): $($_.Exception.Message)"
        }
        $handle = [IntPtr]::Zero
        $parentHandle = [IntPtr]::Zero
        $identityProven = $false
        try {
            # Дескриптор удерживается на всё время работы: он фиксирует сам объект
            # (volume/file ID) для повторных проверок и не зависит от пути.
            # Общий доступ включает FILE_SHARE_DELETE: дескриптор фиксирует
            # идентичность, а не запрещает штатное удаление собственного каталога.
            $handle = [PsComa.StagingNative]::OpenPath($path, $true, 0x00020080, 0x00000007)
            $parentHandle = [PsComa.StagingNative]::OpenPath($parentPath, $true, 0x00020080, 0x00000007)
            $fileId = [PsComa.StagingNative]::GetFileIdentity($handle)
            $parentFileId = [PsComa.StagingNative]::GetFileIdentity($parentHandle)
            $attributes = [PsComa.StagingNative]::GetHandleAttributes($handle)
            if (($attributes -band 0x400) -ne 0) {
                throw "Созданный каталог оказался точкой повторной обработки: $path"
            }
            if (($attributes -band 0x10) -eq 0) {
                throw "Созданный объект не является каталогом: $path"
            }
            $final = ConvertTo-PsComaStagingFinalPath ([PsComa.StagingNative]::GetFinalPath($handle))
            if (-not [string]::Equals($final, $path, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Созданный каталог разворачивается в другое место: $final"
            }
            $identityProven = $true
            $report = Get-PsComaStagingAclReport -Handle $handle -Purpose 'каталог размещения' -DangerMask 0xD0156 -TrustedSids @(Get-PsComaStagingTrustedSids) -RequiredOwner $ownerSid -RequireProtected
            if (-not $report.Safe) {
                throw "Созданный каталог не прошёл проверку: $($report.Reason)"
            }
        }
        catch {
            $failure = $_
            if ($handle -ne [IntPtr]::Zero) { $null = [PsComa.StagingNative]::CloseHandle($handle) }
            if ($parentHandle -ne [IntPtr]::Zero) { $null = [PsComa.StagingNative]::CloseHandle($parentHandle) }
            # Удаление только при доказанной идентичности именно этого объекта.
            # Иначе каталог не трогаем и сообщаем полный путь.
            if (-not $identityProven) {
                throw ("$($failure.Exception.Message) Каталог не удалён: идентичность не подтверждена. Полный путь: $path")
            }
            try { [IO.Directory]::Delete($path, $false) }
            catch { throw ("$($failure.Exception.Message) Каталог оставлен. Полный путь: $path") }
            throw ("$($failure.Exception.Message) Каталог удалён после отказа. Полный путь: $path")
        }
        $null = [PsComa.StagingNative]::CloseHandle($parentHandle)
        return [pscustomobject]@{
            Path          = $path
            Name          = $name
            Prefix        = $Prefix
            ParentPath    = $parentPath
            ParentFileId  = $parentFileId
            VolumeSerial  = $Parent.VolumeSerial
            FileId        = $fileId
            OwnerSid      = $ownerSid
            Handle        = $handle
            CreatedUtc    = [datetime]::UtcNow
        }
    }

    function Test-PsComaStagingState {
        param($State)
        Initialize-PsComaStagingNative
        if ($null -eq $State) { throw 'Состояние каталога размещения не задано.' }
        if ($State.Handle -eq [IntPtr]::Zero) { throw 'Дескриптор каталога размещения уже закрыт.' }
        if ([string]::IsNullOrWhiteSpace($State.Path) -or [string]::IsNullOrWhiteSpace($State.ParentPath)) {
            throw 'Состояние каталога размещения неполно.'
        }
        if (-not [string]::Equals([IO.Path]::GetDirectoryName($State.Path), $State.ParentPath, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Каталог размещения вышел за пределы родительского каталога: $($State.Path)"
        }
        if ($State.Name -ne [IO.Path]::GetFileName($State.Path)) {
            throw "Имя каталога размещения не совпадает с состоянием: $($State.Path)"
        }
        if ($State.Name -notmatch '^[a-z0-9][a-z0-9-]{2,40}-[0-9a-f]{32}$') {
            throw "Неожидаемое имя каталога размещения: $($State.Name)"
        }
        $attributes = [PsComa.StagingNative]::GetHandleAttributes($State.Handle)
        if (($attributes -band 0x400) -ne 0) {
            throw "Каталог размещения стал точкой повторной обработки: $($State.Path)"
        }
        $identity = [PsComa.StagingNative]::GetFileIdentity($State.Handle)
        if (-not [string]::Equals($identity, $State.FileId, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Идентичность каталога размещения изменилась: $identity"
        }
        $report = Get-PsComaStagingAclReport -Handle $State.Handle -Purpose 'каталог размещения' -DangerMask 0xD0156 -TrustedSids @(Get-PsComaStagingTrustedSids) -RequiredOwner $State.OwnerSid -RequireProtected
        if (-not $report.Safe) {
            throw "Каталог размещения перестал быть безопасным: $($report.Reason)"
        }
        # Полная повторная проверка цепочки до корня тома: права предков
        # перечитываются заново, а не берутся из момента создания.
        $freshParent = Get-PsComaStagingParent
        if (-not [string]::Equals($freshParent.Path, $State.ParentPath, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Родительский каталог размещения изменился: $($freshParent.Path)"
        }
        if (-not [string]::Equals($freshParent.VolumeSerial, $State.VolumeSerial, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Серийный номер тома размещения изменился: $($freshParent.VolumeSerial)"
        }
        $pathHandle = [IntPtr]::Zero
        $parentHandle = [IntPtr]::Zero
        try {
            $pathHandle = [PsComa.StagingNative]::OpenPath($State.Path, $true, 0x00020080, 0x00000007)
            $pathIdentity = [PsComa.StagingNative]::GetFileIdentity($pathHandle)
            if (-not [string]::Equals($pathIdentity, $State.FileId, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Путь каталога размещения указывает на другой объект: $($State.Path)"
            }
            $final = ConvertTo-PsComaStagingFinalPath ([PsComa.StagingNative]::GetFinalPath($pathHandle))
            if (-not [string]::Equals($final, $State.Path, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Путь каталога размещения разворачивается в другое место: $final"
            }
            $parentHandle = [PsComa.StagingNative]::OpenPath($State.ParentPath, $true, 0x00020080, 0x00000007)
            $parentIdentity = [PsComa.StagingNative]::GetFileIdentity($parentHandle)
            if (-not [string]::Equals($parentIdentity, $State.ParentFileId, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Родительский каталог размещения подменён: $($State.ParentPath)"
            }
        }
        finally {
            if ($pathHandle -ne [IntPtr]::Zero) { $null = [PsComa.StagingNative]::CloseHandle($pathHandle) }
            if ($parentHandle -ne [IntPtr]::Zero) { $null = [PsComa.StagingNative]::CloseHandle($parentHandle) }
        }
        return $true
    }

    function Close-PsComaStagingHandle {
        param($State)
        if ($null -ne $State -and $State.Handle -ne [IntPtr]::Zero) {
            $null = [PsComa.StagingNative]::CloseHandle($State.Handle)
            $State.Handle = [IntPtr]::Zero
        }
    }

    function Remove-PsComaStagingTree {
        param([string]$Path)
        $children = @([IO.Directory]::GetFileSystemEntries($Path))
        foreach ($child in $children) {
            $attributes = [PsComa.StagingNative]::GetAttributes($child)
            if (($attributes -band 0x400) -ne 0) {
                throw "В каталоге размещения найдена точка повторной обработки, удаление остановлено: $child"
            }
            if (($attributes -band 0x10) -ne 0) {
                Remove-PsComaStagingTree -Path $child
                continue
            }
            if (($attributes -band 0x1) -ne 0) {
                [IO.File]::SetAttributes($child, [IO.FileAttributes]::Normal)
            }
            [IO.File]::Delete($child)
        }
        [IO.Directory]::Delete($Path, $false)
    }

    function Test-PsComaStagingTreeForReparse {
        param([string]$Path)
        foreach ($child in @([IO.Directory]::GetFileSystemEntries($Path))) {
            $attributes = [PsComa.StagingNative]::GetAttributes($child)
            if (($attributes -band 0x400) -ne 0) {
                throw "В каталоге размещения найдена точка повторной обработки: $child"
            }
            if (($attributes -band 0x10) -ne 0) {
                Test-PsComaStagingTreeForReparse -Path $child
            }
        }
        return $true
    }

    function Remove-PsComaStagingTreeContents {
        param([string]$Path)
        foreach ($child in @([IO.Directory]::GetFileSystemEntries($Path))) {
            $attributes = [PsComa.StagingNative]::GetAttributes($child)
            if (($attributes -band 0x400) -ne 0) {
                throw "В каталоге размещения найдена точка повторной обработки, удаление остановлено: $child"
            }
            if (($attributes -band 0x10) -ne 0) {
                Remove-PsComaStagingTree -Path $child
                continue
            }
            if (($attributes -band 0x1) -ne 0) {
                [IO.File]::SetAttributes($child, [IO.FileAttributes]::Normal)
            }
            [IO.File]::Delete($child)
        }
    }

    function Remove-PsComaStagingDirectory {
        param($State)
        $result = [pscustomobject]@{ Removed = $false; Reason = $null }
        if ($null -eq $State) {
            $result.Reason = 'состояние каталога размещения не задано'
            return $result
        }
        if ($State.Handle -eq [IntPtr]::Zero) {
            $result.Reason = 'дескриптор каталога размещения закрыт до проверки'
            return $result
        }
        try {
            # Полная проверка состояния и цепочки до корня тома перед удалением.
            Test-PsComaStagingState -State $State
            $null = Test-PsComaStagingTreeForReparse -Path $State.Path
        }
        catch {
            $result.Reason = $_.Exception.Message
            return $result
        }
        $attempt = 0
        while ($attempt -lt 10) {
            $attempt++
            $pathHandle = [IntPtr]::Zero
            try {
                # Перед каждой попыткой путь сверяется с удерживаемым дескриптором:
                # удаляется только тот объект, который был создан этим запуском.
                $pathHandle = [PsComa.StagingNative]::OpenPath($State.Path, $true, 0x00020080, 0x00000007)
                $pathIdentity = [PsComa.StagingNative]::GetFileIdentity($pathHandle)
                if (-not [string]::Equals($pathIdentity, $State.FileId, [StringComparison]::OrdinalIgnoreCase)) {
                    $result.Reason = "путь больше не указывает на созданный каталог: $($State.Path)"
                    return $result
                }
                # Корень удерживается открытым, пока удаляется содержимое.
                Remove-PsComaStagingTreeContents -Path $State.Path
                [IO.Directory]::Delete($State.Path, $false)
                $result.Removed = $true
                $result.Reason = $null
                Close-PsComaStagingHandle -State $State
                return $result
            }
            catch {
                $result.Reason = $_.Exception.Message
                Start-Sleep -Milliseconds 300
            }
            finally {
                if ($pathHandle -ne [IntPtr]::Zero) { $null = [PsComa.StagingNative]::CloseHandle($pathHandle) }
            }
        }
        return $result
    }

    function ConvertTo-PsComaStagingArchivePath {
        param(
            [string]$Name,
            [string]$Kind,
            [int]$MaxLength
        )
        $raw = $Name -replace '\\', '/'
        if ([string]::IsNullOrEmpty($raw)) { throw 'Пустое имя в ZIP-архиве.' }
        if ($raw.StartsWith('/')) { throw "Абсолютный путь в ZIP-архиве: $Name" }
        if ($raw -match '^[A-Za-z]:') { throw "Путь с буквой диска в ZIP-архиве: $Name" }
        if ($raw.IndexOf(':') -ge 0) { throw "Двоеточие (альтернативный поток) в ZIP-архиве: $Name" }
        if ($raw -match '[\x00-\x1F]') { throw "Управляющий символ в имени ZIP-архива: $Name" }
        if ($raw -match '["<>|?*]') { throw "Недопустимый для Windows символ в ZIP-архиве: $Name" }
        $trimmed = $raw
        if ($Kind -eq 'Dir') {
            if (-not $raw.EndsWith('/')) { throw "Каталог без завершающей косой черты в ZIP-архиве: $Name" }
            $trimmed = $raw.TrimEnd('/')
        }
        $segments = $trimmed -split '/'
        $clean = New-Object System.Collections.Generic.List[string]
        foreach ($segment in $segments) {
            if ([string]::IsNullOrEmpty($segment)) { throw "Пустой сегмент пути в ZIP-архиве: $Name" }
            if ($segment -eq '.' -or $segment -eq '..') { throw "Переход по дереву в ZIP-архиве: $Name" }
            if ($segment -match '[. ]$') { throw "Сегмент заканчивается точкой или пробелом: $Name" }
            if ($segment -match '^\s') { throw "Сегмент начинается с пробела: $Name" }
            if ($segment.Length -gt 120) { throw "Слишком длинный сегмент пути в ZIP-архиве: $Name" }
            if ($segment -match '^(?i)(CON|PRN|AUX|NUL|COM[0-9\u00B9\u00B2\u00B3]|LPT[0-9\u00B9\u00B2\u00B3])(\..*)?$') {
                throw "Зарезервированное имя Windows в ZIP-архиве: $Name"
            }
            $clean.Add($segment)
        }
        $relative = [string]::Join('\', $clean)
        if ($relative.Length -gt $MaxLength) { throw "Слишком длинный путь в ZIP-архиве: $Name" }
        return $relative
    }

    function Get-PsComaStagingAliasKey {
        param([string]$RelativePath)
        $segments = $RelativePath -split '\\'
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($segment in $segments) {
            $parts.Add($segment.TrimEnd([char[]]@('.', ' ')))
        }
        return ([string]::Join('\', $parts)).ToLowerInvariant()
    }

    function Expand-PsComaStagingArchive {
        param(
            $State,
            [string]$ArchivePath,
            [string]$DestinationName,
            [int]$MaxEntries = 2000,
            [int64]$MaxEntryBytes = 67108864,
            [int64]$MaxTotalBytes = 419430400,
            [int]$MaxRelativePathLength = 180
        )
        Initialize-PsComaStagingNative
        $null = Test-PsComaStagingState -State $State
        if ([string]::IsNullOrWhiteSpace($DestinationName) -or $DestinationName -notmatch '^[A-Za-z][A-Za-z0-9._-]{0,40}$') {
            throw "Недопустимое имя каталога распаковки: $DestinationName"
        }
        $destination = [IO.Path]::Combine($State.Path, $DestinationName)
        if (-not [string]::Equals([IO.Path]::GetDirectoryName($destination), $State.Path, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Каталог распаковки оказался вне каталога размещения: $destination"
        }
        if ([IO.Directory]::Exists($destination) -or [IO.File]::Exists($destination)) {
            throw "Каталог распаковки уже существует: $destination"
        }
        Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop | Out-Null
        $stream = [IO.File]::Open($ArchivePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try {
            $archive = [System.IO.Compression.ZipArchive]::new($stream, [System.IO.Compression.ZipArchiveMode]::Read, $false)
            try {
                $plan = New-Object System.Collections.Generic.List[object]
                $seen = @{}
                $kinds = @{}
                $total = [int64]0
                foreach ($entry in $archive.Entries) {
                    if ($plan.Count -ge $MaxEntries) {
                        throw "В ZIP-архиве больше $MaxEntries записей."
                    }
                    $kind = if ($entry.FullName.EndsWith('/')) { 'Dir' } else { 'File' }
                    $relative = ConvertTo-PsComaStagingArchivePath -Name $entry.FullName -Kind $kind -MaxLength $MaxRelativePathLength
                    if ($kind -eq 'File') {
                        if ($entry.Length -lt 0 -or $entry.Length -gt $MaxEntryBytes) {
                            throw "Запись ZIP-архива превышает допустимый размер: $($entry.FullName)"
                        }
                        $total += $entry.Length
                        if ($total -gt $MaxTotalBytes) {
                            throw 'Суммарный размер распакованных данных превышает лимит.'
                        }
                    }
                    elseif ($entry.Length -ne 0) {
                        throw "Каталог в ZIP-архиве имеет ненулевой размер: $($entry.FullName)"
                    }
                    $external = [int64]$entry.ExternalAttributes
                    if ($external -ne 0) {
                        $unixMode = ($external -shr 16) -band 0xFFFF
                        if (($unixMode -band 0xF000) -eq 0xA000) {
                            throw "Символическая ссылка в ZIP-архиве: $($entry.FullName)"
                        }
                        if (($external -band 0x400) -ne 0) {
                            throw "Атрибут точки повторной обработки в ZIP-архиве: $($entry.FullName)"
                        }
                    }
                    $alias = Get-PsComaStagingAliasKey $relative
                    if ($seen.ContainsKey($alias)) {
                        throw "Коллизия имён в ZIP-архиве: '$($seen[$alias])' и '$relative'."
                    }
                    $seen[$alias] = $relative
                    $kinds[$relative.ToLowerInvariant()] = $kind
                    $plan.Add([pscustomobject]@{ RelativePath = $relative; Kind = $kind; Length = [int64]$entry.Length })
                }
                if ($plan.Count -eq 0) { throw 'ZIP-архив пуст.' }
                foreach ($item in $plan) {
                    $parts = $item.RelativePath -split '\\'
                    $accumulated = $parts[0]
                    for ($index = 1; $index -lt $parts.Count; $index++) {
                        $ancestor = $accumulated.ToLowerInvariant()
                        if ($kinds.ContainsKey($ancestor) -and $kinds[$ancestor] -eq 'File') {
                            throw "Файл используется как каталог в ZIP-архиве: $($item.RelativePath)"
                        }
                        $accumulated = $accumulated + '\' + $parts[$index]
                    }
                }
                $null = [IO.Directory]::CreateDirectory($destination)
                for ($index = 0; $index -lt $plan.Count; $index++) {
                    $item = $plan[$index]
                    $entry = $archive.Entries[$index]
                    $entryName = $entry.FullName -replace '\\', '/'
                    $plannedName = $item.RelativePath -replace '\\', '/'
                    if ($item.Kind -eq 'Dir') { $plannedName = $plannedName + '/' }
                    if (-not [string]::Equals($entryName, $plannedName, [StringComparison]::Ordinal)) {
                        throw "Содержимое ZIP-архива изменилось во время распаковки: $($entry.FullName)"
                    }
                    $target = [IO.Path]::Combine($destination, $item.RelativePath)
                    $full = [IO.Path]::GetFullPath($target)
                    if (-not $full.StartsWith($destination + '\', [StringComparison]::OrdinalIgnoreCase)) {
                        throw "Путь распаковки вышел за пределы каталога: $full"
                    }
                    if ($item.Kind -eq 'Dir') {
                        $null = [IO.Directory]::CreateDirectory($full)
                        continue
                    }
                    $parent = [IO.Path]::GetDirectoryName($full)
                    if (-not [IO.Directory]::Exists($parent)) {
                        $null = [IO.Directory]::CreateDirectory($parent)
                    }
                    $source = $entry.Open()
                    try {
                        $targetStream = [IO.File]::Open($full, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                        try {
                            $buffer = New-Object byte[] 81920
                            [int64]$written = 0
                            while (($read = $source.Read($buffer, 0, $buffer.Length)) -gt 0) {
                                $targetStream.Write($buffer, 0, $read)
                                $written += $read
                                if ($written -gt $item.Length) {
                                    throw "Запись ZIP-архива распаковалась в больший размер: $($item.RelativePath)"
                                }
                            }
                            if ($written -ne $item.Length) {
                                throw "Размер распакованной записи не совпал: $($item.RelativePath)"
                            }
                        }
                        finally { $targetStream.Dispose() }
                    }
                    finally { $source.Dispose() }
                }
            }
            finally { $archive.Dispose() }
        }
        finally { $stream.Dispose() }
        return [pscustomobject]@{
            Destination = $destination
            Plan        = $plan
            FileCount   = @($plan | Where-Object { $_.Kind -eq 'File' }).Count
            DirCount    = @($plan | Where-Object { $_.Kind -eq 'Dir' }).Count
            TotalBytes  = $total
        }
    }

    function Test-PsComaStagingExtractedSet {
        param(
            $State,
            [string]$Destination,
            $Plan,
            [int]$MaxObjects = 5000
        )
        Initialize-PsComaStagingNative
        $null = Test-PsComaStagingState -State $State
        $fullDestination = [IO.Path]::GetFullPath($Destination)
        if (-not $fullDestination.StartsWith($State.Path + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw "Проверяемый каталог вне каталога размещения: $fullDestination"
        }
        $expectedDirs = @{}
        $expectedFiles = @{}
        $expectedBytes = [int64]0
        foreach ($item in $Plan) {
            $key = $item.RelativePath.ToLowerInvariant()
            if ($item.Kind -eq 'Dir') { $expectedDirs[$key] = $item.RelativePath }
            else {
                $expectedFiles[$key] = [int64]$item.Length
                $expectedBytes += [int64]$item.Length
            }
        }
        # ZIP-архив может не содержать отдельных записей каталогов: предки
        # планируемых путей создаются неявно и считаются ожидаемыми.
        foreach ($item in $Plan) {
            $parts = $item.RelativePath -split '\\'
            $accumulated = ''
            for ($index = 0; $index -lt $parts.Count - 1; $index++) {
                $accumulated = [string]::Join([char]92, $parts[0..$index])
                $expectedDirs[$accumulated.ToLowerInvariant()] = $accumulated
            }
        }
        $actualDirs = @{}
        $actualFiles = @{}
        $stack = New-Object System.Collections.Generic.Stack[string]
        $stack.Push($fullDestination)
        $objects = 0
        while ($stack.Count -gt 0) {
            $current = $stack.Pop()
            $currentAttributes = [PsComa.StagingNative]::GetAttributes($current)
            if (($currentAttributes -band 0x400) -ne 0) {
                throw "В распакованном наборе найдена точка повторной обработки: $current"
            }
            foreach ($child in @([IO.Directory]::GetFileSystemEntries($current))) {
                $objects++
                if ($objects -gt $MaxObjects) { throw 'Распакованный набор превышает допустимое число объектов.' }
                $attributes = [PsComa.StagingNative]::GetAttributes($child)
                if (($attributes -band 0x400) -ne 0) {
                    throw "В распакованном наборе найдена точка повторной обработки: $child"
                }
                $relative = $child.Substring($fullDestination.Length + 1)
                $key = $relative.ToLowerInvariant()
                if (($attributes -band 0x10) -ne 0) {
                    $actualDirs[$key] = $relative
                    $stack.Push($child)
                }
                else {
                    $actualFiles[$key] = (New-Object System.IO.FileInfo -ArgumentList $child).Length
                }
            }
        }
        foreach ($key in $expectedFiles.Keys) {
            if (-not $actualFiles.ContainsKey($key)) { throw "В распакованном наборе отсутствует файл: $key" }
            if ([int64]$actualFiles[$key] -ne [int64]$expectedFiles[$key]) {
                throw "Размер распакованного файла не совпал: $key"
            }
        }
        foreach ($key in $expectedDirs.Keys) {
            if (-not $actualDirs.ContainsKey($key)) { throw "В распакованном наборе отсутствует каталог: $key" }
        }
        foreach ($key in $actualFiles.Keys) {
            if (-not $expectedFiles.ContainsKey($key)) { throw "В распакованном наборе есть посторонний файл: $key" }
        }
        foreach ($key in $actualDirs.Keys) {
            if (-not $expectedDirs.ContainsKey($key)) { throw "В распакованном наборе есть посторонний каталог: $key" }
        }
        $trusted = @(Get-PsComaStagingTrustedSids)
        $checkPaths = New-Object System.Collections.Generic.List[string]
        $checkPaths.Add($fullDestination)
        foreach ($relative in $actualDirs.Values) { $checkPaths.Add([IO.Path]::Combine($fullDestination, $relative)) }
        foreach ($relative in $actualFiles.Keys) {
            $checkPaths.Add([IO.Path]::Combine($fullDestination, $relative))
        }
        foreach ($checkPath in $checkPaths) {
            $handle = [IntPtr]::Zero
            try {
                $handle = [PsComa.StagingNative]::OpenPath($checkPath, $true, 0x00020080, 0x00000007)
                $report = Get-PsComaStagingAclReport -Handle $handle -Purpose "распакованный объект $checkPath" -DangerMask 0xD0156 -TrustedSids $trusted
                if (-not $report.Safe) {
                    throw "Наследование прав распакованного набора нарушено: $($report.Reason)"
                }
            }
            finally {
                if ($handle -ne [IntPtr]::Zero) { $null = [PsComa.StagingNative]::CloseHandle($handle) }
            }
        }
        return [pscustomobject]@{
            Destination = $fullDestination
            FileCount   = $actualFiles.Count
            DirCount    = $actualDirs.Count
            TotalBytes  = $expectedBytes
        }
    }
    #endregion PsComa.StagingCore

    function Get-CdiEffectiveTempPath {
        $path = [PsComa.CdiNative]::GetEffectiveTempPath()
        if ([string]::IsNullOrWhiteSpace($path)) {
            throw 'Не удалось получить эффективный временный каталог через GetTempPathW.'
        }
        if (-not (Test-CdiLocalAbsolutePath $path)) {
            throw "Эффективный временный каталог не является локальным абсолютным путём: $path"
        }
        return $path
    }

    function Test-CdiLocalAbsolutePath {
        param([string]$Path)
        if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
        if (-not [System.IO.Path]::IsPathRooted($Path)) { return $false }
        if ($Path.StartsWith('\\') -or $Path.StartsWith('//')) { return $false }
        if ($Path -notmatch '^[A-Za-z]:\\') { return $false }
        if ($Path -match '::') { return $false }
        return $true
    }

    # Addressable Win32 existence: only ERROR_FILE_NOT_FOUND and
    # ERROR_PATH_NOT_FOUND mean absent; every other failure is an error.
    function Test-CdiFilePresent {
        param([string]$Path)
        $attributes = [PsComa.CdiNative]::GetFileAttributesW($Path)
        if ($attributes -ne [uint32]::MaxValue) { return $true }
        $error = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($error -eq 2 -or $error -eq 3) { return $false }
        throw "Не удалось проверить $Path (Win32 $error)."
    }

    # The launcher must live in a directory no other principal can modify while
    # the elevated executable runs. The documented staging location is
    # %LOCALAPPDATA%\Temp; it must be local, free of reparse ancestors, owned by
    # the current user, SYSTEM or Administrators, and not writable by users.
    # Only the current user, SYSTEM and local Administrators may hold the given
    # rights. Any other allow rule is a refusal; explicit deny rules are fine.
    # Trust model: the staging directory and its ancestors up to the profile
    # LocalAppData must be controlled only by the current user, SYSTEM or local
    # Administrators. Root C: create rights are not treated as the right to
    # replace an existing ancestor; the immediate ancestors are checked for
    # delete-child instead, so a foreign principal cannot swap the directory.
    # PowerShell surfaces a COM HRESULT as a mapped .NET exception, so the
    # chain is searched for ERROR_FILE_NOT_FOUND (0x80070002); any other
    # failure remains an error.
    function Test-CdiMissingObjectException {
        param($Exception)
        $current = $Exception
        $depth = 0
        while ($null -ne $current -and $depth -lt 10) {
            $hresult = [uint32]([int64]$current.HResult -band 4294967295)
            if ($hresult -eq [uint32]2147942402) { return $true }
            $current = $current.InnerException
            $depth++
        }
        return $false
    }

    # The scheduled task is queried by name (HRESULT 0x80070002 means absent,
    # anything else is an error) and cross-checked with the native task store
    # file, so a filtered or partial listing can never look like absence.
    function Test-CdiScheduledTaskPresent {
        $service = $null
        $root = $null
        $foundByService = $false
        try {
            $service = New-Object -ComObject Schedule.Service
            $service.Connect()
            $root = $service.GetFolder('\')
            try {
                $task = $root.GetTask('CrystalDiskInfo')
                try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($task) } catch { }
                $foundByService = $true
            }
            catch {
                if (-not (Test-CdiMissingObjectException $_.Exception)) {
                    throw ("GetTask не подтвердил отсутствие задачи: {0}" -f $_.Exception.Message)
                }
            }
        }
        catch {
            throw "Не удалось адресно проверить задачу планировщика CrystalDiskInfo: $($_.Exception.Message)"
        }
        finally {
            if ($null -ne $root) { try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($root) } catch { } }
            if ($null -ne $service) { try { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($service) } catch { } }
        }
        $windowsPath = [PsComa.CdiNative]::GetWindowsPath()
        $tasksDirectory = [System.IO.Path]::Combine($windowsPath, 'System32', 'Tasks')
        if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
            $tasksDirectory = [System.IO.Path]::Combine($windowsPath, 'Sysnative', 'Tasks')
        }
        $filePresent = Test-CdiFilePresent ([System.IO.Path]::Combine($tasksDirectory, 'CrystalDiskInfo'))
        if ($foundByService -ne $filePresent) {
            throw 'Проверки задачи планировщика разошлись: состояние CrystalDiskInfo не определено однозначно.'
        }
        return $foundByService
    }
    # TEMP/TMP for the elevated process may come from the profile registry
    # rather than from this process, so both sources are read.
    function Get-CdiEnvironmentValue {
        param(
            [string]$Name,
            [Microsoft.Win32.RegistryHive]$Hive,
            [string]$Path
        )
        if ([string]::IsNullOrWhiteSpace($Path)) {
            if ($Hive -eq [Microsoft.Win32.RegistryHive]::CurrentUser) {
                $Path = 'Environment'
            }
            else {
                $Path = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
            }
        }
        $path = $Path
        $values = @()
        foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($Hive, $view)
            try {
                $key = $base.OpenSubKey($path, $false)
                if ($null -eq $key) {
                    $values += $null
                }
                else {
                    try {
                        $value = $key.GetValue($Name, $null)
                        if ($null -eq $value) {
                            $values += $null
                        }
                        else {
                            $kind = $key.GetValueKind($Name)
                            if ($kind -ne [Microsoft.Win32.RegistryValueKind]::String -and
                                $kind -ne [Microsoft.Win32.RegistryValueKind]::ExpandString) {
                                throw "Значение ${path}\${Name} имеет тип $kind, ожидалась строка."
                            }
                            $values += [string]$value
                        }
                    }
                    finally {
                        $key.Dispose()
                    }
                }
            }
            finally {
                $base.Dispose()
            }
        }
        if ($null -eq $values[0] -and $null -eq $values[1]) { return $null }
        if ($null -eq $values[0] -or $null -eq $values[1] -or $values[0] -ne $values[1]) {
            throw "Представления реестра для ${path}\${Name} различаются; значение не определено однозначно."
        }
        return $values[0]
    }

    # TEMP and TMP fall back independently: HKCU\Environment, then
    # HKCU\Volatile Environment, then the machine profile. Every present value
    # is a candidate, but only the selected value and a differing volatile value
    # are collected; an unresolved %VAR% and differing candidates are refusals.
    function Get-CdiAudioTempCandidates {
        param(
            [string]$Effective,
            $UserProfile,
            $VolatileEnvironment,
            $MachineProfile
        )
        $roots = New-Object System.Collections.Generic.List[string]
        if ([string]::IsNullOrWhiteSpace($Effective)) {
            throw 'Эффективный временный каталог пуст.'
        }
        $roots.Add($Effective)
        foreach ($name in @('TEMP', 'TMP')) {
            $chosen = $null
            foreach ($source in @($UserProfile, $VolatileEnvironment, $MachineProfile)) {
                if ($null -ne $source -and $source.ContainsKey($name) -and -not [string]::IsNullOrWhiteSpace([string]$source[$name])) {
                    $chosen = [string]$source[$name]
                    break
                }
            }
            $volatileValue = $null
            if ($null -ne $VolatileEnvironment -and $VolatileEnvironment.ContainsKey($name) -and
                -not [string]::IsNullOrWhiteSpace([string]$VolatileEnvironment[$name])) {
                $volatileValue = [string]$VolatileEnvironment[$name]
            }
            foreach ($candidate in @($chosen, $volatileValue)) {
                if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
                $expanded = [Environment]::ExpandEnvironmentVariables($candidate)
                if ($expanded -match '%[^%]*%') {
                    throw "В $name осталась неразрешённая переменная среды: $candidate"
                }
                $roots.Add($expanded)
            }
        }
        return $roots
    }

    # The elevated process is created by the elevation service, so its TEMP can
    # come from the profile registry instead of this environment. Both roots are
    # collected; a difference is refused because it cannot be proven which
    # directory the elevated executable will use for its audio files.
    function Get-CdiAudioTempRoots {
        $userProfile = @{}
        $volatileEnvironment = @{}
        $machineProfile = @{}
        foreach ($name in @('TEMP', 'TMP')) {
            $value = Get-CdiEnvironmentValue -Name $name -Hive CurrentUser
            if (-not [string]::IsNullOrWhiteSpace($value)) { $userProfile[$name] = $value }
            $value = Get-CdiEnvironmentValue -Name $name -Hive CurrentUser -Path 'Volatile Environment'
            if (-not [string]::IsNullOrWhiteSpace($value)) { $volatileEnvironment[$name] = $value }
            $value = Get-CdiEnvironmentValue -Name $name -Hive LocalMachine
            if (-not [string]::IsNullOrWhiteSpace($value)) { $machineProfile[$name] = $value }
        }
        $candidates = @(Get-CdiAudioTempCandidates -Effective (Get-CdiEffectiveTempPath) -UserProfile $userProfile -VolatileEnvironment $volatileEnvironment -MachineProfile $machineProfile)
        $unique = New-Object System.Collections.Generic.List[string]
        $seen = @{}
        foreach ($candidate in $candidates) {
            if (-not (Test-CdiLocalAbsolutePath $candidate)) {
                throw "Временный каталог не является локальным абсолютным путём: $candidate"
            }
            $normalized = ConvertTo-CdiNormalizedPath $candidate
            if ([string]::IsNullOrWhiteSpace($normalized)) {
                throw "Не удалось нормализовать временный каталог: $candidate"
            }
            $key = $normalized.ToLowerInvariant()
            if (-not $seen.ContainsKey($key)) {
                $seen[$key] = $true
                $unique.Add($normalized)
            }
        }
        return $unique.ToArray()
    }

    function Test-CdiAudioTempAmbiguity {
        param([string[]]$Roots)
        if ($null -eq $Roots -or $Roots.Count -eq 0) { return $true }
        $unique = @($Roots |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { (ConvertTo-CdiNormalizedPath $_).ToLowerInvariant() } |
            Select-Object -Unique)
        return ($unique.Count -ne 1)
    }

    function Find-CdiConflicts {
        $conflicts = @()

        $mutexFound = $false
        try {
            $mutex = [System.Threading.Mutex]::OpenExisting('CrystalDiskInfo')
            $mutex.Dispose()
            $mutexFound = $true
        }
        catch [System.Threading.WaitHandleCannotBeOpenedException] {
            $mutexFound = $false
        }
        catch [System.UnauthorizedAccessException] {
            throw "Не удалось проверить мьютекс CrystalDiskInfo в текущем сеансе: $($_.Exception.Message)"
        }
        if ($mutexFound) {
            $conflicts += 'в текущем сеансе уже открыт мьютекс CrystalDiskInfo (запущен другой экземпляр).'
        }

        $mainNames = @('DiskInfo32', 'DiskInfo64', 'DiskInfoA64')
        try {
            $running = @(Get-Process -ErrorAction Stop | Where-Object { $mainNames -contains $_.ProcessName })
        }
        catch {
            throw "Не удалось перечислить процессы: $($_.Exception.Message)"
        }
        foreach ($process in $running) {
            $sessionText = ''
            try {
                $sessionText = " (сеанс $($process.SessionId))"
            }
            catch {
                $sessionText = ''
            }
            $conflicts += "запущен процесс $($process.ProcessName) PID $($process.Id)$sessionText."
        }

        if (Test-CdiScheduledTaskPresent) {
            $conflicts += 'в корне планировщика есть задача CrystalDiskInfo (в том числе отключённая или скрытая).'
        }

        if (Test-CdiRegistryKeyPresent -Path 'SYSTEM\CurrentControlSet\Services\EventLog\Application\CrystalDiskInfo' -Hive LocalMachine) {
            $conflicts += 'зарегистрирован источник журнала событий CrystalDiskInfo (HKLM\SYSTEM\CurrentControlSet\Services\EventLog\Application\CrystalDiskInfo).'
        }

        if (Test-CdiRegistryKeyPresent -Path 'Software\Crystal Dew World\CrystalDiskInfo' -Hive CurrentUser) {
            $conflicts += 'существует ключ общего состояния HKCU\Software\Crystal Dew World\CrystalDiskInfo.'
        }

        $runValue = Get-CdiRegistryValue -Path 'Software\Microsoft\Windows\CurrentVersion\Run' -Name 'CrystalDiskInfo' -Hive CurrentUser
        if ($null -ne $runValue) {
            $conflicts += 'в автозагрузке HKCU\Software\Microsoft\Windows\CurrentVersion\Run есть значение CrystalDiskInfo.'
        }

        $tempRoots = @(Get-CdiAudioTempRoots)
        if (Test-CdiAudioTempAmbiguity $tempRoots) {
            $conflicts += ("нельзя доказать единый временный каталог для повышенного процесса: " + ($tempRoots -join '; '))
        }
        else {
            $tempPath = $tempRoots[0]
            foreach ($name in @('CrystalDiskInfo.opus', 'CrystalDiskInfo.wav')) {
                $filePath = [System.IO.Path]::Combine($tempPath, $name)
                if (Test-CdiFilePresent $filePath) {
                    $conflicts += "во временном каталоге ($tempPath) есть файл $name."
                }
            }
        }

        return $conflicts
    }

    function Get-CdiWtsValue {
        param(
            [int]$SessionId,
            [int]$InfoClass,
            [bool]$AsString
        )
        $buffer = [IntPtr]::Zero
        [int]$bytes = 0
        if (-not [PsComa.CdiNative]::WTSQuerySessionInformation([IntPtr]::Zero, $SessionId, $InfoClass, [ref]$buffer, [ref]$bytes)) {
            $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            throw "WTSQuerySessionInformation вернул ошибку ${code}."
        }
        try {
            if ($AsString) {
                return [System.Runtime.InteropServices.Marshal]::PtrToStringUni($buffer)
            }
            return [System.Runtime.InteropServices.Marshal]::ReadInt32($buffer)
        }
        finally {
            [PsComa.CdiNative]::WTSFreeMemory($buffer)
        }
    }

    # TokenElevationType values follow winnt.h: Default=1, Full=2, Limited=3.
    # A missing OpenThreadToken means no impersonation (ERROR_NO_TOKEN); any
    # other OpenThreadToken failure is refused rather than guessed.
    function Get-CdiElevationState {
        $state = [pscustomobject]@{
            Errors                     = @()
            ProcessUser                = $null
            ProcessSid                 = $null
            ThreadSid                  = $null
            Impersonating              = $null
            IsElevated                 = $null
            ElevationType              = $null
            IsAdminMember              = $null
            LinkedTokenExists          = $null
            LinkedSid                  = $null
            LinkedIsElevated           = $null
            LinkedElevationType        = $null
            LinkedIsAdminMember        = $null
            OsMajor                    = $null
            OsBuild                    = $null
            OsVersionReliable          = $false
            SessionId                  = $null
            SessionUser                = $null
            SessionDomain              = $null
            SessionState               = $null
            SessionUserMatch           = $null
            EnableLua                  = $null
            EnableLuaPresent           = $null
            ConsentPromptBehaviorAdmin = $null
            ConsentBehaviorPresent     = $null
            ApPolicyPresent            = $null
            ApPolicyValue              = $null
            ConsentPromptBehaviorUser  = $null
            FilterAdministratorToken   = $null
            PromptOnSecureDesktop      = $null
        }

        try {
            $state.ProcessUser = [System.Security.Principal.WindowsIdentity]::GetCurrent($false).Name
        }
        catch {
            $state.Errors += "Не удалось определить имя учётной записи процесса: $($_.Exception.Message)"
        }

        $processToken = [IntPtr]::Zero
        $threadToken = [IntPtr]::Zero
        $linkedToken = [IntPtr]::Zero
        try {
            if (-not [PsComa.CdiNative]::OpenProcessToken([PsComa.CdiNative]::GetCurrentProcess(), 0x0008, [ref]$processToken)) {
                $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                throw "OpenProcessToken вернул ошибку ${code}."
            }
            $state.ProcessSid = [PsComa.CdiNative]::GetTokenUserSid($processToken)
            if ([string]::IsNullOrWhiteSpace($state.ProcessSid)) {
                throw 'Не удалось прочитать SID токена процесса.'
            }

            $elevated = 0
            $elevationType = 0
            if (-not [PsComa.CdiNative]::TryGetElevation($processToken, [ref]$elevated, [ref]$elevationType)) {
                $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                throw "GetTokenInformation(TokenElevation) вернул ошибку ${code}."
            }
            $state.IsElevated = ($elevated -ne 0)
            $state.ElevationType = $elevationType

            $enabled = $false
            if (-not [PsComa.CdiNative]::TryAdministratorsEnabled($processToken, [ref]$enabled)) {
                $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                throw "GetTokenInformation(TokenGroups) для primary вернул ошибку ${code}."
            }
            $state.IsAdminMember = $enabled

            # Any thread token, even with the same SID, is treated as
            # impersonation and refused.
            if ([PsComa.CdiNative]::OpenThreadToken([PsComa.CdiNative]::GetCurrentThread(), 0x0008, $true, [ref]$threadToken)) {
                $state.ThreadSid = [PsComa.CdiNative]::GetTokenUserSid($threadToken)
                $state.Impersonating = $true
            }
            else {
                $threadError = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                if ($threadError -eq 1008) {
                    $state.Impersonating = $false
                }
                else {
                    throw "OpenThreadToken вернул ошибку ${threadError}."
                }
            }

            $state.LinkedTokenExists = $false
            if ([PsComa.CdiNative]::TryGetLinkedToken($processToken, [ref]$linkedToken)) {
                $state.LinkedTokenExists = $true
                $state.LinkedSid = [PsComa.CdiNative]::GetTokenUserSid($linkedToken)
                $linkedElevated = 0
                $linkedType = 0
                if (-not [PsComa.CdiNative]::TryGetElevation($linkedToken, [ref]$linkedElevated, [ref]$linkedType)) {
                    $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "GetTokenInformation для связанного токена вернул ошибку ${code}."
                }
                $state.LinkedIsElevated = ($linkedElevated -ne 0)
                $state.LinkedElevationType = $linkedType
                $linkedEnabled = $false
                if (-not [PsComa.CdiNative]::TryAdministratorsEnabled($linkedToken, [ref]$linkedEnabled)) {
                    $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                    throw "GetTokenInformation(TokenGroups) для связанного токена вернул ошибку ${code}."
                }
                $state.LinkedIsAdminMember = $linkedEnabled
            }
        }
        catch {
            $state.Errors += "Не удалось прочитать сведения о токене: $($_.Exception.Message)"
        }
        finally {
            if ($linkedToken -ne [IntPtr]::Zero) { $null = [PsComa.CdiNative]::CloseHandle($linkedToken) }
            if ($threadToken -ne [IntPtr]::Zero) { $null = [PsComa.CdiNative]::CloseHandle($threadToken) }
            if ($processToken -ne [IntPtr]::Zero) { $null = [PsComa.CdiNative]::CloseHandle($processToken) }
        }

        try {
            $state.SessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
            $state.SessionUser = Get-CdiWtsValue -SessionId $state.SessionId -InfoClass 5 -AsString $true
            $state.SessionDomain = Get-CdiWtsValue -SessionId $state.SessionId -InfoClass 7 -AsString $true
            $state.SessionState = Get-CdiWtsValue -SessionId $state.SessionId -InfoClass 8 -AsString $false
        }
        catch {
            $state.Errors += "Не удалось получить сведения о сеансе Windows: $($_.Exception.Message)"
        }

        $state.SessionUserMatch = $false
        if (-not [string]::IsNullOrWhiteSpace($state.SessionUser) -and -not [string]::IsNullOrWhiteSpace($state.ProcessSid)) {
            try {
                $account = $state.SessionUser
                if (-not [string]::IsNullOrWhiteSpace($state.SessionDomain)) {
                    $account = "$($state.SessionDomain)\$($state.SessionUser)"
                }
                $sessionSid = (New-Object System.Security.Principal.NTAccount($account)).Translate([System.Security.Principal.SecurityIdentifier]).Value
                $state.SessionUserMatch = [string]::Equals($sessionSid, $state.ProcessSid, [StringComparison]::OrdinalIgnoreCase)
            }
            catch {
                $state.SessionUserMatch = $false
                $state.Errors += "Не удалось сопоставить учётную запись сеанса с SID процесса: $($_.Exception.Message)"
            }
        }

        try {
            $policy = Get-CdiUacPolicy -Name 'EnableLUA' -Default 1
            $state.EnableLua = $policy.Value
            $state.EnableLuaPresent = $policy.Present
        }
        catch { $state.Errors += $_.Exception.Message }
        try {
            $policy = Get-CdiUacPolicy -Name 'ConsentPromptBehaviorAdmin' -Default 5
            $state.ConsentPromptBehaviorAdmin = $policy.Value
            $state.ConsentBehaviorPresent = $policy.Present
        }
        catch { $state.Errors += $_.Exception.Message }
        try {
            $policy = Get-CdiUacPolicy -Name 'TypeOfAdminApprovalMode' -Default 1
            $state.ApPolicyPresent = $policy.Present
            $state.ApPolicyValue = $policy.Value
        }
        catch { $state.Errors += $_.Exception.Message }
        try { $state.ConsentPromptBehaviorUser = (Get-CdiUacPolicy -Name 'ConsentPromptBehaviorUser' -Default 3).Value } catch { $state.Errors += $_.Exception.Message }
        try { $state.FilterAdministratorToken = (Get-CdiUacPolicy -Name 'FilterAdministratorToken' -Default 0).Value } catch { $state.Errors += $_.Exception.Message }
        try { $state.PromptOnSecureDesktop = (Get-CdiUacPolicy -Name 'PromptOnSecureDesktop' -Default 1).Value } catch { $state.Errors += $_.Exception.Message }

        try {
            $version = [Environment]::OSVersion.Version
            $registryBuild = Get-CdiRegistryValue -Path 'SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name 'CurrentBuildNumber' -Hive LocalMachine
            $state.OsMajor = [int]$version.Major
            $state.OsBuild = [int]$version.Build
            $state.OsVersionReliable = $false
            if ($null -ne $registryBuild) {
                $parsedBuild = 0
                if ([int]::TryParse([string]$registryBuild, [ref]$parsedBuild) -and $parsedBuild -eq $state.OsBuild) {
                    $state.OsVersionReliable = $true
                }
            }
        }
        catch {
            $state.Errors += "Не удалось надёжно определить версию Windows: $($_.Exception.Message)"
        }

        return $state
    }

    # Pure decision step so the policy matrix can be verified without elevation.
    # Consent is accepted only when the UAC policies are explicitly configured;
    # Administrator Protection and unknown modes are refused.
    function Get-CdiElevationDecision {
        param($State)
        if ($State.Errors.Count -gt 0) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = $State.Errors[0] }
        }
        if ($State.Impersonating -ne $false) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Не удалось исключить имперсонацию потока.' }
        }
        if (-not $State.SessionUserMatch) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Не удалось доказать, что процесс запущен в учётной записи интерактивного пользователя.' }
        }
        if ($State.SessionState -ne 0) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = "Сеанс Windows не активен (состояние $($State.SessionState))." }
        }
        # TypeOfAdminApprovalMode: 1 = legacy, 2 = Administrator Protection.
        # Any present value other than legacy is treated as AP or unknown.
        if ($State.ApPolicyPresent -eq $true -and $State.ApPolicyValue -ne 1) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = "Политика TypeOfAdminApprovalMode=$($State.ApPolicyValue) не подтверждает legacy-режим; Administrator Protection не поддерживается." }
        }
        if ($State.IsElevated) {
            # The primary token is the authority for an already elevated process;
            # a linked filtered token must never be substituted here.
            if (-not $State.IsAdminMember) {
                return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Повышенный процесс не имеет включённой группы администраторов в primary-токене.' }
            }
            if ($State.ElevationType -eq 2) {
                return [pscustomobject]@{ Allowed = $true; Kind = 'Elevated'; Reason = 'Процесс уже запущен обычным полным токеном администратора.' }
            }
            if ($State.ElevationType -eq 1 -and $State.EnableLuaPresent -eq $true -and $State.EnableLua -eq 0) {
                return [pscustomobject]@{ Allowed = $true; Kind = 'Elevated'; Reason = 'UAC отключён явной политикой EnableLUA=0; процесс уже имеет полные права администратора.' }
            }
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = "Повышенный токен не является обычным полным токеном (TokenElevationType=$($State.ElevationType)); возможна Administrator Protection или иное неизвестное состояние." }
        }
        if ($State.ElevationType -ne 3) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = "Ограниченный токен администратора не подтверждён (TokenElevationType=$($State.ElevationType))." }
        }
        if ($State.IsAdminMember -ne $false) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Ограниченный токен не должен содержать включённую группу администраторов.' }
        }
        if ($State.EnableLuaPresent -ne $true -or $State.EnableLua -ne 1) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Не удалось доказать, что UAC включён явной политикой EnableLUA=1.' }
        }
        if ($State.ConsentBehaviorPresent -ne $true) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Режим согласия UAC не задан явно; повышение не запускается.' }
        }
        # The absence of TypeOfAdminApprovalMode is not proof of legacy mode.
        # Limited is accepted only with an explicit legacy value.
        if ($State.ApPolicyPresent -ne $true -or $State.ApPolicyValue -ne 1) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = "Режим TypeOfAdminApprovalMode не подтверждён как legacy (present=$($State.ApPolicyPresent), value=$($State.ApPolicyValue)); повышение не запускается." }
        }
        if ($State.OsVersionReliable -ne $true -or $null -eq $State.OsMajor -or $null -eq $State.OsBuild) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Версия Windows не подтверждена двумя источниками; режим UAC не доказан.' }
        }
        # Administrator Protection is detected by the documented policy value and
        # by the SMAA SID: under AP the linked token belongs to a different account.
        # The build number is not an activity detector, so it is not used to allow
        # or deny here; it only bounds where AP can exist at all.
        if (-not $State.LinkedTokenExists -or
            [string]::IsNullOrWhiteSpace($State.LinkedSid) -or
            -not [string]::Equals($State.LinkedSid, $State.ProcessSid, [StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Связанный токен отсутствует или принадлежит другой учётной записи.' }
        }
        if ($State.LinkedIsElevated -ne $true -or $State.LinkedElevationType -ne 2 -or $State.LinkedIsAdminMember -ne $true) {
            return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Связанный токен не является полным повышенным токеном с включёнными администраторами.' }
        }
        switch ($State.ConsentPromptBehaviorAdmin) {
            2 { return [pscustomobject]@{ Allowed = $true; Kind = 'Consent'; Reason = 'Будет показан запрос согласия UAC для текущей учётной записи.' } }
            4 { return [pscustomobject]@{ Allowed = $true; Kind = 'Consent'; Reason = 'Будет показан запрос согласия UAC для текущей учётной записи.' } }
            5 { return [pscustomobject]@{ Allowed = $true; Kind = 'Consent'; Reason = 'Будет показан запрос согласия UAC для текущей учётной записи.' } }
            1 { return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Политика UAC требует ввод учётных данных; запуск из этой учётной записи недопустим.' } }
            3 { return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Политика UAC требует ввод учётных данных; запуск из этой учётной записи недопустим.' } }
            0 { return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = 'Политика UAC повышает права без запроса; автоматическое повышение не поддерживается.' } }
            default { return [pscustomobject]@{ Allowed = $false; Kind = $null; Reason = "Неизвестное значение ConsentPromptBehaviorAdmin: $($State.ConsentPromptBehaviorAdmin)" } }
        }
    }

    function Write-CdiIni {
        param([string]$Directory)
        $path = Join-Path $Directory 'DiskInfo.ini'
        $newLine = [Environment]::NewLine
        $content = @(
            '[Setting]'
            'Resident=0'
            'Startup=0'
            'AutoRefresh=0'
            'EventLog=0'
            'Gadget=0'
            'AlertMail=0'
            'AlertSound=0'
            'AutoAamApm=0'
        ) -join $newLine
        [System.IO.File]::WriteAllText($path, $content + $newLine, [System.Text.Encoding]::ASCII)
        return $path
    }

    function Initialize-CdiNative {
        if ('PsComa.CdiNative' -as [type]) { return }
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace PsComa
{
    public static class CdiNative
    {
        [StructLayout(LayoutKind.Sequential)]
        public struct SystemInfo
        {
            public ushort ProcessorArchitecture;
            public ushort Reserved;
            public uint PageSize;
            public IntPtr MinimumApplicationAddress;
            public IntPtr MaximumApplicationAddress;
            public IntPtr ActiveProcessorMask;
            public uint NumberOfProcessors;
            public uint ProcessorType;
            public uint AllocationGranularity;
            public ushort ProcessorLevel;
            public ushort ProcessorRevision;
        }

        [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GetCurrentThread();
        [DllImport("kernel32.dll", SetLastError = true)] public static extern bool IsWow64Process2(IntPtr process, out ushort processMachine, out ushort nativeMachine);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern void GetNativeSystemInfo(out SystemInfo info);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern uint GetTempPathW(int length, StringBuilder buffer);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern uint GetFileAttributesW(string path);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr OpenProcess(uint access, bool inherit, int processId);
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool QueryFullProcessImageName(IntPtr handle, uint flags, StringBuilder name, ref int size);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetProcessTimes(IntPtr handle, out long creation, out long exit, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError = true)] public static extern bool CloseHandle(IntPtr handle);
        [DllImport("advapi32.dll", SetLastError = true)] public static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)] public static extern bool OpenThreadToken(IntPtr thread, uint access, bool openAsSelf, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)] public static extern bool GetTokenInformation(IntPtr token, int infoClass, IntPtr info, int length, out int returnLength);
        [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool ConvertSidToStringSidW(IntPtr sid, out IntPtr text);
        [DllImport("kernel32.dll")] public static extern IntPtr LocalFree(IntPtr memory);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SHGetKnownFolderPath(ref Guid id, uint flags, IntPtr token, out IntPtr path);
        [DllImport("ole32.dll")] public static extern void CoTaskMemFree(IntPtr memory);
        [DllImport("wtsapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] public static extern bool WTSQuerySessionInformation(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytes);
        [DllImport("wtsapi32.dll")] public static extern void WTSFreeMemory(IntPtr memory);

        public static string GetEffectiveTempPath()
        {
            StringBuilder buffer = new StringBuilder(32768);
            uint length = GetTempPathW(buffer.Capacity, buffer);
            if (length == 0 || length > buffer.Capacity) { return null; }
            return buffer.ToString(0, (int)length);
        }

        private static string GetKnownFolder(Guid id)
        {
            IntPtr pointer;
            if (SHGetKnownFolderPath(ref id, 0, IntPtr.Zero, out pointer) != 0) { return null; }
            try { return Marshal.PtrToStringUni(pointer); }
            finally { CoTaskMemFree(pointer); }
        }

        public static string GetLocalAppDataPath()
        {
            Guid id = new Guid("F1B32785-6FBA-4FCF-9D55-7B8E7F157091");
            return GetKnownFolder(id);
        }

        public static string GetWindowsPath()
        {
            Guid id = new Guid("F38BF404-1D43-42F2-9305-67DE0B28FC23");
            return GetKnownFolder(id);
        }

        private static string SidToString(IntPtr sid)
        {
            IntPtr text;
            if (!ConvertSidToStringSidW(sid, out text)) { return null; }
            try { return Marshal.PtrToStringUni(text); }
            finally { LocalFree(text); }
        }

        public static string GetTokenUserSid(IntPtr token)
        {
            int needed;
            GetTokenInformation(token, 1, IntPtr.Zero, 0, out needed);
            if (needed <= 0) { return null; }
            IntPtr buffer = Marshal.AllocHGlobal(needed);
            try
            {
                if (!GetTokenInformation(token, 1, buffer, needed, out needed)) { return null; }
                return SidToString(Marshal.ReadIntPtr(buffer));
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        public static string GetCurrentUserSid()
        {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token)) { return null; }
            try { return GetTokenUserSid(token); }
            finally { CloseHandle(token); }
        }

        public static bool TryGetElevation(IntPtr token, ref int elevated, ref int type)
        {
            IntPtr buffer = Marshal.AllocHGlobal(4);
            try
            {
                int returned;
                if (!GetTokenInformation(token, 20, buffer, 4, out returned)) { return false; }
                elevated = Marshal.ReadInt32(buffer);
                if (!GetTokenInformation(token, 18, buffer, 4, out returned)) { return false; }
                type = Marshal.ReadInt32(buffer);
                return true;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        public static bool TryGetLinkedToken(IntPtr token, ref IntPtr linked)
        {
            linked = IntPtr.Zero;
            IntPtr buffer = Marshal.AllocHGlobal(IntPtr.Size);
            try
            {
                int returned;
                if (!GetTokenInformation(token, 19, buffer, IntPtr.Size, out returned)) { return false; }
                linked = Marshal.ReadIntPtr(buffer);
                return linked != IntPtr.Zero;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        public static bool TryAdministratorsEnabled(IntPtr token, ref bool enabled)
        {
            enabled = false;
            int needed;
            GetTokenInformation(token, 2, IntPtr.Zero, 0, out needed);
            if (needed <= 0) { return false; }
            IntPtr buffer = Marshal.AllocHGlobal(needed);
            try
            {
                if (!GetTokenInformation(token, 2, buffer, needed, out needed)) { return false; }
                int count = Marshal.ReadInt32(buffer);
                int stride = IntPtr.Size == 8 ? 16 : 8;
                int start = IntPtr.Size == 8 ? 8 : 4;
                for (int i = 0; i < count; i++)
                {
                    IntPtr sid = Marshal.ReadIntPtr(buffer, start + i * stride);
                    uint attributes = (uint)Marshal.ReadInt32(buffer, start + i * stride + IntPtr.Size);
                    if (SidToString(sid) == "S-1-5-32-544")
                    {
                        enabled = ((attributes & 0x4) != 0) && ((attributes & 0x10) == 0);
                        return true;
                    }
                }
                return true;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
    }
}
'@
    }

    function ConvertTo-CdiNormalizedPath {
        param([string]$Path)
        if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
        try {
            $separators = [char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
            return [System.IO.Path]::GetFullPath($Path).TrimEnd($separators)
        }
        catch {
            return $null
        }
    }

    function Get-CdiProcessIdentity {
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
        $handle = [PsComa.CdiNative]::OpenProcess(0x1000, $false, $ProcessId)
        if ($handle -eq [IntPtr]::Zero) {
            $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            $identity.Error = "OpenProcess (PID $ProcessId) вернул ошибку ${code}: $([System.ComponentModel.Win32Exception]::new($code).Message)"
            return $identity
        }
        try {
            $buffer = [System.Text.StringBuilder]::new(32768)
            $size = $buffer.Capacity
            if (-not [PsComa.CdiNative]::QueryFullProcessImageName($handle, 0, $buffer, [ref]$size)) {
                $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
                $identity.Error = "QueryFullProcessImageName (PID $ProcessId) вернул ошибку ${code}: $([System.ComponentModel.Win32Exception]::new($code).Message)"
                return $identity
            }
            $identity.Path = $buffer.ToString()
            [int64]$creation = 0
            [int64]$exitTime = 0
            [int64]$kernel = 0
            [int64]$user = 0
            if ([PsComa.CdiNative]::GetProcessTimes($handle, [ref]$creation, [ref]$exitTime, [ref]$kernel, [ref]$user)) {
                if ($creation -gt 0) {
                    $identity.CreationTime = [datetime]::FromFileTimeUtc($creation)
                }
            }
        }
        catch {
            $identity.Error = "Не удалось получить сведения о процессе PID $($ProcessId): $($_.Exception.Message)"
        }
        finally {
            $null = [PsComa.CdiNative]::CloseHandle($handle)
        }
        return $identity
    }

    function Get-CdiTrackedProcessNames {
        return @('DiskInfo32', 'DiskInfo64', 'DiskInfoA64', 'AlertMail', 'AlertMail4', 'AlertMail48', 'opusdec')
    }

    function Get-CdiCandidateProcesses {
        try {
            $all = @(Get-Process -ErrorAction Stop)
        }
        catch {
            throw "Не удалось перечислить процессы: $($_.Exception.Message)"
        }
        $names = Get-CdiTrackedProcessNames
        $candidates = @()
        foreach ($process in $all) {
            if ($names -notcontains $process.ProcessName) { continue }
            $sessionId = $null
            $sessionError = $null
            try {
                $sessionId = $process.SessionId
            }
            catch {
                $sessionError = $_.Exception.Message
            }
            $candidates += [pscustomobject]@{
                Id           = $process.Id
                SessionId    = $sessionId
                SessionError = $sessionError
            }
        }
        return $candidates
    }

    function Test-CdiTrackedIdentity {
        param(
            $Identity,
            [string]$NormalizedExecutablePath,
            [string]$NormalizedDirectory,
            [int]$SessionId
        )
        if ($null -eq $Identity -or -not [string]::IsNullOrWhiteSpace($Identity.Error)) { return $false }
        if ($Identity.SessionId -ne $SessionId) { return $false }
        $path = ConvertTo-CdiNormalizedPath $Identity.Path
        if ([string]::IsNullOrWhiteSpace($path)) { return $false }
        if ([string]::Equals($path, $NormalizedExecutablePath, [StringComparison]::OrdinalIgnoreCase)) { return $true }
        $leaf = [System.IO.Path]::GetFileNameWithoutExtension($path)
        if (@('AlertMail', 'AlertMail4', 'AlertMail48', 'opusdec') -notcontains $leaf) { return $false }
        return $path.StartsWith($NormalizedDirectory + '\', [StringComparison]::OrdinalIgnoreCase)
    }

    function Test-CdiUacCancelled {
        param($Exception)
        $current = $Exception
        $depth = 0
        while ($null -ne $current -and $depth -lt 10) {
            if ($current -is [System.ComponentModel.Win32Exception] -and $current.NativeErrorCode -eq 1223) {
                return $true
            }
            $current = $current.InnerException
            $depth++
        }
        return $false
    }

    function Wait-CdiApplication {
        param(
            $Process,
            [string]$ExecutablePath,
            [string]$ApplicationDirectory,
            [int]$SessionId,
            [int]$GraceSeconds = 5
        )
        $normalizedExecutablePath = ConvertTo-CdiNormalizedPath $ExecutablePath
        $normalizedDirectory = ConvertTo-CdiNormalizedPath $ApplicationDirectory
        if ([string]::IsNullOrWhiteSpace($normalizedExecutablePath) -or [string]::IsNullOrWhiteSpace($normalizedDirectory)) {
            return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = 'Не удалось нормализовать путь запуска CrystalDiskInfo.' }
        }

        $everConfirmed = $false
        try {
            $initialProcess = Get-Process -Id $Process.Id -ErrorAction SilentlyContinue
            if ($null -ne $initialProcess) {
                $initialSession = $null
                try {
                    $initialSession = $initialProcess.SessionId
                }
                catch {
                    return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = "Не удалось определить сеанс запущенного процесса: $($_.Exception.Message)" }
                }
                if ($initialSession -ne $SessionId) {
                    return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = "Запущенный процесс находится в другом сеансе Windows: $initialSession." }
                }
                $initialIdentity = Get-CdiProcessIdentity -ProcessId $Process.Id -SessionId $initialSession
                if (-not [string]::IsNullOrWhiteSpace($initialIdentity.Error)) {
                    if ($null -ne (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue)) {
                        return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = "Не удалось получить полный путь запущенного процесса: $($initialIdentity.Error)" }
                    }
                }
                elseif (Test-CdiTrackedIdentity -Identity $initialIdentity -NormalizedExecutablePath $normalizedExecutablePath -NormalizedDirectory $normalizedDirectory -SessionId $SessionId) {
                    $everConfirmed = $true
                }
                else {
                    return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = "Запущенный процесс не совпал по полному пути или сеансу: $($initialIdentity.Path)" }
                }
            }

            try {
                $Process.WaitForExit()
            }
            catch {
                return [pscustomobject]@{ Safe = $false; EverConfirmed = $everConfirmed; Reason = "WaitForExit завершился ошибкой: $($_.Exception.Message)" }
            }

            $emptySince = $null
            while ($true) {
                $confirmed = @()
                $unknown = @()
                foreach ($candidate in @(Get-CdiCandidateProcesses)) {
                    if ($null -ne $candidate.SessionError -or $null -eq $candidate.SessionId) {
                        $errorText = 'идентификатор сеанса недоступен'
                        if ($null -ne $candidate.SessionError) { $errorText = $candidate.SessionError }
                        $unknown += [pscustomobject]@{ Id = $candidate.Id; Error = "Не удалось определить сеанс процесса: $errorText" }
                        continue
                    }
                    if ($candidate.SessionId -ne $SessionId) { continue }
                    $identity = Get-CdiProcessIdentity -ProcessId $candidate.Id -SessionId $candidate.SessionId
                    if (-not [string]::IsNullOrWhiteSpace($identity.Error)) {
                        $unknown += [pscustomobject]@{ Id = $identity.Id; Error = $identity.Error }
                        continue
                    }
                    if (Test-CdiTrackedIdentity -Identity $identity -NormalizedExecutablePath $normalizedExecutablePath -NormalizedDirectory $normalizedDirectory -SessionId $SessionId) {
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
                    return [pscustomobject]@{ Safe = $false; EverConfirmed = $everConfirmed; Reason = "Не удалось получить полный путь процесса: $details" }
                }
                if ($null -eq $emptySince) { $emptySince = Get-Date }
                if (((Get-Date) - $emptySince).TotalSeconds -ge $GraceSeconds) {
                    if (-not $everConfirmed) {
                        return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = 'личность запущенного процесса не подтверждена до его завершения' }
                    }
                    return [pscustomobject]@{ Safe = $true; EverConfirmed = $true; Reason = $null }
                }
                Start-Sleep -Milliseconds 300
            }
        }
        catch {
            return [pscustomobject]@{ Safe = $false; EverConfirmed = $false; Reason = "Ошибка мониторинга CrystalDiskInfo: $($_.Exception.Message)" }
        }
    }

    # Walk without following reparse points so a junction is never traversed.
    # Delete a tree bottom-up without ever following a reparse point.
    # Remove-Item -Recurse is avoided because Windows PowerShell 5.1 may
    # traverse junctions while deleting.
    $originalTls = [Net.ServicePointManager]::SecurityProtocol
    $staging = $null
    $stagingParent = $null
    $cdiClient = $null
    $cleanupAllowed = $true

    try {
        try {
            [Net.ServicePointManager]::SecurityProtocol = $originalTls -bor [Net.SecurityProtocolType]::Tls12
        }
        catch {
        }

        Add-Type -AssemblyName System.Net.Http -ErrorAction Stop
        Initialize-CdiNative
        Initialize-PsComaStagingNative

        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::None
        $cdiClient = [System.Net.Http.HttpClient]::new($handler)
        $cdiClient.Timeout = $cdiHttpTimeout
        $cdiClient.DefaultRequestHeaders.UserAgent.ParseAdd($cdiUserAgent)

        Write-CdiNotice 'получение последнего стабильного релиза...'
        $metadata = Invoke-CdiRestJson -Uri $cdiReleaseUrl
        $asset = Select-CdiReleaseAsset $metadata
        Write-CdiNotice ("последний стабильный релиз: {0} ({1})" -f $asset.Version, $asset.FileName)

        $architecture = Get-CdiNativeArchitecture
        $executable = Select-CdiExecutable $architecture.Architecture
        Write-CdiNotice ("нативная архитектура Windows: {0} ({1}); будет запущен {2}." -f $architecture.Architecture, $architecture.Source, $executable.Name)

        $stagingParent = Get-PsComaStagingParent

        $conflicts = @(Find-CdiConflicts)
        if ($conflicts.Count -gt 0) {
            Write-CdiWarning 'обнаружены объекты, с которыми временный экземпляр CrystalDiskInfo может конфликтовать:'
            foreach ($conflict in $conflicts) { Write-CdiWarning "  - $conflict" }
            Write-CdiWarning 'запуск отменён, ничего не изменено.'
            return
        }

        $staging = New-PsComaStagingDirectory -Parent $stagingParent -Prefix 'ps-coma-crystaldiskinfo'
        $zipPath = Join-Path $staging.Path $asset.FileName

        Write-CdiNotice ("скачивание {0}..." -f $asset.FileName)
        Save-CdiDownload -Uri $asset.Uri -Path $zipPath -ExpectedBytes $asset.Bytes
        $actualHash = Get-CdiSha256 $zipPath
        if (-not [string]::Equals($actualHash, $asset.Sha256, [StringComparison]::OrdinalIgnoreCase)) {
            throw "SHA-256 не совпал: ожидался $($asset.Sha256), получен $actualHash. Архив не будет распакован."
        }
        Write-CdiNotice 'SHA-256 совпал.'

        $expanded = Expand-PsComaStagingArchive -State $staging -ArchivePath $zipPath -DestinationName 'app' -MaxEntries 5000 -MaxEntryBytes $cdiMaxEntryBytes -MaxTotalBytes $cdiMaxExtractedBytes
        $extractDir = $expanded.Destination

        # The generated INI is registered in the expected set before the exact-set
        # check, so the check stays enabled and the final tree is compared exactly.
        $iniPath = Write-CdiIni $extractDir
        $plan = New-Object System.Collections.Generic.List[object]
        foreach ($item in $expanded.Plan) { $plan.Add($item) }
        $plan.Add([pscustomobject]@{ RelativePath = 'DiskInfo.ini'; Kind = 'File'; Length = [int64](Get-Item -LiteralPath $iniPath).Length })
        $null = Test-PsComaStagingExtractedSet -State $staging -Destination $extractDir -Plan $plan

        Test-CdiApplicationLayout -Directory $extractDir -Version $asset.Version
        Write-CdiNotice 'структура архива, PE-архитектуры и подписи CrystalMark Inc. проверены.'
        Write-CdiNotice 'создан минимальный DiskInfo.ini с безопасными значениями.'

        $exePath = Join-Path $extractDir $executable.Name

        $elevation = Get-CdiElevationState
        $decision = Get-CdiElevationDecision $elevation
        if (-not $decision.Allowed) {
            Write-CdiWarning "запуск отменён: $($decision.Reason)"
            return
        }
        Write-CdiNotice $decision.Reason

        # The whole set is repeated immediately before Shell: conflicts, exact
        # extracted set, staging identity, a fresh UAC decision and the signature.
        $lateConflicts = @(Find-CdiConflicts)
        if ($lateConflicts.Count -gt 0) {
            Write-CdiWarning 'перед запуском появились конфликты:'
            foreach ($conflict in $lateConflicts) { Write-CdiWarning "  - $conflict" }
            Write-CdiWarning 'запуск отменён, ничего не изменено.'
            return
        }

        $null = Test-PsComaStagingState -State $staging
        $null = Test-PsComaStagingExtractedSet -State $staging -Destination $extractDir -Plan $plan

        $lateElevation = Get-CdiElevationState
        $lateDecision = Get-CdiElevationDecision $lateElevation
        if (-not $lateDecision.Allowed) {
            Write-CdiWarning "запуск отменён: $($lateDecision.Reason)"
            return
        }

        if (-not (Test-CdiSignature $exePath) -or (Get-CdiPeMachine $exePath) -ne $executable.Machine) {
            throw 'Проверка запускаемого файла перед стартом не пройдена.'
        }

        $sessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
        Write-CdiNotice 'запуск CrystalDiskInfo...'
        $startInfo = [System.Diagnostics.ProcessStartInfo]::new($exePath)
        $startInfo.UseShellExecute = $true
        $startInfo.WorkingDirectory = $extractDir
        $startInfo.Verb = 'open'
        $cleanupAllowed = $false
        try {
            $process = [System.Diagnostics.Process]::Start($startInfo)
        }
        catch {
            if (Test-CdiUacCancelled $_.Exception) {
                $cleanupAllowed = $true
                Write-CdiWarning 'запуск отменён в окне UAC.'
                return
            }
            throw "Не удалось запустить CrystalDiskInfo: $($_.Exception.Message)"
        }
        if ($null -eq $process) {
            throw 'Windows не вернул процесс CrystalDiskInfo после запуска.'
        }

        $waitResult = Wait-CdiApplication -Process $process -ExecutablePath $exePath -ApplicationDirectory $extractDir -SessionId $sessionId -GraceSeconds $cdiGraceSeconds
        if ($waitResult.Safe) {
            $cleanupAllowed = $true
            if ($waitResult.EverConfirmed) {
                Write-CdiNotice 'приложение завершено.'
            }
            else {
                Write-CdiWarning 'CrystalDiskInfo завершился сразу; возможно, уже запущен другой экземпляр.'
            }
        }
        else {
            Write-CdiWarning 'не удалось безопасно подтвердить завершение CrystalDiskInfo.'
            Write-CdiWarning ("причина: {0}" -f $waitResult.Reason)
            Write-CdiWarning 'временный каталог не будет удалён автоматически, чтобы не затронуть работающий экземпляр.'
        }
    }
    catch {
        Write-CdiError $_.Exception.Message
    }
    finally {
        try {
            [Net.ServicePointManager]::SecurityProtocol = $originalTls
        }
        catch {
        }
        if ($null -ne $cdiClient) {
            try { $cdiClient.Dispose() } catch { }
        }
        # A created directory is reported by its own flag, so a failing
        # Test-Path can never hide the path from the user.
        if ($null -ne $staging) {
            if (-not $cleanupAllowed) {
                Write-CdiWarning "временный каталог оставлен: $($staging.Path)"
            }
            else {
                try {
                    $cleanup = Remove-PsComaStagingDirectory -State $staging
                }
                catch {
                    $cleanup = [pscustomobject]@{ Removed = $false; Reason = $_.Exception.Message }
                }
                if (-not $cleanup.Removed) {
                    Write-CdiWarning "не удалось удалить временные файлы: $($staging.Path) ($($cleanup.Reason))"
                }
            }
            try { Close-PsComaStagingHandle -State $staging } catch { }
        }
    }
}