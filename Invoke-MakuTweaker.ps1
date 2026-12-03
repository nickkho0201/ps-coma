& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    $makuApiUrl = 'https://api.github.com/repos/MarkAdderly/MakuTweaker/releases/latest'
    $makuUserAgent = 'PS-COMA'
    $makuRestartGraceSeconds = 5
    # Жёсткие границы архива: переносимые значения, не зависят от релиза.
    $makuMaxArchiveBytes = 200MB
    $makuMaxExtractedBytes = 400MB
    $makuMaxEntries = 2000
    $makuMaxEntryBytes = 64MB
    $makuMaxRelativePathLength = 180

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
            Invoke-WebRequest -Uri $Uri -OutFile $Path -UseBasicParsing -TimeoutSec 900 -Headers @{ 'User-Agent' = $makuUserAgent }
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

    function Initialize-MakuNative {
        if ('PsComa.MakuNative' -as [type]) { return }
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

namespace PsComa
{
    public static class MakuNative
    {
        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentThread();

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool CloseHandle(IntPtr handle);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenThreadToken(IntPtr thread, uint access, bool openAsSelf, out IntPtr token);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetTokenInformation(IntPtr token, int infoClass, IntPtr info, uint length, out uint returnLength);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool ConvertStringSidToSidW(string sid, out IntPtr sidPointer);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool CheckTokenMembership(IntPtr token, IntPtr sid, out bool isMember);

        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr memory);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct OsVersionInfo
        {
            public int Size;
            public int Major;
            public int Minor;
            public int Build;
            public int PlatformId;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
            public string CsdVersion;
        }

        [DllImport("ntdll.dll")]
        private static extern int RtlGetVersion(ref OsVersionInfo info);

        [DllImport("wtsapi32.dll", SetLastError = true)]
        private static extern bool WTSQuerySessionInformationW(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out uint bytes);

        [DllImport("wtsapi32.dll")]
        private static extern void WTSFreeMemory(IntPtr memory);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern uint GetWindowsDirectoryW(StringBuilder buffer, uint length);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr LoadLibraryExW(string fileName, IntPtr file, uint flags);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool FreeLibrary(IntPtr module);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindResourceW(IntPtr module, IntPtr name, IntPtr type);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr LoadResource(IntPtr module, IntPtr resource);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr LockResource(IntPtr resource);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint SizeofResource(IntPtr module, IntPtr resource);

        public static IntPtr GetProcessTokenHandle()
        {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), 0x0008, out token))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            return token;
        }

        public static IntPtr GetThreadTokenHandle(out int error)
        {
            IntPtr token;
            if (OpenThreadToken(GetCurrentThread(), 0x0008, true, out token))
            {
                error = 0;
                return token;
            }
            error = Marshal.GetLastWin32Error();
            return IntPtr.Zero;
        }

        public static string GetTokenSid(IntPtr token)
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
                return new SecurityIdentifier(sid).Value;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        public static bool IsElevated(IntPtr token)
        {
            IntPtr buffer = Marshal.AllocHGlobal(4);
            try
            {
                uint size;
                if (!GetTokenInformation(token, 20, buffer, 4, out size))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
                return Marshal.ReadInt32(buffer) != 0;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        public static int GetElevationType(IntPtr token)
        {
            IntPtr buffer = Marshal.AllocHGlobal(4);
            try
            {
                uint size;
                if (!GetTokenInformation(token, 18, buffer, 4, out size))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
                return Marshal.ReadInt32(buffer);
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        public static IntPtr GetLinkedToken(IntPtr token)
        {
            IntPtr buffer = Marshal.AllocHGlobal(IntPtr.Size);
            try
            {
                uint size;
                if (!GetTokenInformation(token, 19, buffer, (uint)IntPtr.Size, out size))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
                return Marshal.ReadIntPtr(buffer);
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        // CheckTokenMembership возвращает 1309 для основного токена процесса,
        // поэтому членство читается из TokenGroups с учётом атрибутов группы.
        public static bool IsAdministratorsMember(IntPtr token)
        {
            uint size;
            GetTokenInformation(token, 2, IntPtr.Zero, 0, out size);
            if (size == 0) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            IntPtr buffer = Marshal.AllocHGlobal((int)size);
            try
            {
                if (!GetTokenInformation(token, 2, buffer, size, out size))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                }
                int count = Marshal.ReadInt32(buffer);
                if (count < 0 || count > 4096) { return false; }
                int groupsOffset = IntPtr.Size == 8 ? 8 : 4;
                int entrySize = IntPtr.Size == 8 ? 16 : 8;
                for (int index = 0; index < count; index++)
                {
                    IntPtr entry = new IntPtr(buffer.ToInt64() + groupsOffset + index * entrySize);
                    IntPtr sidPointer = Marshal.ReadIntPtr(entry);
                    int attributes = Marshal.ReadInt32(new IntPtr(entry.ToInt64() + IntPtr.Size));
                    string sid = new SecurityIdentifier(sidPointer).Value;
                    if (sid == "S-1-5-32-544")
                    {
                        bool enabled = (attributes & 0x4) != 0;
                        bool denyOnly = (attributes & 0x10) != 0;
                        return enabled && !denyOnly;
                    }
                }
                return false;
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }

        public static string GetWindowsDirectory()
        {
            StringBuilder buffer = new StringBuilder(512);
            uint length = GetWindowsDirectoryW(buffer, (uint)buffer.Capacity);
            if (length == 0) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            if (length >= (uint)buffer.Capacity) { throw new InvalidOperationException("Слишком длинный путь Windows."); }
            return buffer.ToString();
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool LookupAccountNameW(string system, string account, IntPtr sid, ref uint sidSize, StringBuilder domain, ref uint domainSize, out int use);

        private static string QueryWtsString(int sessionId, int infoClass)
        {
            IntPtr buffer;
            uint bytes;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, sessionId, infoClass, out buffer, out bytes))
            {
                return null;
            }
            try { return Marshal.PtrToStringUni(buffer); }
            finally { WTSFreeMemory(buffer); }
        }

        // SID учётной записи, которой принадлежит интерактивный сеанс Windows.
        public static string GetSessionUserSid(int sessionId)
        {
            string userName = QueryWtsString(sessionId, 5);
            string domainName = QueryWtsString(sessionId, 7);
            if (String.IsNullOrEmpty(userName)) { return null; }
            string account = String.IsNullOrEmpty(domainName) ? userName : domainName + "\\" + userName;
            uint sidSize = 0;
            uint domainSize = 0;
            int use;
            LookupAccountNameW(null, account, IntPtr.Zero, ref sidSize, null, ref domainSize, out use);
            if (sidSize == 0) { return null; }
            IntPtr sid = Marshal.AllocHGlobal((int)sidSize);
            try
            {
                StringBuilder domain = new StringBuilder((int)domainSize);
                if (!LookupAccountNameW(null, account, sid, ref sidSize, domain, ref domainSize, out use))
                {
                    return null;
                }
                return new SecurityIdentifier(sid).Value;
            }
            finally { Marshal.FreeHGlobal(sid); }
        }

        // RtlGetVersion не подменяется манифестом совместимости, в отличие от
        // Environment.OSVersion в Windows PowerShell 5.1.
        public static int GetKernelBuild()
        {
            OsVersionInfo info = new OsVersionInfo();
            info.Size = Marshal.SizeOf(typeof(OsVersionInfo));
            int status = RtlGetVersion(ref info);
            if (status != 0) { return -1; }
            return info.Build;
        }

        public static int GetWtsConnectState(int sessionId)
        {
            IntPtr buffer;
            uint bytes;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, sessionId, 8, out buffer, out bytes))
            {
                return -1;
            }
            try { return Marshal.ReadInt32(buffer); }
            finally { WTSFreeMemory(buffer); }
        }

        public static string GetEmbeddedManifest(string path)
        {
            IntPtr module = LoadLibraryExW(path, IntPtr.Zero, 0x00000022);
            if (module == IntPtr.Zero) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            try
            {
                IntPtr resource = FindResourceW(module, new IntPtr(1), new IntPtr(24));
                if (resource == IntPtr.Zero) { return null; }
                uint size = SizeofResource(module, resource);
                if (size == 0 || size > 1048576) { return null; }
                IntPtr loaded = LoadResource(module, resource);
                if (loaded == IntPtr.Zero) { return null; }
                IntPtr data = LockResource(loaded);
                if (data == IntPtr.Zero) { return null; }
                byte[] bytes = new byte[size];
                Marshal.Copy(data, bytes, 0, (int)size);
                return Encoding.UTF8.GetString(bytes);
            }
            finally { FreeLibrary(module); }
        }
    }
}
'@
    }

    function Get-MakuManifestLevel {
        param([string]$Path)
        Initialize-MakuNative
        try {
            $manifest = [PsComa.MakuNative]::GetEmbeddedManifest($Path)
        }
        catch {
            return [pscustomobject]@{ Level = $null; Error = "не удалось прочитать манифест: $($_.Exception.Message)" }
        }
        if ([string]::IsNullOrWhiteSpace($manifest)) {
            return [pscustomobject]@{ Level = $null; Error = 'манифест не найден в исполняемом файле' }
        }
        # Примеры в комментариях манифеста не считаются объявленным уровнем.
        $effective = [regex]::Replace($manifest, '<!--.*?-->', '', [System.Text.RegularExpressions.RegexOptions]::Singleline)
        $matches = [regex]::Matches($effective, '<requestedExecutionLevel[^>]*\blevel\s*=\s*"(?<level>[^"]+)"', 'IgnoreCase')
        if ($matches.Count -eq 0) {
            return [pscustomobject]@{ Level = $null; Error = 'в манифесте нет requestedExecutionLevel' }
        }
        if ($matches.Count -gt 1) {
            return [pscustomobject]@{ Level = $null; Error = 'в манифесте несколько requestedExecutionLevel; уровень прав неоднозначен' }
        }
        $match = $matches[0]
        return [pscustomobject]@{ Level = $match.Groups['level'].Value.ToLowerInvariant(); Error = $null }
    }

    function Get-MakuUacPolicy {
        $result = [pscustomobject]@{
            Available                  = $false
            EnableLua                  = $null
            ConsentPromptBehaviorAdmin = $null
            TypesValid                 = $false
            Error                      = $null
        }
        $key = $null
        try {
            # Политики читаются из 64-битного представления, независимо от
            # разрядности текущего процесса PowerShell.
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            try {
                $key = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System', $false)
            }
            finally { $base.Dispose() }
            if ($null -eq $key) {
                $result.Error = 'раздел политик UAC недоступен'
                return $result
            }
            $result.Available = $true
            $enableLua = $key.GetValue('EnableLUA')
            $consent = $key.GetValue('ConsentPromptBehaviorAdmin')
            $typesValid = $true
            if ($null -ne $enableLua) {
                if ($key.GetValueKind('EnableLUA') -ne [Microsoft.Win32.RegistryValueKind]::DWord) { $typesValid = $false }
                else { $result.EnableLua = [int]$enableLua }
            }
            if ($null -ne $consent) {
                if ($key.GetValueKind('ConsentPromptBehaviorAdmin') -ne [Microsoft.Win32.RegistryValueKind]::DWord) { $typesValid = $false }
                else { $result.ConsentPromptBehaviorAdmin = [int]$consent }
            }
            $result.TypesValid = $typesValid
        }
        catch {
            $result.Error = $_.Exception.Message
        }
        finally {
            if ($null -ne $key) { $key.Dispose() }
        }
        return $result
    }

    function Get-MakuWindowsBuild {
        $result = [pscustomobject]@{ Build = $null; RegistryBuild = $null; Confirmed = $false; Error = $null }
        try {
            $kernelBuild = [PsComa.MakuNative]::GetKernelBuild()
        }
        catch {
            $result.Error = "RtlGetVersion недоступен: $($_.Exception.Message)"
            return $result
        }
        if ($kernelBuild -le 0) {
            $result.Error = 'RtlGetVersion вернул неизвестную сборку'
            return $result
        }
        $result.Build = $kernelBuild
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            try {
                $key = $base.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion', $false)
            }
            finally { $base.Dispose() }
            if ($null -ne $key) {
                try {
                    $value = [string]$key.GetValue('CurrentBuildNumber')
                    $parsed = 0
                    if ([int]::TryParse($value, [ref]$parsed)) { $result.RegistryBuild = $parsed }
                }
                finally { $key.Dispose() }
            }
        }
        catch {
        }
        $result.Confirmed = ($null -ne $result.RegistryBuild -and $result.RegistryBuild -eq $result.Build)
        if (-not $result.Confirmed) {
            $result.Error = "сборка Windows не подтверждена вторым источником (ядро $($result.Build), реестр $($result.RegistryBuild))"
        }
        return $result
    }

    function Get-MakuElevationState {
        Initialize-MakuNative
        $state = [pscustomobject]@{
            ProcessSid      = $null
            Elevated        = $false
            ElevationType   = $null
            Admin           = $false
            Impersonated    = $false
            AdminProtection = $false
            Build           = $null
            BuildRegistry   = $null
            BuildConfirmed  = $false
            BuildError      = $null
            SessionId       = [Diagnostics.Process]::GetCurrentProcess().SessionId
            SessionState    = -1
            SessionActive   = $false
            SessionUserSid  = $null
            SessionSidMatches = $false
            LinkedValid     = $false
            LinkedReason    = $null
            Policies        = $null
            Error           = $null
        }
        $processToken = [IntPtr]::Zero
        $linkedToken = [IntPtr]::Zero
        try {
            $threadError = 0
            $threadToken = [PsComa.MakuNative]::GetThreadTokenHandle([ref]$threadError)
            if ($threadToken -ne [IntPtr]::Zero) {
                $state.Impersonated = $true
                $null = [PsComa.MakuNative]::CloseHandle($threadToken)
            }
            elseif ($threadError -ne 1008) {
                $state.Error = "не удалось проверить имперсонацию потока (код $threadError)"
                return $state
            }

            $buildInfo = Get-MakuWindowsBuild
            $state.Build = $buildInfo.Build
            $state.BuildRegistry = $buildInfo.RegistryBuild
            $state.BuildConfirmed = $buildInfo.Confirmed
            $state.BuildError = $buildInfo.Error

            $processToken = [PsComa.MakuNative]::GetProcessTokenHandle()
            $state.ProcessSid = [PsComa.MakuNative]::GetTokenSid($processToken)
            $state.Elevated = [PsComa.MakuNative]::IsElevated($processToken)
            $state.ElevationType = [PsComa.MakuNative]::GetElevationType($processToken)
            $state.Admin = [PsComa.MakuNative]::IsAdministratorsMember($processToken)
            $state.SessionState = [PsComa.MakuNative]::GetWtsConnectState($state.SessionId)
            $state.SessionActive = ($state.SessionState -eq 0)
            # SID сеанса сверяется с SID основного токена процесса: при другом
            # профиле (в том числе Administrator Protection/SMAA) они различаются.
            $state.SessionUserSid = [PsComa.MakuNative]::GetSessionUserSid($state.SessionId)
            $state.SessionSidMatches = (-not [string]::IsNullOrWhiteSpace($state.SessionUserSid)) -and
                [string]::Equals($state.SessionUserSid, $state.ProcessSid, [StringComparison]::OrdinalIgnoreCase)
            $state.Policies = Get-MakuUacPolicy

            if ($state.ElevationType -eq 3) {
                $linkedToken = [PsComa.MakuNative]::GetLinkedToken($processToken)
                if ($linkedToken -eq [IntPtr]::Zero) {
                    $state.LinkedReason = 'ссылочный токен отсутствует'
                }
                else {
                    $linkedSid = [PsComa.MakuNative]::GetTokenSid($linkedToken)
                    $linkedElevated = [PsComa.MakuNative]::IsElevated($linkedToken)
                    $linkedType = [PsComa.MakuNative]::GetElevationType($linkedToken)
                    $linkedAdmin = [PsComa.MakuNative]::IsAdministratorsMember($linkedToken)
                    if (-not [string]::Equals($linkedSid, $state.ProcessSid, [StringComparison]::OrdinalIgnoreCase)) {
                        $state.LinkedReason = "ссылочный токен принадлежит другому SID: $linkedSid"
                    }
                    elseif (-not $linkedElevated -or $linkedType -ne 2) {
                        $state.LinkedReason = 'ссылочный токен не является полным повышенным токеном'
                    }
                    elseif (-not $linkedAdmin) {
                        $state.LinkedReason = 'в ссылочном токене администраторы выключены'
                    }
                    else {
                        $state.LinkedValid = $true
                    }
                }
            }
        }
        catch {
            $state.Error = "не удалось определить состояние токенов: $($_.Exception.Message)"
        }
        finally {
            if ($linkedToken -ne [IntPtr]::Zero) { $null = [PsComa.MakuNative]::CloseHandle($linkedToken) }
            if ($processToken -ne [IntPtr]::Zero) { $null = [PsComa.MakuNative]::CloseHandle($processToken) }
        }
        return $state
    }

    function Get-MakuElevationDecision {
        param(
            $State,
            [string]$ManifestLevel
        )
        $decision = [pscustomobject]@{ Allowed = $false; RequiresPrompt = $false; Reason = $null }
        if ($null -eq $State) {
            $decision.Reason = 'состояние токенов не определено'
            return $decision
        }
        if (-not [string]::IsNullOrWhiteSpace($State.Error)) {
            $decision.Reason = $State.Error
            return $decision
        }
        if ($State.Impersonated) {
            $decision.Reason = 'процесс работает под имперсонацией; запуск повышенного приложения не доказан как тот же пользователь'
            return $decision
        }
        if ([string]::IsNullOrWhiteSpace($ManifestLevel)) {
            $decision.Reason = 'не удалось определить запрошенный уровень прав исполняемого файла'
            return $decision
        }
        if ($ManifestLevel -eq 'asinvoker') {
            $decision.Allowed = $true
            return $decision
        }
        if ($State.Elevated) {
            # Уже повышенный процесс: дочерний запуск получает тот же primary-токен,
            # но профиль должен быть доказан, а не выведен из одного TokenElevation.
            if ($State.ElevationType -ne 1 -and $State.ElevationType -ne 2) {
                $decision.Reason = "повышенный процесс имеет недопустимый тип токена: $($State.ElevationType)"
                return $decision
            }
            if (-not $State.SessionActive) {
                $decision.Reason = "сеанс Windows не активен (состояние $($State.SessionState))"
                return $decision
            }
            if (-not $State.SessionSidMatches) {
                $decision.Reason = "SID сеанса Windows не совпадает с SID процесса: $($State.SessionUserSid)"
                return $decision
            }
            if ($State.ElevationType -eq 2 -and -not $State.Admin) {
                $decision.Reason = 'полный токен без включённой группы администраторов'
                return $decision
            }
            $decision.Allowed = $true
            return $decision
        }
        if ($ManifestLevel -eq 'highestavailable' -and $State.ElevationType -eq 1 -and -not $State.Admin) {
            # Обычный пользователь: Windows не повышает такой процесс, дочерний
            # получает тот же токен без нового запроса UAC.
            $decision.Allowed = $true
            return $decision
        }
        if ($ManifestLevel -ne 'highestavailable' -and $ManifestLevel -ne 'requireadministrator') {
            $decision.Reason = "неизвестный уровень прав в манифесте: $ManifestLevel"
            return $decision
        }
        if ($State.ElevationType -ne 3) {
            $decision.Reason = "запуск потребует повышения, но тип токена не разделённый: $($State.ElevationType)"
            return $decision
        }
        if (-not $State.SessionActive) {
            $decision.Reason = "сеанс Windows не активен (состояние $($State.SessionState))"
            return $decision
        }
        if (-not $State.BuildConfirmed) {
            # Неизвестная или неподтверждённая сборка не позволяет исключить
            # Administrator Protection, поэтому Limited отклоняется.
            $decision.Reason = "сборка Windows не подтверждена: $($State.BuildError)"
            return $decision
        }
        if ($State.Build -ge 26100) {
            $decision.Reason = 'сборка Windows поддерживает Administrator Protection; повышение того же пользователя не доказано'
            return $decision
        }
        if ($null -eq $State.Policies -or -not $State.Policies.Available) {
            $decision.Reason = 'политики UAC недоступны'
            return $decision
        }
        if (-not $State.Policies.TypesValid) {
            $decision.Reason = 'тип значений политик UAC не REG_DWORD; режим не доказан'
            return $decision
        }
        if ($State.Policies.EnableLua -ne 1) {
            $decision.Reason = 'EnableLUA не задан явно как 1; режим UAC не доказан'
            return $decision
        }
        if ($State.Policies.ConsentPromptBehaviorAdmin -notin @(2, 4, 5)) {
            $decision.Reason = "политика согласия администратора ($($State.Policies.ConsentPromptBehaviorAdmin)) не гарантирует запрос без ввода учётных данных"
            return $decision
        }
        if (-not $State.SessionSidMatches) {
            $decision.Reason = "SID сеанса Windows не совпадает с SID процесса: $($State.SessionUserSid)"
            return $decision
        }
        if (-not $State.LinkedValid) {
            $decision.Reason = "ссылочный токен не подтверждён: $($State.LinkedReason)"
            return $decision
        }
        $decision.Allowed = $true
        $decision.RequiresPrompt = $true
        return $decision
    }

    function Test-MakuPlainDirectory {
        param([string]$Path)
        try {
            $attributes = [PsComa.StagingNative]::GetAttributes($Path)
        }
        catch {
            return $false
        }
        if (($attributes -band 0x10) -eq 0) { return $false }
        if (($attributes -band 0x400) -ne 0) { return $false }
        return $true
    }

    # HKLM читается из 64-битного представления: иначе 32-битный PowerShell
    # увидел бы WOW6432Node и не нашёл x64-раздел dotnet.
    function Get-MakuDotnetInstallLocation {
        $key = $null
        try {
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            try { $key = $base.OpenSubKey('SOFTWARE\dotnet\Setup\InstalledVersions\x64', $false) }
            finally { $base.Dispose() }
            if ($null -eq $key) { return $null }
            return [string]$key.GetValue('InstallLocation')
        }
        catch {
            return $null
        }
        finally {
            if ($null -ne $key) { $key.Dispose() }
        }
    }

    # Read-only обнаружение: официальный системный каталог x64 и подтверждение
    # из HKLM. dotnet.exe не запускается, PATH и DOTNET_ROOT_X64 не используются.
    function Get-MakuDotnetRoot {
        Initialize-MakuNative
        try {
            $windowsDirectory = [PsComa.MakuNative]::GetWindowsDirectory()
        }
        catch {
            return $null
        }
        $volumeRoot = [IO.Path]::GetPathRoot($windowsDirectory)
        if ([string]::IsNullOrWhiteSpace($volumeRoot)) { return $null }
        $programFiles = [IO.Path]::Combine($volumeRoot, 'Program Files')
        $root = [IO.Path]::Combine($programFiles, 'dotnet')
        foreach ($part in @($volumeRoot, $programFiles, $root)) {
            if (-not (Test-MakuPlainDirectory $part)) { return $null }
        }
        $installLocation = Get-MakuDotnetInstallLocation
        if (-not [string]::IsNullOrWhiteSpace($installLocation)) {
            if (-not [string]::Equals($installLocation.TrimEnd('\'), $root.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
                return $null
            }
        }
        return $root
    }

    function Get-MakuRuntimeDirectories {
        param([string]$Root)
        $runtimes = @()
        foreach ($framework in @('Microsoft.NETCore.App', 'Microsoft.WindowsDesktop.App')) {
            foreach ($base in @([IO.Path]::Combine($Root, 'shared'), [IO.Path]::Combine($Root, 'shared', 'x64'))) {
                $directory = [IO.Path]::Combine($base, $framework)
                if (-not [IO.Directory]::Exists($directory)) { continue }
                if (-not (Test-MakuPlainDirectory $directory)) {
                    throw "Каталог Runtime небезопасен (точка повторной обработки): $directory"
                }
                foreach ($versionDirectory in @([IO.Directory]::GetDirectories($directory))) {
                    $name = [IO.Path]::GetFileName($versionDirectory)
                    if ($name -notmatch '^(?<version>\d+\.\d+\.\d+)') { continue }
                    if (-not (Test-MakuPlainDirectory $versionDirectory)) {
                        throw "Каталог версии Runtime небезопасен: $versionDirectory"
                    }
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
        $root = Get-MakuDotnetRoot
        if ([string]::IsNullOrWhiteSpace($root)) {
            return [pscustomobject]@{
                DotnetPath = $null
                Runtimes   = @()
                Error      = 'Официальный системный каталог x64 .NET не найден или небезопасен.'
                Mechanism  = $null
            }
        }
        try {
            $runtimes = @(Get-MakuRuntimeDirectories $root)
        }
        catch {
            return [pscustomobject]@{
                DotnetPath = $null
                Runtimes   = @()
                Error      = $_.Exception.Message
                Mechanism  = $null
            }
        }
        if ($runtimes.Count -eq 0) {
            return [pscustomobject]@{
                DotnetPath = $null
                Runtimes   = @()
                Error      = 'В системном каталоге x64 не найдено .NET Runtime.'
                Mechanism  = $null
            }
        }
        return [pscustomobject]@{
            DotnetPath = $root
            Runtimes   = $runtimes
            Error      = $null
            Mechanism  = 'system'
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

    function Test-MakuUacCancelled {
        param($Exception)
        $current = $Exception
        $depth = 0
        while ($null -ne $current -and $depth -lt 10) {
            if ($current -is [System.ComponentModel.Win32Exception] -and $current.NativeErrorCode -eq 1223) { return $true }
            if ($current.HResult -eq -2147023673) { return $true }
            $current = $current.InnerException
            $depth++
        }
        return $false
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
    # again, so a reused PID with another executable is ignored.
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
                    try { $Process.WaitForExit() }
                    catch {
                        return [pscustomobject]@{
                            Safe          = $false
                            EverConfirmed = $false
                            Reason        = "Не удалось дождаться завершения процесса после ошибки определения сеанса: $($_.Exception.Message)"
                        }
                    }
                    return [pscustomobject]@{
                        Safe          = $false
                        EverConfirmed = $false
                        Reason        = "Не удалось определить сеанс запущенного процесса: $initialSessionError"
                    }
                }
                if ($initialSession -ne $SessionId) {
                    try { $Process.WaitForExit() }
                    catch {
                        return [pscustomobject]@{
                            Safe          = $false
                            EverConfirmed = $false
                            Reason        = "Не удалось дождаться завершения процесса из другого сеанса: $($_.Exception.Message)"
                        }
                    }
                    return [pscustomobject]@{
                        Safe          = $false
                        EverConfirmed = $false
                        Reason        = "Запущенный процесс находится в другом сеансе Windows: $initialSession."
                    }
                }
                $initialIdentity = Get-MakuProcessIdentity -ProcessId $Process.Id -SessionId $initialSession
                if (-not [string]::IsNullOrWhiteSpace($initialIdentity.Error)) {
                    if ($null -ne (Get-Process -Id $Process.Id -ErrorAction SilentlyContinue)) {
                        try { $Process.WaitForExit() }
                        catch {
                            return [pscustomobject]@{
                                Safe          = $false
                                EverConfirmed = $false
                                Reason        = "Не удалось дождаться завершения процесса после ошибки определения пути: $($_.Exception.Message)"
                            }
                        }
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
            try { $Process.WaitForExit() }
            catch {
                return [pscustomobject]@{
                    Safe          = $false
                    EverConfirmed = $everConfirmed
                    Reason        = "Не удалось дождаться завершения MakuTweaker: $($_.Exception.Message)"
                }
            }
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
    $stagingState = $null
    $supportWarningShown = $false
    $cleanupAllowed = $true

    try {
        try {
            [Net.ServicePointManager]::SecurityProtocol = $originalTls -bor [Net.SecurityProtocolType]::Tls12
        }
        catch {
        }

        Initialize-PsComaStagingNative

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
        if ([int64]$asset.size -le 0 -or [int64]$asset.size -gt $makuMaxArchiveBytes) {
            throw "Размер архива $($asset.name) вне допустимых границ."
        }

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

        Write-MakuNotice 'проверка каталога размещения...'
        $stagingParent = Get-PsComaStagingParent
        $stagingState = New-PsComaStagingDirectory -Parent $stagingParent -Prefix 'ps-coma-makutweaker'
        Write-MakuNotice ("каталог размещения: {0}" -f $stagingState.Path)
        $zipPath = Join-Path $stagingState.Path 'MakuTweaker.zip'

        Write-MakuNotice ("скачивание {0}..." -f $asset.name)
        Save-MakuDownload -Uri $asset.browser_download_url -Path $zipPath
        $actualHash = Get-MakuSha256 $zipPath
        if (-not [string]::Equals($actualHash, $expectedHash, [StringComparison]::OrdinalIgnoreCase)) {
            throw "SHA-256 не совпал: ожидался $expectedHash, получен $actualHash. Архив не будет распакован."
        }
        $downloadLength = (New-Object System.IO.FileInfo -ArgumentList $zipPath).Length
        if ($downloadLength -gt $makuMaxArchiveBytes) {
            throw "Скачанный архив больше допустимого размера: $downloadLength байт."
        }
        Write-MakuNotice 'SHA-256 совпал.'

        $null = Test-PsComaStagingState -State $stagingState
        $extracted = Expand-PsComaStagingArchive -State $stagingState -ArchivePath $zipPath -DestinationName 'app' -MaxEntries $makuMaxEntries -MaxEntryBytes $makuMaxEntryBytes -MaxTotalBytes $makuMaxExtractedBytes -MaxRelativePathLength $makuMaxRelativePathLength
        Write-MakuNotice ("распаковано файлов: {0}, каталогов: {1}." -f $extracted.FileCount, $extracted.DirCount)
        $null = Test-PsComaStagingExtractedSet -State $stagingState -Destination $extracted.Destination -Plan $extracted.Plan

        $extractDir = $extracted.Destination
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
            if ($null -ne $support -and $support.IsEol -and -not $supportWarningShown) {
                $eolText = if ([string]::IsNullOrWhiteSpace($support.EolDate)) { '' } else { " (дата окончания поддержки: $($support.EolDate))" }
                Write-MakuWarning ("внимание: .NET {0}.{1} больше не поддерживается{2}." -f $desktopRequired.Version.Major, $desktopRequired.Version.Minor, $eolText)
                $supportWarningShown = $true
            }
        }

        $manifest = Get-MakuManifestLevel $exePath
        if (-not [string]::IsNullOrWhiteSpace($manifest.Error)) {
            throw "Не удалось определить запрошенный уровень прав MakuTweaker.exe: $($manifest.Error)"
        }
        $elevationState = Get-MakuElevationState
        $elevationDecision = Get-MakuElevationDecision -State $elevationState -ManifestLevel $manifest.Level
        if (-not $elevationDecision.Allowed) {
            throw ("Запуск отменён до старта: повышение прав не доказано как тот же пользователь ({0})." -f $elevationDecision.Reason)
        }
        if ($elevationDecision.RequiresPrompt) {
            Write-MakuNotice 'Windows запросит подтверждение UAC для той же учётной записи.'
        }

        $processName = [IO.Path]::GetFileNameWithoutExtension($exePath)
        $sessionId = $elevationState.SessionId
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

        # Непосредственно перед Shell повторяются проверки распакованного набора,
        # состояния каталога, манифеста и решения UAC по тому же EXE: между
        # распаковкой и запуском ничего не должно измениться.
        $null = Test-PsComaStagingState -State $stagingState
        $null = Test-PsComaStagingExtractedSet -State $stagingState -Destination $extracted.Destination -Plan $extracted.Plan
        $shellManifest = Get-MakuManifestLevel $exePath
        if (-not [string]::IsNullOrWhiteSpace($shellManifest.Error)) {
            throw "Перед запуском не удалось подтвердить уровень прав MakuTweaker.exe: $($shellManifest.Error)"
        }
        if (-not [string]::Equals($shellManifest.Level, $manifest.Level, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Уровень прав MakuTweaker.exe изменился перед запуском: $($shellManifest.Level)"
        }
        $shellElevation = Get-MakuElevationState
        $shellDecision = Get-MakuElevationDecision -State $shellElevation -ManifestLevel $shellManifest.Level
        if (-not $shellDecision.Allowed) {
            throw ("Запуск отменён перед стартом: $($shellDecision.Reason).")
        }
        Write-MakuNotice 'запуск MakuTweaker...'
        $startInfo = [Diagnostics.ProcessStartInfo]::new($exePath)
        $startInfo.UseShellExecute = $true
        $startInfo.WorkingDirectory = $appDir
        $startInfo.Verb = 'open'
        $cleanupAllowed = $false
        $process = $null
        try {
            $process = [Diagnostics.Process]::Start($startInfo)
        }
        catch {
            if (Test-MakuUacCancelled $_.Exception) {
                $cleanupAllowed = $true
                Write-MakuWarning 'запуск отменён в окне UAC.'
                return
            }
            throw "Не удалось запустить MakuTweaker: $($_.Exception.Message)"
        }
        if ($null -eq $process) {
            throw 'Windows не вернул процесс MakuTweaker после запуска.'
        }

        try {
            $waitResult = Wait-MakuTweakerSession -Process $process -ExecutablePath $exePath -ProcessName $processName -SessionId $sessionId -RestartGraceSeconds $makuRestartGraceSeconds
        }
        finally {
            try { $process.Dispose() } catch { }
        }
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
        if ($null -ne $stagingState) {
            if (-not $cleanupAllowed) {
                Write-MakuWarning "каталог оставлен полностью: $($stagingState.Path)"
                Close-PsComaStagingHandle -State $stagingState
            }
            else {
                $cleanup = Remove-PsComaStagingDirectory -State $stagingState
                if (-not $cleanup.Removed) {
                    Close-PsComaStagingHandle -State $stagingState
                    Write-MakuWarning "не удалось удалить каталог ($($cleanup.Reason)). Он оставлен полностью: $($stagingState.Path)"
                }
            }
        }
    }
}