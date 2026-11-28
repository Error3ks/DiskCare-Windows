@echo off
setlocal
set "DISKCARE_LAUNCHER=%~f0"
set "DISKCARE_MODE=%~1"
start "" /min "%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -NoProfile -STA -ExecutionPolicy RemoteSigned -Command "$ErrorActionPreference='Stop'; try { $file=[IO.File]::ReadAllText($env:DISKCARE_LAUNCHER,[Text.Encoding]::UTF8); $marker=([string][char]10)+'# DISKCARE SOURCE'+([string][char]13)+([string][char]10); $start=$file.IndexOf($marker,[StringComparison]::Ordinal); if ($start -lt 0) {throw 'DiskCare source is missing.'}; $folder=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'DiskCare'; [void][IO.Directory]::CreateDirectory($folder); $path=Join-Path $folder 'DiskCare.ps1'; [IO.File]::WriteAllText($path,$file.Substring($start+$marker.Length),[Text.UTF8Encoding]::new($true)); if ($env:DISKCARE_MODE -eq '-SelfTest') { & $path -SelfTest } else { & $path } } catch { Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show($_.Exception.Message,'DiskCare'); exit 1 }"
exit /b %errorlevel%
# DISKCARE SOURCE
param([switch]$Auto, [switch]$AutoAll, [switch]$Watch, [switch]$SelfTest, [switch]$EnableStartup)
$ErrorActionPreference = 'Stop'
$local = [Environment]::GetFolderPath('LocalApplicationData')
$tempFolder = Join-Path $local 'Temp'
$log = Join-Path $local 'DiskCare-last.txt'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$taskName = 'DiskCare-' + $identity.User.Value
$startupLink = Join-Path ([Environment]::GetFolderPath('Startup')) 'DiskCare-Auto.lnk'
$uiStartupLink = Join-Path ([Environment]::GetFolderPath('Startup')) 'DiskCare-Window.lnk'
$launchPath = $PSCommandPath

function Enable-WindowStartup {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($uiStartupLink)
    $shortcut.TargetPath = Join-Path $PSHOME 'powershell.exe'
    $shortcut.Arguments = '-WindowStyle Hidden -NoProfile -STA -ExecutionPolicy RemoteSigned -File "' + $launchPath + '"'
    $shortcut.WorkingDirectory = $PSScriptRoot
    $shortcut.WindowStyle = 7
    $shortcut.Save()
}

if ($EnableStartup) {
    Enable-WindowStartup
    return
}

