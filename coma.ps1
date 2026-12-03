& {
    $tools = @(
        @{
            Label = 'Предупреждение перенаправления RDP'
            Uri   = 'https://raw.githubusercontent.com/nickkho0201/ps-coma/main/Toggle-RedirectionWarningDialogVersion.ps1'
        }
        @{
            Label = 'Активация Windows и Office (MAS)'
            Uri   = 'https://get.activated.win'
        }
        @{
            Label = 'MakuTweaker (portable)'
            Uri   = 'https://raw.githubusercontent.com/nickkho0201/ps-coma/main/Invoke-MakuTweaker.ps1'
        }
        @{
            Label = 'CrystalDiskInfo (portable)'
            Uri   = 'https://raw.githubusercontent.com/nickkho0201/ps-coma/main/Invoke-CrystalDiskInfo.ps1'
        }
    )

    # Read the current user's accent color without changing any Windows settings.
    function Get-ComaAccentColor {
        $sources = @(
            @{
                Path   = 'Software\Microsoft\Windows\CurrentVersion\Explorer\Accent'
                Name   = 'AccentColorMenu'
                Shifts = @(0, 8, 16)   # ABGR
            }
            @{
                Path   = 'Software\Microsoft\Windows\DWM'
                Name   = 'ColorizationColor'
                Shifts = @(16, 8, 0)   # ARGB
            }
        )
        foreach ($source in $sources) {
            try {
                $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($source.Path)
                if ($null -eq $key) { continue }
                try {
                    $value = $key.GetValue($source.Name, $null)
                }
                finally {
                    $key.Dispose()
                }
                if ($null -eq $value) { continue }
                $shifts = $source.Shifts
                $value = [int64]$value -band 0xFFFFFFFF
                $red = [int](($value -shr $shifts[0]) -band 0xFF)
                $green = [int](($value -shr $shifts[1]) -band 0xFF)
                $blue = [int](($value -shr $shifts[2]) -band 0xFF)
                if ($red -eq 0 -and $green -eq 0 -and $blue -eq 0) { continue }
                return [pscustomobject]@{ Red = $red; Green = $green; Blue = $blue }
            }
            catch {
                # Try the next registry source.
            }
        }
        return $null
    }

    function Get-ComaContrastColor($color) {
        $toLinear = {
            param([int]$component)
            $channel = $component / 255
            if ($channel -le 0.03928) { return $channel / 12.92 }
            return [Math]::Pow(($channel + 0.055) / 1.055, 2.4)
        }
        $luminance = 0.2126 * (& $toLinear $color.Red) +
                     0.7152 * (& $toLinear $color.Green) +
                     0.0722 * (& $toLinear $color.Blue)
        # White text keeps the familiar look on saturated accents, but only
        # while it still meets WCAG AA (4.5:1); otherwise black is used.
        $whiteContrast = 1.05 / ($luminance + 0.05)
        if ($whiteContrast -ge 4.5) {
            return [pscustomobject]@{ Red = 255; Green = 255; Blue = 255; Name = 'White' }
        }
        return [pscustomobject]@{ Red = 0; Green = 0; Blue = 0; Name = 'Black' }
    }

    # Enable 24-bit ANSI colors for this console and remember how to undo it.
    function Enable-ComaVirtualTerminal {
        $state = [pscustomobject]@{
            Enabled      = $false
            Handle       = [IntPtr]::Zero
            OriginalMode = [uint32]0
            ModeChanged  = $false
        }
        try {
            # 24-bit SGR needs Windows 10 1703 or newer.
            if ([Environment]::OSVersion.Version.Major -lt 10 -or
                [Environment]::OSVersion.Version.Build -lt 15063) { return $state }
            if (-not ('PsComa.ConsoleNative' -as [type])) {
                Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace PsComa
{
    public static class ConsoleNative
    {
        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern IntPtr GetStdHandle(int nStdHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
    }
}
'@
            }
            $handle = [PsComa.ConsoleNative]::GetStdHandle(-11)
            if ($handle -eq [IntPtr]::Zero -or $handle -eq [IntPtr](-1)) { return $state }
            [uint32]$mode = 0
            if (-not [PsComa.ConsoleNative]::GetConsoleMode($handle, [ref]$mode)) { return $state }
            $state.Handle = $handle
            $state.OriginalMode = $mode
            if (($mode -band 0x0004) -eq 0) {
                $newMode = [uint32]($mode -bor 0x0004)
                if (-not [PsComa.ConsoleNative]::SetConsoleMode($handle, $newMode)) { return $state }
                $state.ModeChanged = $true
            }
            $state.Enabled = $true
        }
        catch {
            # Leave the console in its original mode and use the red highlight.
        }
        return $state
    }

    function Disable-ComaVirtualTerminal($state) {
        if ($null -eq $state -or -not $state.ModeChanged) { return }
        try {
            $null = [PsComa.ConsoleNative]::SetConsoleMode($state.Handle, $state.OriginalMode)
        }
        catch {
            # The console may already be gone.
        }
    }

    function Reset-ComaColors($useAccentColor, $foreground, $background) {
        if ($useAccentColor) {
            try {
                [Console]::Write(('{0}[0m' -f [char]27))
            }
            catch {
                # The console may already be gone.
            }
        }
        try {
            [Console]::ForegroundColor = $foreground
            [Console]::BackgroundColor = $background
        }
        catch {
            # The console may already be gone.
        }
    }

    function Show-ComaMenu($selection, $width, $accent, $accentText, $useAccent) {
        # Leave the final console column free so no row wraps.
        $indent = ' ' * [Math]::Min(2, $width - 1)
        $textWidth = $width - $indent.Length - 1
        $items = @(for ($i = 0; $i -lt $tools.Count; $i++) {
            '{0:D2}  {1}' -f ($i + 1), $tools[$i].Label
        })
        $longest = ($items | Measure-Object -Property Length -Maximum).Maximum
        $itemWidth = [Math]::Min($textWidth, $longest + 4)
        $padding = ' ' * [Math]::Min(2, [Math]::Floor($itemWidth / 2))
        $labelWidth = $itemWidth - 2 * $padding.Length

        Write-Host
        $heading = 'PS-COMA'
        Write-Host ($indent + $heading.Substring(0, [Math]::Min($heading.Length, $textWidth))) -ForegroundColor White -BackgroundColor Black
        Write-Host
        $reset = '{0}[0m' -f [char]27
        for ($i = 0; $i -lt $items.Count; $i++) {
            $label = $items[$i].Substring(0, [Math]::Min($items[$i].Length, $labelWidth)).PadRight($labelWidth)
            if ($useAccent -and $i -eq $selection) {
                # 24-bit SGR colors keep the exact accent, then reset to defaults.
                $setColors = '{0}[38;2;{1};{2};{3}m{0}[48;2;{4};{5};{6}m' -f `
                    [char]27, $accentText.Red, $accentText.Green, $accentText.Blue,
                    $accent.Red, $accent.Green, $accent.Blue
                [Console]::Write($indent + $setColors + $padding + $label + $padding + $reset + [Environment]::NewLine)
            }
            else {
                $background = if ($i -eq $selection) { 'Red' } else { 'Black' }
                Write-Host $indent -NoNewline
                Write-Host ($padding + $label + $padding) -ForegroundColor White -BackgroundColor $background
            }
        }
        Write-Host
        $controls = '↑/↓ Выбор   Enter Запуск   1–9 По номеру   Esc Выход'
        Write-Host ($indent + $controls.Substring(0, [Math]::Min($controls.Length, $textWidth))) -ForegroundColor DarkGray -BackgroundColor Black
        if ($useAccent) {
            [Console]::Write($reset)
        }
    }

    function Invoke-ComaTool($tool) {
        $loader = @'
$ErrorActionPreference = 'Stop'
try {
    $request = @{ Uri = '__URI__'; UseBasicParsing = $true; TimeoutSec = 30 }
    if ((Get-Command Invoke-RestMethod).Parameters.ContainsKey('OperationTimeoutSeconds')) {
        $request.OperationTimeoutSeconds = 30
    }
    $source = Invoke-RestMethod @request
    if ($source -isnot [string] -or [string]::IsNullOrWhiteSpace($source) -or $source.TrimStart().StartsWith('<')) {
        throw 'Ожидался текст PowerShell-скрипта.'
    }
    & ([scriptblock]::Create($source))
    exit 0
}
catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    if ($LASTEXITCODE) { exit $LASTEXITCODE }
    exit 1
}
'@
        $loader = $loader.Replace('__URI__', $tool.Uri.Replace("'", "''"))
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($loader))
        $executable = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' }
        $startInfo = [Diagnostics.ProcessStartInfo]::new(
            (Join-Path $PSHOME $executable), "-NoProfile -EncodedCommand $encoded")
        # Keep the original process handle and inherit the console streams.
        $startInfo.UseShellExecute = $false
        $process = [Diagnostics.Process]::Start($startInfo)
        try {
            $process.WaitForExit()
            $process.ExitCode
        }
        finally {
            $process.Dispose()
        }
    }

    # ReadKey bypasses the PowerShell host's -NonInteractive check.
    $nonInteractive = $false
    foreach ($argument in [Environment]::GetCommandLineArgs() | Select-Object -Skip 1) {
        if ($argument -match '^[-/](c(?:ommand(?:withargs)?)?|cwa|f(?:ile)?|e(?:c|nc(?:odedcommand)?)?)$' -or
            $argument -eq '-') {
            break
        }
        if ($argument -match '^[-/]noni' -and '-NonInteractive'.StartsWith($argument.Replace('/', '-'), [StringComparison]::OrdinalIgnoreCase)) {
            $nonInteractive = $true
            break
        }
    }
    if ($Host.Name -ne 'ConsoleHost' -or $nonInteractive -or
        [Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
        Write-Host 'PS-COMA: требуется интерактивная консоль PowerShell.'
        return
    }

    try {
        $foreground = [Console]::ForegroundColor
        $background = [Console]::BackgroundColor
        $title = [Console]::Title
        $cursorVisible = [Console]::CursorVisible
        $controlCAsInput = [Console]::TreatControlCAsInput
        # Check that a console input buffer exists without waiting for a key.
        $null = [Console]::KeyAvailable
    }
    catch {
        Write-Host 'PS-COMA: консольный ввод недоступен.'
        return
    }

    $accentColor = Get-ComaAccentColor
    $accentTextColor = if ($null -ne $accentColor) { Get-ComaContrastColor $accentColor } else { $null }
    $virtualTerminal = $null
    $useAccentColor = $false
    $selection = 0
    $menuHeight = $tools.Count + 5
    $menuTop = $null
    $menuWidth = 0
    $waitingForEnter = $false
    try {
        if ($null -ne $accentColor) {
            $virtualTerminal = Enable-ComaVirtualTerminal
        }
        $useAccentColor = $null -ne $accentColor -and $null -ne $virtualTerminal -and $virtualTerminal.Enabled
        while ($true) {
            if (-not $waitingForEnter) {
                if ([Console]::CursorVisible) { [Console]::CursorVisible = $false }
                $width = [Math]::Min([Console]::BufferWidth, [Console]::WindowWidth)
                $top = [Console]::CursorTop
                if ($null -ne $menuTop -and $width -eq $menuWidth -and
                    $top -eq $menuTop + $menuHeight -and [Console]::CursorLeft -eq 0) {
                    [Console]::SetCursorPosition(0, $menuTop)
                }
                elseif ([Console]::CursorLeft -ne 0) {
                    Write-Host
                }
                Show-ComaMenu $selection $width $accentColor $accentTextColor $useAccentColor
                # Derive the frame origin after output in case the console scrolled.
                $menuTop = [Console]::CursorTop - $menuHeight
                if ($menuTop -lt 0) { $menuTop = $null }
                $menuWidth = $width
            }

            try {
                [Console]::TreatControlCAsInput = $true
                $key = [Console]::ReadKey($true)
            }
            finally {
                [Console]::TreatControlCAsInput = $controlCAsInput
            }
            if ($key.Key -eq 'Escape' -or $key.KeyChar -eq [char]3) {
                return
            }
            if ($waitingForEnter) {
                if ($key.Key -eq 'Enter') { $waitingForEnter = $false }
                continue
            }

            if ($key.Key -eq 'UpArrow') {
                $selection = ($selection + $tools.Count - 1) % $tools.Count
                continue
            }
            if ($key.Key -eq 'DownArrow') {
                $selection = ($selection + 1) % $tools.Count
                continue
            }
            if ($key.KeyChar -cmatch '^[1-9]$' -and [int][string]$key.KeyChar -le $tools.Count) {
                $selection = [int][string]$key.KeyChar - 1
            }
            elseif ($key.Key -ne 'Enter') {
                continue
            }

            $menuTop = $null
            Reset-ComaColors $useAccentColor $foreground $background
            [Console]::CursorVisible = $cursorVisible
            Write-Host
            $launchError = $null
            try {
                # The child receives Ctrl+C as a console interrupt, not as a menu key.
                [Console]::TreatControlCAsInput = $false
                $exitCode = Invoke-ComaTool $tools[$selection]
            }
            catch {
                $launchError = $_.Exception.Message
            }
            finally {
                Reset-ComaColors $useAccentColor $foreground $background
                [Console]::Title = $title
                [Console]::CursorVisible = $cursorVisible
                [Console]::TreatControlCAsInput = $controlCAsInput
            }
            if ($launchError) {
                Write-Host "Не удалось запустить инструмент: $launchError" -ForegroundColor Red
            }
            elseif ($exitCode -ne 0) {
                Write-Host "Код завершения: $exitCode" -ForegroundColor Red
            }
            Write-Host 'Enter Меню   Esc Выход'
            $waitingForEnter = $true
        }
    }
    finally {
        Reset-ComaColors $useAccentColor $foreground $background
        [Console]::TreatControlCAsInput = $controlCAsInput
        [Console]::CursorVisible = $cursorVisible
        Disable-ComaVirtualTerminal $virtualTerminal
    }
}
