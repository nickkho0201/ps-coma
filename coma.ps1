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
    )

    function Show-ComaMenu($selection, $width) {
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
        for ($i = 0; $i -lt $items.Count; $i++) {
            $background = if ($i -eq $selection) { 'Red' } else { 'Black' }
            $label = $items[$i].Substring(0, [Math]::Min($items[$i].Length, $labelWidth)).PadRight($labelWidth)
            Write-Host $indent -NoNewline
            Write-Host ($padding + $label + $padding) -ForegroundColor White -BackgroundColor $background
        }
        Write-Host
        $controls = '↑/↓ Выбор   Enter Запуск   1–9 По номеру   Esc Выход'
        Write-Host ($indent + $controls.Substring(0, [Math]::Min($controls.Length, $textWidth))) -ForegroundColor DarkGray -BackgroundColor Black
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

    $selection = 0
    $menuHeight = $tools.Count + 5
    $menuTop = $null
    $menuWidth = 0
    $waitingForEnter = $false
    try {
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
                Show-ComaMenu $selection $width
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
                [Console]::ForegroundColor = $foreground
                [Console]::BackgroundColor = $background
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
        [Console]::TreatControlCAsInput = $controlCAsInput
        [Console]::CursorVisible = $cursorVisible
    }
}