function Get-Files([string]$Root, [datetime]$Deadline = [datetime]::MaxValue) {
    $stack = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $stack.Push([IO.DirectoryInfo]::new($Root))
    while ($stack.Count -and [datetime]::UtcNow -lt $Deadline) {
        $dir = $stack.Pop()
        try {
            $dir.Refresh()
            if (!$dir.Exists -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            foreach ($item in $dir.EnumerateFileSystemInfos()) {
                if ([datetime]::UtcNow -ge $Deadline) { return }
                $attributes = $item.Attributes
                if ($attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                if ($item -is [IO.DirectoryInfo]) { $stack.Push($item) }
                else { $item }
            }
        } catch [UnauthorizedAccessException] {
            continue
        } catch [IO.IOException] {
            continue
        }
    }
}

function Test-PlainDirectory([string]$Path) {
    while ($Path) {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if (!$item -or !$item.PSIsContainer -or ($item.Attributes -band 'ReparsePoint')) { return $false }
        $Path = [IO.Path]::GetDirectoryName($item.FullName)
    }
    $true
}

function Get-CleanupTargets([string]$Base) {
    [pscustomobject]@{ Name = 'Временные файлы Windows'; Path = (Join-Path $Base 'Temp') }
    [pscustomobject]@{ Name = 'Кэш шейдеров Windows'; Path = (Join-Path $Base 'D3DSCache') }
    [pscustomobject]@{ Name = 'Дампы старых сбоев'; Path = (Join-Path $Base 'CrashDumps'); Pattern = '*.dmp' }
    foreach ($browser in @(
        @{ Name = 'Chrome'; Path = 'Google\Chrome\User Data' }
        @{ Name = 'Edge'; Path = 'Microsoft\Edge\User Data' }
    )) {
        $data = Join-Path $Base $browser.Path
        if (!(Test-PlainDirectory $data)) { continue }
        foreach ($profile in Get-ChildItem -LiteralPath $data -Directory -ErrorAction SilentlyContinue) {
            if ($profile.Name -notmatch '^(Default|Profile [0-9]+)$' -or ($profile.Attributes -band 'ReparsePoint')) { continue }
            foreach ($cache in 'Cache\Cache_Data', 'GPUCache', 'Code Cache\js', 'Code Cache\wasm') {
                [pscustomobject]@{ Name = "Кэш $($browser.Name) ($($profile.Name))"; Path = (Join-Path $profile.FullName $cache) }
            }
        }
    }
}

function Test-OldFile($File, [datetime]$Cutoff) {
    $protected = [IO.FileAttributes]'ReparsePoint, ReadOnly, System'
    $File -is [IO.FileInfo] -and !($File.Attributes -band $protected) -and
        $File.CreationTimeUtc -lt $Cutoff -and $File.LastWriteTimeUtc -lt $Cutoff -and
        $File.LastAccessTimeUtc -lt $Cutoff
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { '{0:N2} ГБ' -f ($Bytes / 1GB) }
    elseif ($Bytes -ge 1MB) { '{0:N1} МБ' -f ($Bytes / 1MB) }
    else { '{0:N1} КБ' -f ($Bytes / 1KB) }
}

function Measure-Cleanup([string]$Root, [switch]$Delete, [string]$Pattern = '*') {
    $cutoff = [DateTime]::UtcNow.AddDays(-14)
    $result = [pscustomobject]@{ Count = 0; Bytes = 0L; Skipped = 0 }
    if (!(Test-PlainDirectory $Root)) { return $result }
    Get-Files $Root | ForEach-Object {
        if ($_.Name -like $Pattern -and (Test-OldFile $_ $cutoff)) {
            try {
                $length = $_.Length
                if ($Delete) {
                    if (!(Test-PlainDirectory $_.DirectoryName)) { throw 'Directory changed.' }
                    $current = Get-Item -LiteralPath $_.FullName -Force
                    if (!(Test-OldFile $current $cutoff)) { throw 'File changed.' }
                    $length = $current.Length
                    Remove-Item -LiteralPath $current.FullName -Force
                }
                $result.Count++
                $result.Bytes += $length
            } catch { $result.Skipped++ }
        }
    }
    $result
}

function Invoke-Cleanup([string]$Base, [switch]$Delete, [string]$DriveRoot) {
    foreach ($target in Get-CleanupTargets $Base) {
        if ($DriveRoot -and [IO.Path]::GetPathRoot($target.Path) -ne $DriveRoot) { continue }
        $pattern = if ($target.Pattern) { $target.Pattern } else { '*' }
        $result = Measure-Cleanup $target.Path -Delete:$Delete -Pattern $pattern
        [pscustomobject]@{ Name = $target.Name; Count = $result.Count; Bytes = $result.Bytes; Skipped = $result.Skipped }
    }
}

function Format-CleanupReport($Rows, [switch]$Deleted) {
    if (!$Rows) { 'На этом диске нет известных папок для автоочистки. Проверь «Размеры папок».'; return }
    $total = ($Rows | Measure-Object -Property Bytes -Sum).Sum
    if ($Deleted) {
        $skipped = ($Rows | Measure-Object -Property Skipped -Sum).Sum
        $count = ($Rows | Measure-Object -Property Count -Sum).Sum
        'Удалено файлов: {0}. Размер удалённых файлов: {1}.' -f $count, (Format-Size $total)
        if ($skipped) { 'Пропущено файлов: {0}. Возможные причины: файл занят, доступа нет или файл изменился.' -f $skipped }
    } else {
        'Найдено файлов для очистки: {0} ({1}).' -f (($Rows | Measure-Object -Property Count -Sum).Sum), (Format-Size $total)
    }
    ''
    foreach ($group in $Rows | Group-Object Name) {
        $size = ($group.Group | Measure-Object -Property Bytes -Sum).Sum
        '{0} — {1}' -f $group.Name, (Format-Size $size)
    }
}

if ($SelfTest) {
    $fixture = Join-Path $PSScriptRoot ('test-' + [guid]::NewGuid())
    New-Item -Path $fixture -ItemType Directory | Out-Null
    $old = Join-Path $fixture 'old.tmp'
    $fresh = Join-Path $fixture 'fresh.tmp'
    try {
        [IO.File]::WriteAllText($old, 'old')
        [IO.File]::WriteAllText($fresh, 'fresh')
        $date = [DateTime]::UtcNow.AddDays(-20)
        [IO.File]::SetCreationTimeUtc($old, $date)
        [IO.File]::SetLastWriteTimeUtc($old, $date)
        [IO.File]::SetLastAccessTimeUtc($old, $date)
        $preview = Measure-Cleanup $fixture
        if ($preview.Count -ne 1 -or !(Test-Path -LiteralPath $old)) { throw 'Preview failed.' }
        $result = Measure-Cleanup $fixture -Delete
        if ($result.Count -ne 1 -or $result.Bytes -ne 3 -or (Test-Path -LiteralPath $old) -or !(Test-Path -LiteralPath $fresh)) { throw 'Cleanup failed.' }
        'Self-test passed.'
    } finally {
        foreach ($file in $old, $fresh) {
            if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file }
        }
        [IO.Directory]::Delete($fixture)
    }
    return
}

function Invoke-AutoCleanup([bool]$Expanded) {
    $rows = if ($Expanded) { Invoke-Cleanup $local -Delete } else { Measure-Cleanup $tempFolder -Delete }
    $result = [pscustomobject]@{
        Count = ($rows | Measure-Object -Property Count -Sum).Sum
        Bytes = ($rows | Measure-Object -Property Bytes -Sum).Sum
        Skipped = ($rows | Measure-Object -Property Skipped -Sum).Sum
    }
    '{0:g} — удалено файлов: {1}, размер: {2}, пропущено: {3}' -f (Get-Date), $result.Count, (Format-Size $result.Bytes), $result.Skipped |
        Set-Content -LiteralPath $log -Encoding UTF8
}

if ($Auto -or $AutoAll) {
    Invoke-AutoCleanup ([bool]$AutoAll)
    return
}

if ($Watch) {
    $mutex = [Threading.Mutex]::new($false, ('Local\' + $taskName + '-Watch'))
    $acquired = $false
    try {
        try { $acquired = $mutex.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $acquired = $true }
        if (!$acquired) { return }
        while (Test-Path -LiteralPath $startupLink -PathType Leaf) {
            $now = Get-Date
            $last = Get-Item -LiteralPath $log -ErrorAction SilentlyContinue
            if ($now.Hour -ge 18 -and (!$last -or $last.LastWriteTime.Date -lt $now.Date)) {
                Invoke-AutoCleanup $true
            }
            Start-Sleep -Seconds 30
        }
    } finally {
        if ($acquired) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
    return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$form = [Windows.Forms.Form]::new()
$form.Text = 'DiskCare'
$form.ClientSize = [Drawing.Size]::new(920, 548)
$form.MinimumSize = $form.Size
$form.StartPosition = 'CenterScreen'
$form.Font = [Drawing.Font]::new('Segoe UI', 10)
$form.BackColor = [Drawing.Color]::FromArgb(30,38,48)
$form.ForeColor = [Drawing.Color]::FromArgb(225,237,248)
$sidebar = [Windows.Forms.Panel]::new()
$sidebar.Dock = 'Left'
$sidebar.Width = 232
$sidebar.BackColor = [Drawing.Color]::FromArgb(36,47,60)
$form.Controls.Add($sidebar)

$brand = [Windows.Forms.Label]::new()
$brand.Text = 'DiskCare'
$brand.SetBounds(22, 20, 188, 43)
$brand.Font = [Drawing.Font]::new('Segoe UI', 24, [Drawing.FontStyle]::Bold)
$brand.ForeColor = [Drawing.Color]::White
$sidebar.Controls.Add($brand)

function Add-SidebarLabel([string]$Text, [int]$Y) {
    $label = [Windows.Forms.Label]::new()
    $label.Text = $Text
    $label.SetBounds(22, $Y, 188, 20)
    $label.ForeColor = [Drawing.Color]::FromArgb(185,202,224)
    $sidebar.Controls.Add($label)
}
Add-SidebarLabel 'Диск и очистка' 83
Add-SidebarLabel 'Освободить больше места' 253

$section = [Windows.Forms.Label]::new()
$section.Text = 'Очистка диска'
$section.SetBounds(260, 89, 632, 47)
$section.Font = [Drawing.Font]::new('Segoe UI', 24, [Drawing.FontStyle]::Bold)
$form.Controls.Add($section)

$header = [Windows.Forms.Label]::new()
$header.SetBounds(260, 20, 520, 31)
$header.Font = [Drawing.Font]::new('Segoe UI', 13, [Drawing.FontStyle]::Bold)
$form.Controls.Add($header)
$drivePicker = [Windows.Forms.ComboBox]::new()
$drivePicker.SetBounds(800, 17, 92, 28)
$drivePicker.Anchor = 'Top,Right'
$drivePicker.AccessibleName = 'Выбрать диск'
$drivePicker.DropDownStyle = 'DropDownList'
$drivePicker.FlatStyle = 'Flat'
$drivePicker.BackColor = [Drawing.Color]::FromArgb(42,54,68)
$drivePicker.ForeColor = $form.ForeColor
$volumeNames = @([IO.DriveInfo]::GetDrives() | Where-Object {
    $_.IsReady -and $_.DriveType -in 'Fixed','Removable'
} | ForEach-Object { $_.Name })
$drivePicker.Items.AddRange([object[]]$volumeNames)
$drivePicker.SelectedItem = [IO.Path]::GetPathRoot($tempFolder)
if ($drivePicker.SelectedIndex -lt 0) { $drivePicker.SelectedIndex = 0 }
$form.Controls.Add($drivePicker)
$usage = [Windows.Forms.Panel]::new()
$usage.SetBounds(260, 63, 632, 8)
$usage.Anchor = 'Top,Left,Right'
$usage.BackColor = [Drawing.Color]::FromArgb(57,74,90)
$form.Controls.Add($usage)
$used = [Windows.Forms.Panel]::new()
$used.Dock = 'Left'
$used.BackColor = [Drawing.Color]::FromArgb(94,201,229)
$usage.Controls.Add($used)
$usage.Tag = 0.0
$usage.Add_Resize({ $used.Width = [int]($usage.Width * $usage.Tag) })
$report = [Windows.Forms.TextBox]::new()
$report.SetBounds(260, 151, 632, 300)
$report.BackColor = [Drawing.Color]::FromArgb(42,54,68)
$report.ForeColor = [Drawing.Color]::FromArgb(225,237,248)
$report.BorderStyle = 'FixedSingle'
$report.Font = [Drawing.Font]::new('Segoe UI', 11)
$report.Anchor = 'Top,Bottom,Left,Right'
$report.Multiline = $true
$report.ReadOnly = $true
$report.TabStop = $true
$report.ScrollBars = 'None'
$form.Controls.Add($report)
$report.Lines = @(
    'Оценка покажет, сколько места можно освободить.'
    'Размеры папок покажут, что занимает место в твоём профиле.'
    ''
    'Очистка удаляет старые временные файлы и некоторые кэши Windows, Chrome и Edge.'
    'Файлы должны быть старше 14 дней по датам создания, изменения и доступа.'
    'Отчёт по размерам папок поможет найти крупные личные файлы.'
)

function Add-Button([string]$Label, [int]$Y) {
    $button = [Windows.Forms.Button]::new()
    $button.Text = $Label
    $button.FlatStyle = 'Flat'
    $button.BackColor = [Drawing.Color]::FromArgb(36,47,60)
    $button.ForeColor = [Drawing.Color]::White
    $button.FlatAppearance.BorderSize = 0
    $button.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(51,65,85)
    $button.SetBounds(20, $Y, 192, 44)
    $button.TextAlign = 'MiddleLeft'
    $button.Padding = [Windows.Forms.Padding]::new(10,0,0,0)
    $sidebar.Controls.Add($button)
    $button
}

$scan = Add-Button 'Оценить очистку' 107
$scan.BackColor = [Drawing.Color]::FromArgb(48,76,93)
$scan.ForeColor = [Drawing.Color]::FromArgb(128,221,244)
$scan.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(59,94,114)
$clean = Add-Button 'Очистить' 161
$folders = Add-Button 'Размеры папок' 282
$large = Add-Button 'Крупные старые файлы' 332
$games = Add-Button 'Удаление игр' 382
$startup = Add-Button 'Запуск с Windows' 435
$toggle = Add-Button 'Автоочистка' 484
$toggle.Anchor = 'Bottom,Left'
$status = [Windows.Forms.Label]::new()
$status.SetBounds(272, 482, 602, 48)
$status.Anchor = 'Bottom,Left,Right'
$form.Controls.Add($status)
$statusCard = [Windows.Forms.Panel]::new()
$statusCard.SetBounds(260, 468, 632, 65)
$statusCard.Anchor = 'Bottom,Left,Right'
$statusCard.BackColor = [Drawing.Color]::FromArgb(42,54,68)
$form.Controls.Add($statusCard)
$status.BackColor = $statusCard.BackColor
$status.ForeColor = [Drawing.Color]::FromArgb(146,213,233)
$statusCard.Controls.Add($status)
$status.SetBounds(12, 12, 602, 48)
$status.Anchor = 'Top,Left,Right'

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DiskCareWindow {
    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);
    [DllImport("user32.dll")]
    public static extern IntPtr SendMessage(IntPtr window, uint message, IntPtr wParam, IntPtr lParam);
}
'@
$form.FormBorderStyle = 'None'
$form.ClientSize = [Drawing.Size]::new(920, 586)
$form.MinimumSize = $form.Size
foreach ($control in $form.Controls) {
    if ($control -ne $sidebar) { $control.Top += 38 }
}
foreach ($control in $sidebar.Controls) { $control.Top += 38 }
$report.SetBounds(260, 189, ($form.ClientSize.Width - 288), ($form.ClientSize.Height - 286))
$statusCard.Top = $form.ClientSize.Height - 80
$toggle.Top = $sidebar.ClientSize.Height - 65

$titleBar = [Windows.Forms.Panel]::new()
$titleBar.SetBounds(0, 0, $form.ClientSize.Width, 38)
$titleBar.Anchor = 'Top,Left,Right'
$titleBar.BackColor = [Drawing.Color]::FromArgb(36,47,60)
$form.Controls.Add($titleBar)
$titleBar.BringToFront()

function Add-WindowButton([string]$Text, [string]$Name, [int]$Offset) {
    $button = [Windows.Forms.Button]::new()
    $button.Text = $Text
    $button.AccessibleName = $Name
    $button.SetBounds(($form.ClientSize.Width - $Offset), 0, 46, 38)
    $button.Anchor = 'Top,Right'
    $button.FlatStyle = 'Flat'
    $button.FlatAppearance.BorderSize = 0
    $button.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(58,77,94)
    $button.ForeColor = $form.ForeColor
    $titleBar.Controls.Add($button)
    $button
}
$minimize = Add-WindowButton '−' 'Свернуть' 138
$maximize = Add-WindowButton '□' 'Развернуть или восстановить' 92
$close = Add-WindowButton '×' 'Закрыть' 46
$close.FlatAppearance.MouseOverBackColor = [Drawing.Color]::FromArgb(155,48,55)
$minimize.Add_Click({ $form.WindowState = 'Minimized' })
$toggleMaximize = {
    if ($form.WindowState -eq 'Maximized') { $form.WindowState = 'Normal' }
    else {
        $form.WindowState = 'Maximized'
    }
}
$maximize.Add_Click($toggleMaximize)
$close.Add_Click({ $form.Close() })
$titleBar.Add_DoubleClick($toggleMaximize)
$script:dragOrigin = $null
$titleBar.Add_MouseDown({
    param($sender, $eventArgs)
    if ($eventArgs.Button -eq 'Left') { $script:dragOrigin = $eventArgs.Location }
})
$titleBar.Add_MouseMove({
    param($sender, $eventArgs)
    if ($dragOrigin -and $form.WindowState -eq 'Normal') {
        $cursor = [Windows.Forms.Cursor]::Position
        $form.Location = [Drawing.Point]::new(($cursor.X - $dragOrigin.X), ($cursor.Y - $dragOrigin.Y))
    }
})
$titleBar.Add_MouseUp({ $script:dragOrigin = $null })
$report.Add_MouseWheel({
    param($sender, $eventArgs)
    $lines = [int](-3 * $eventArgs.Delta / 120)
    [void][DiskCareWindow]::SendMessage($report.Handle, 0x00B6, [IntPtr]::Zero, [IntPtr]$lines)
    if ($eventArgs -is [Windows.Forms.HandledMouseEventArgs]) { $eventArgs.Handled = $true }
})

function Update-Status {
    $drive = [IO.DriveInfo]::new([string]$drivePicker.SelectedItem)
    if (!$drive.IsReady) { throw 'Диск недоступен.' }
    $usage.Tag = ($drive.TotalSize - $drive.AvailableFreeSpace) / $drive.TotalSize
    $used.Width = [int]($usage.Width * $usage.Tag)
    $header.Text = 'Диск {0} — свободно {1} из {2}' -f $drive.Name, (Format-Size $drive.AvailableFreeSpace), (Format-Size $drive.TotalSize)
    $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    $expanded = (Test-Path -LiteralPath $startupLink -PathType Leaf) -or ($task -and ($task.Actions.Arguments -match ' -AutoAll$'))
    $startup.Text = if (Test-Path -LiteralPath $uiStartupLink -PathType Leaf) { 'Отключить запуск с Windows' } else { 'Запускать с Windows' }
    $toggle.Text = if ($expanded) { 'Выключить автоочистку' } elseif ($task) { 'Расширить автоочистку' } else { 'Включить автоочистку' }
    $status.Text = if ($task -and !$expanded) { 'По старому расписанию очищается только Temp.' } elseif ($expanded) { 'Автоочистка включена. Ежедневно в 18:00, если ты в системе.' } else { 'Автоочистка выключена.' }
    if (Test-Path -LiteralPath $log -PathType Leaf) {
        $status.Text += [Environment]::NewLine + (Get-Content -LiteralPath $log -TotalCount 1)
    }
}

function Invoke-Ui([scriptblock]$Action) {
    $form.Cursor = [Windows.Forms.Cursors]::WaitCursor
    try { & $Action }
    catch { [void][Windows.Forms.MessageBox]::Show($form, $_.Exception.Message, 'Ошибка') }
    finally { $form.Cursor = [Windows.Forms.Cursors]::Default }
}

$worker = $null
$workerTimer = [Windows.Forms.Timer]::new()
$workerTimer.Interval = 150
$buttons = @($scan, $clean, $folders, $large, $games, $startup, $toggle)

function Start-DiskWork([string]$Title, [string]$Message, [scriptblock]$Action, [switch]$Deleting) {
    $section.Text = $Title
    foreach ($button in $buttons) { $button.Enabled = $false }
    $drivePicker.Enabled = $false
    $report.Text = $Message
    $shell = [PowerShell]::Create()
    try {
        foreach ($name in 'Get-Files', 'Test-PlainDirectory', 'Get-CleanupTargets', 'Test-OldFile', 'Format-Size', 'Measure-Cleanup', 'Invoke-Cleanup', 'Format-CleanupReport') {
            $definition = (Get-Command -Name $name -CommandType Function).Definition
            [void]$shell.AddScript("function $name {$definition}", $false)
        }
        [void]$shell.AddScript($Action.ToString(), $false).AddArgument($local).AddArgument([string]$drivePicker.SelectedItem)
        $script:worker = @{ Shell = $shell; Handle = $shell.BeginInvoke(); Clock = [Diagnostics.Stopwatch]::StartNew(); Message = $Message; Deleting = [bool]$Deleting }
        $workerTimer.Start()
    } catch {
        $shell.Dispose()
        foreach ($button in $buttons) { $button.Enabled = $true }
        $drivePicker.Enabled = $true
        throw
    }
}

$workerTimer.Add_Tick({
    if (!$worker.Handle.IsCompleted) {
        $message = '{0}  ({1} с)' -f $worker.Message, [int][Math]::Floor($worker.Clock.Elapsed.TotalSeconds)
        if ($report.Text -ne $message) { $report.Text = $message }
        return
    }
    $workerTimer.Stop()
    try {
        $report.Lines = @($worker.Shell.EndInvoke($worker.Handle) | ForEach-Object { [string]$_ })
        Update-Status
    } catch {
        $report.Text = 'Ошибка: ' + $_.Exception.Message
    } finally {
        $worker.Shell.Dispose()
        $script:worker = $null
        foreach ($button in $buttons) { $button.Enabled = $true }
        $drivePicker.Enabled = $true
    }
})

$form.Add_FormClosing({
    param($sender, $eventArgs)
    if (!$worker) { return }
    if ($worker.Deleting -and !$worker.Handle.IsCompleted) {
        $eventArgs.Cancel = $true
        return
    }
    $workerTimer.Stop()
    if ($worker.Handle.IsCompleted) {
        $worker.Shell.Dispose()
    } else {
        [void]$worker.Shell.BeginStop($null, $null)
    }
    $script:worker = $null
})

$scan.Add_Click({
    Invoke-Ui {
        Start-DiskWork 'Оценка очистки' 'Ищу старые временные файлы и кэши…' {
            param($base, $driveRoot)
            $ErrorActionPreference = 'Stop'
            Format-CleanupReport @(Invoke-Cleanup $base -DriveRoot $driveRoot)
        }
    }
})
$clean.Add_Click({
    $answer = [Windows.Forms.MessageBox]::Show($form, 'Удалить найденные старые временные файлы, кэши и дампы сбоев?', 'Очистка', 'YesNo', 'Question')
    if ($answer -ne 'Yes') { return }
    Invoke-Ui {
        Start-DiskWork 'Отчёт об очистке' 'Удаляю старые временные файлы и кэши…' {
            param($base, $driveRoot)
            $ErrorActionPreference = 'Stop'
            $before = @(Invoke-Cleanup $base -DriveRoot $driveRoot)
            $deleted = @(Invoke-Cleanup $base -Delete -DriveRoot $driveRoot)
            $after = @(Invoke-Cleanup $base -DriveRoot $driveRoot)
            'До очистки: {0}.' -f (Format-Size (($before | Measure-Object -Property Bytes -Sum).Sum))
            Format-CleanupReport $deleted -Deleted
            ''
            'После повторной проверки осталось: {0}.' -f (Format-Size (($after | Measure-Object -Property Bytes -Sum).Sum))
        } -Deleting
    }
})
$folders.Add_Click({
    Invoke-Ui {
        Start-DiskWork 'Размеры папок' 'Измеряю папки выбранного диска…' {
        param($base, $driveRoot)
        $ErrorActionPreference = 'Stop'
        $homeFolder = $driveRoot
        $rows = foreach ($folder in Get-ChildItem -LiteralPath $homeFolder -Directory -Force) {
            if ($folder.Attributes -band 'ReparsePoint') { continue }
            $stats = Get-Files $folder.FullName | Measure-Object -Property Length -Sum
            [pscustomobject]@{ Name = $folder.Name; Size = [long]$stats.Sum }
        }
        @($homeFolder; 'Размер доступных файлов'; ''; $rows | Sort-Object Size -Descending | ForEach-Object {
            '{0}    {1}' -f (Format-Size $_.Size), $_.Name
        })
        }
    }
})
$large.Add_Click({
    Invoke-Ui {
        Start-DiskWork 'Крупные старые файлы' 'Проверяю доступные папки выбранного диска…' {
            param($base, $driveRoot)
            $ErrorActionPreference = 'Stop'
            $cutoff = [DateTime]::UtcNow.AddDays(-90)
            $deadline = [datetime]::UtcNow.AddSeconds(12)
            $results = Get-Files $driveRoot -Deadline $deadline | Where-Object {
                $_.Length -ge 250MB -and
                    $_.CreationTimeUtc -lt $cutoff -and $_.LastWriteTimeUtc -lt $cutoff
            } | Sort-Object Length -Descending | Select-Object -First 40
            'Файлы от 250 МБ, созданные и изменённые больше 90 дней назад.'
            if ([datetime]::UtcNow -ge $deadline) {
                'Быстрый поиск завершён по лимиту времени. Показаны частичные результаты.'
            }
            'Чтобы открыть папку файла, дважды щёлкни по строке с его путём.'
            ''
            if (!$results) { 'В проверенных папках подходящих файлов нет.' }
            $results | ForEach-Object {
                '{0}  |  {1}' -f (Format-Size $_.Length), $_.FullName
            }
        }
    }
})

$report.Add_DoubleClick({
    Invoke-Ui {
        $index = $report.GetLineFromCharIndex($report.SelectionStart)
        $line = $report.Lines | Select-Object -Skip $index -First 1
        if ($line -match '  \|  ([A-Za-z]:\\.+)$' -and (Test-Path -LiteralPath $Matches[1] -PathType Leaf)) {
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"' + $Matches[1] + '"')
        }
    }
})

$games.Add_Click({
    Invoke-Ui {
        $section.Text = 'Удаление игр'
        $report.Lines = @(
            'Откроется окно Windows «Программы и компоненты».'
            'Отсортируй список по размеру, чтобы найти игры, которые занимают больше всего места.'
            ''
            'Для игр из Steam, Epic Games или другого магазина используй его библиотеку.'
            'Перед удалением проверь, где хранятся сохранения игры.'
        )
        Start-Process -FilePath (Join-Path ([Environment]::SystemDirectory) 'control.exe') -ArgumentList 'appwiz.cpl'
    }
})

$startup.Add_Click({
    Invoke-Ui {
        if (Test-Path -LiteralPath $uiStartupLink -PathType Leaf) {
            Remove-Item -LiteralPath $uiStartupLink
        } else {
            Enable-WindowStartup
        }
        Update-Status
    }
})
$toggle.Add_Click({
    Invoke-Ui {
        $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        $fallbackEnabled = Test-Path -LiteralPath $startupLink -PathType Leaf
        if ($fallbackEnabled -or ($task -and ($task.Actions.Arguments -match ' -AutoAll$'))) {
            if ($fallbackEnabled) { Remove-Item -LiteralPath $startupLink }
            if ($task) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
        } else {
            $arguments = '-NoProfile -WindowStyle Hidden -ExecutionPolicy RemoteSigned -File "' + $launchPath + '" -AutoAll'
            try {
                $action = New-ScheduledTaskAction -Execute (Join-Path $PSHOME 'powershell.exe') -Argument $arguments
                $trigger = New-ScheduledTaskTrigger -Daily -At ([DateTime]::Today.AddHours(18))
                $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
                $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Limited
                Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
            } catch {
                $watchArgs = $arguments -replace ' -AutoAll$', ' -Watch'
                $program = Join-Path $PSHOME 'powershell.exe'
                $shell = New-Object -ComObject WScript.Shell
                $shortcut = $shell.CreateShortcut($startupLink)
                $shortcut.TargetPath = $program
                $shortcut.Arguments = $watchArgs
                $shortcut.WindowStyle = 7
                $shortcut.Save()
                try { Start-Process -FilePath $program -ArgumentList $watchArgs -WindowStyle Hidden }
                catch {
                    Remove-Item -LiteralPath $startupLink -ErrorAction SilentlyContinue
                    throw
                }
            }
        }
        Update-Status
    }
})
Update-Status
$drivePicker.Add_SelectedIndexChanged({ Invoke-Ui { Update-Status; $scan.PerformClick() } })
$form.Add_Shown({ $scan.PerformClick() })
$form.ActiveControl = $scan
[void]$form.ShowDialog()
$workerTimer.Dispose()
$form.Dispose()

