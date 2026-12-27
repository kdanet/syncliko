<#
Installs Syncliko on a Windows that nobody works at, tries what a person would do first, takes pictures of the screen and uninstalls it again.
It changes the clipboard and the settings of the machine: only for CI or a virtual machine.
  try-installer.ps1 -Installer Syncliko-x64.exe -Version 0.6.0 -Pictures <folder>
#>
param([Parameter(Mandatory)] $Installer, [Parameter(Mandatory)] $Version, [Parameter(Mandatory)] $Pictures)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
[Console]::OutputEncoding = [Text.Encoding]::UTF8 # what syncliko writes into a pipe
if (-not $env:CI -and -not $env:SYNCLIKO_DESKTOP) { throw 'This changes the clipboard and the settings of this computer. Set SYNCLIKO_DESKTOP=1 if that is fine.' }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing, UIAutomationClient, UIAutomationTypes
New-Item -ItemType Directory -Force $Pictures | Out-Null
$program = "$env:ProgramFiles\Syncliko"
$syncliko = "$program\syncliko.exe"
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$script:failures = 0

function Check($ok, $what) {
    if ($ok) { Write-Host "ok    $what" } else { Write-Host "::error::$what"; $script:failures++ }
}
function Wait-For([scriptblock] $that, $seconds = 20) {
    $end = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $end) { if (& $that) { return $true }; Start-Sleep -Milliseconds 300 }
    return $false
}
function Take-Picture($name) {
    $all = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $image = [System.Drawing.Bitmap]::new($all.Width, $all.Height)
    $canvas = [System.Drawing.Graphics]::FromImage($image)
    $canvas.CopyFromScreen($all.Location, [System.Drawing.Point]::Empty, $all.Size)
    $image.Save("$Pictures\$name.png")
    $canvas.Dispose(); $image.Dispose()
}
# Not Start-Process -Wait: that would also wait for the agent, which the installer starts and which stays.
function Run-Quietly($file, $more) {
    $p = Start-Process $file (@('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART') + $more) -PassThru
    $null = $p.Handle # or there is no exit code
    if ($p.WaitForExit(120000)) { return $p.ExitCode }
    Take-Picture 'stuck'
    return 'still running after two minutes'
}
function Install {
    Get-Process syncliko, SynclikoWindow -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "      runs: $($_.Name) $($_.Id) since $($_.StartTime.ToString('HH:mm:ss.f'))" }
    $code = Run-Quietly $Installer "/LOG=$Pictures\install.log"
    Check ($code -eq 0) "the installer ends well ($code)"
    Move-Item "$Pictures\install.log" "$Pictures\install-$((Get-ChildItem $Pictures -Filter 'install-*.log').Count + 1).log"
}
function Running { @(Get-Process syncliko -ErrorAction SilentlyContinue).Count -gt 0 }
function Rules { (netsh advfirewall firewall show rule name=all verbose | Select-String -SimpleMatch $syncliko | Measure-Object).Count }

# The window

function Open-Window($argument) {
    Get-Process SynclikoWindow -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep 1
    $script:window = if ($argument) { Start-Process "$program\SynclikoWindow.exe" $argument -PassThru } else { Start-Process "$program\SynclikoWindow.exe" -PassThru }
    $opened = Wait-For { $script:window.Refresh(); $script:window.MainWindowHandle -ne 0 } 40
    Start-Sleep 3
    return $opened
}
function Find-Control($name) {
    $by = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $name)
    $all = [System.Windows.Automation.AutomationElement]::FromHandle($script:window.MainWindowHandle).FindAll([System.Windows.Automation.TreeScope]::Descendants, $by)
    return $all | Where-Object { $_.Current.IsControlElement -and -not $_.Current.IsOffscreen } | Select-Object -First 1
}
# What a screen reader would press. So this also shows that the controls have names.
function Press($name) {
    $null = Wait-For { Find-Control $name } 10
    $it = Find-Control $name
    Check ($null -ne $it) "there is '$name' to press"
    if ($it) { $it.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); Start-Sleep 2 }
}

# To the end of the page: only what is on the screen can be pressed.
function Scroll-Down {
    $by = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::IsScrollPatternAvailableProperty, $true)
    foreach ($it in [System.Windows.Automation.AutomationElement]::FromHandle($script:window.MainWindowHandle).FindAll([System.Windows.Automation.TreeScope]::Descendants, $by)) {
        $scroll = $it.GetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern)
        if ($scroll.Current.VerticallyScrollable) { $scroll.SetScrollPercent([System.Windows.Automation.ScrollPattern]::NoScroll, 100) }
    }
    Start-Sleep 1
}

# What the window asks the agent: one line of JSON over its pipe.
function Ask($request) {
    $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', "syncliko-$([Security.Principal.WindowsIdentity]::GetCurrent().User)", [IO.Pipes.PipeDirection]::InOut)
    try {
        $pipe.Connect(5000)
        $utf8 = [Text.UTF8Encoding]::new($false)
        $line = $utf8.GetBytes(($request | ConvertTo-Json -Compress) + "`n")
        $pipe.Write($line, 0, $line.Length); $pipe.Flush()
        return [IO.StreamReader]::new($pipe, $utf8).ReadLine() | ConvertFrom-Json
    } finally { $pipe.Dispose() }
}
function Recent { (Ask @{ do = 'recent' }).clips }

Add-Type -Namespace Try -Name Keys -MemberDefinition @'
[DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint flags, nuint more);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(nint window);
[DllImport("user32.dll")] public static extern nint GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool ShowWindow(nint window, int how);
public static void Down(byte key) { keybd_event(key, 0, 0, 0); }
public static void Up(byte key) { keybd_event(key, 0, 2, 0); }
'@
$win, $alt, $v, $down, $enter = 0x5B, 0x12, 0x56, 0x28, 0x0D
function Tap($key) { [Try.Keys]::Down($key); Start-Sleep -Milliseconds 60; [Try.Keys]::Up($key); Start-Sleep -Milliseconds 150 }

# A second device: the same program with a folder, a key and a pipe of its own.

$other = Join-Path ([IO.Path]::GetTempPath()) 'syncliko-other'
function As-Other([scriptblock] $what) {
    $env:SYNCLIKO_HOME = $other; $env:SYNCLIKO_RECEIVED = "$other-received"
    try { & $what } finally { $env:SYNCLIKO_HOME = $null; $env:SYNCLIKO_RECEIVED = $null }
}
function Start-Other { As-Other { Start-Process $syncliko 'run', '--headless', '--name', 'Notebook' -WindowStyle Hidden } }
# Answers from a file, since this has no keyboard.
function Talk($name, $arguments, $answers) {
    Set-Content "$Pictures\$name.in" $answers
    Start-Process $syncliko $arguments -RedirectStandardInput "$Pictures\$name.in" -RedirectStandardOutput "$Pictures\$name.out" -RedirectStandardError "$Pictures\$name.err" -WindowStyle Hidden -PassThru
}
function Digits($name) { if ((Get-Content "$Pictures\$name.err" -Raw) -match 'same code\?\s+([\d ]+\d)') { $Matches[1] } }

# A machine of CI still asks its first questions over the whole screen.
if ($env:CI) {
    Get-Process WWAHost, UserOOBEBroker, CloudExperienceHost* -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep 3
    [System.Windows.Forms.SendKeys]::SendWait('{ESC}') # the start menu opens after that
    Start-Sleep 1
}

Write-Host "On $((Get-CimInstance Win32_OperatingSystem).Caption) $([Environment]::OSVersion.Version), $env:PROCESSOR_ARCHITECTURE"

Install
Check ((& $syncliko --version) -eq "syncliko $Version") 'the command line starts and knows its version'
Check (Wait-For { Running }) 'the agent runs after the installation'
Check ((Get-ItemProperty $run).Syncliko -like "*syncliko.exe*run") 'it starts with Windows'
Check ((Rules) -eq 2) 'the firewall lets it through'
Check ([Environment]::GetEnvironmentVariable('Path', 'Machine') -like "*$program*") 'its folder is on the PATH'
& $syncliko status; Check ($LASTEXITCODE -eq 0) 'the service answers'
& $syncliko devices; Check ($LASTEXITCODE -eq 0) 'it lists the devices'
# GitHub may refuse: all machines of CI together have few questions free.
& $syncliko updates; Check ($LASTEXITCODE -in 0, 5) 'it looks for updates'
Check ((& $syncliko updates --automatic off --json) -match '"automatic":false') 'which can be switched off'
& $syncliko updates --automatic on

Set-Clipboard 'Привет 👋 from a program'
Check (Wait-For { (& $syncliko paste) -like '*from a program' }) 'a copy in a program reaches the command line'

Check (Open-Window) 'the window opens'
Take-Picture '1-empty'
Start-Process "$program\SynclikoWindow.exe" add
Start-Sleep 3
Take-Picture '2-add'
Check (@(Get-Process SynclikoWindow -ErrorAction SilentlyContinue).Count -eq 1) 'a second start brings the first window forward'
Press 'A phone, or by invite'
Take-Picture '3-code'
Get-Process SynclikoWindow | Stop-Process -Force # which gives up the pairing

# Pairing
New-Item -ItemType Directory -Force "$other-received" | Out-Null
Start-Other
Check (Wait-For { As-Other { & $syncliko status *> $null; $LASTEXITCODE -eq 0 } }) 'a second device runs next to it'
$pair = Talk 'pair' @('pair', '--full') 'y'
$null = Wait-For { (Get-Content "$Pictures\pair.out" -Raw -ErrorAction SilentlyContinue) -match 'syncliko://' }
$invite = (Get-Content "$Pictures\pair.out" -Raw).Trim()
$join = As-Other { Talk 'join' @('join') @($invite, 'y') }
Check ((Wait-For { $pair.HasExited -and $join.HasExited } 30)) 'pairing comes to an end'
Get-Content "$Pictures\pair.err", "$Pictures\join.err" | Write-Host
Check ((Digits 'pair') -and (Digits 'pair') -eq (Digits 'join')) 'both show the same digits'
Check ((Get-Content "$Pictures\pair.err" -Raw) -match 'passwords included') 'a full device is announced as one'
Check (Wait-For { (& $syncliko devices) -match 'Notebook.*connected' }) 'they are connected'

# Between the two
Set-Clipboard 'Привет, Notebook 👋'
Check (Wait-For { (As-Other { & $syncliko paste }) -like 'Привет, Notebook*' }) 'a copy goes to the other device'
As-Other { 'from the other device' | & $syncliko copy }
Check (Wait-For { (Get-Clipboard -Raw) -like 'from the other device*' }) 'a copy from there is on the clipboard here'
$file = "$Pictures\file.bin"
[IO.File]::WriteAllBytes($file, [Security.Cryptography.RandomNumberGenerator]::GetBytes(5MB))
& $syncliko send $file --to Notebook
Check (Wait-For { (Test-Path "$other-received\file.bin") -and (Get-FileHash "$other-received\file.bin").Hash -eq (Get-FileHash $file).Hash }) 'a file arrives whole'
Remove-Item $file

"typed on the command line" | & $syncliko copy
Check (Wait-For { (Get-Clipboard -Raw) -like 'typed on the command line*' }) 'a copy of the command line is on the clipboard here, too'
$folder = New-Item -ItemType Directory -Force "$Pictures\Some folder"
Set-Content "$folder\in it.txt" 'x'
& $syncliko send $folder --to Notebook
Check (Wait-For { Test-Path "$other-received\Some folder.zip" }) 'a folder arrives as a zip'
Remove-Item $folder -Recurse
Check ((Ask @{ do = 'files' }).files.Count -eq 2) 'the list of files remembers both'

# Recent
Set-Clipboard 'пароль' # not marked as one
$null = Wait-For { (Recent)[0].preview -eq 'пароль' }
$recent = Ask @{ do = 'recent' }
$recent | ConvertTo-Json -Depth 4 | Write-Host
Check (-not $recent.alone -and $recent.shortcut -eq 'Win+Alt+V') 'Recent is on'
Check (-not $recent.refused) 'nobody else has Win+Alt+V'
Check (($recent.clips | Where-Object preview -like 'from the other device*').peer -eq 'Notebook') 'it knows where a copy came from'
$old = $recent.clips | Where-Object preview -like 'Привет, Notebook*'
Check ((Ask @{ do = 'pick'; id = $old.id }).is -eq 'ok' -and (Wait-For { (Get-Clipboard -Raw) -like 'Привет, Notebook*' })) 'an old copy comes back to the clipboard'
Check (Wait-For { (As-Other { & $syncliko paste }) -like 'Привет, Notebook*' }) 'and goes to the other device again'
Check ((Recent)[0].id -eq $old.id) 'and to the top'
Check ((Ask @{ do = 'recent'; search = 'КОМАНД' }).clips.Count -eq 0 -and (Ask @{ do = 'recent'; search = 'COMMAND line' }).clips.Count -eq 1) 'the search finds what is there'
$null = Ask @{ do = 'pin'; id = $old.id; on = $true }

# Quick paste into another program: a small editor that writes down what is in it
$typed = "$Pictures\typed.txt"
Set-Content "$Pictures\editor.ps1" @"
Add-Type -AssemblyName System.Windows.Forms
`$form = [System.Windows.Forms.Form]@{ Text = 'Editor'; Width = 700; Height = 400; StartPosition = 'CenterScreen' }
`$box = [System.Windows.Forms.TextBox]@{ Multiline = `$true; Dock = 'Fill' }
`$box.add_TextChanged({ [IO.File]::WriteAllText('$typed', `$box.Text) })
`$form.Controls.Add(`$box)
# Its console is hidden, and Windows hides the first window along with it. So it is shown once more.
`$form.add_Shown({ `$form.Hide(); `$form.Show(); `$form.Activate(); `$box.Focus() })
[void]`$form.ShowDialog()
"@
$editor = Start-Process pwsh '-NoProfile', '-File', "`"$Pictures\editor.ps1`"" -PassThru -WindowStyle Hidden
$null = Wait-For { $editor.Refresh(); $editor.MainWindowHandle -ne 0 }
Start-Sleep 2
(New-Object -ComObject Shell.Application).MinimizeAll() # these machines have windows of their own, which come to the front when it suits them
Start-Sleep 1
function Bring-Editor {
    $editor.Refresh()
    Tap $alt # whoever has just pressed a key may bring a window forward
    $null = [Try.Keys]::ShowWindow($editor.MainWindowHandle, 9)
    $null = [Try.Keys]::SetForegroundWindow($editor.MainWindowHandle)
    Start-Sleep 1
    return [Try.Keys]::GetForegroundWindow() -eq $editor.MainWindowHandle
}
Check (Wait-For { Bring-Editor } 10) 'the editor is in front'
$first, $second = (Recent)[0, 1]
function Typed { if (Test-Path $typed) { [IO.File]::ReadAllText($typed) } }
[Try.Keys]::Down($win); [Try.Keys]::Down($alt); Tap $v; [Try.Keys]::Up($alt); [Try.Keys]::Up($win)
Check (Wait-For { @(Get-Process SynclikoWindow -ErrorAction SilentlyContinue).Count -eq 1 }) 'the shortcut opens the panel'
Start-Sleep 5
Take-Picture '9-quick-paste'
Tap $down
Take-Picture '9-quick-paste-down'
Tap $enter
Check (Wait-For { (Typed) -like "$($second.preview)*" } 8) "Enter pastes the second one into the editor ($(Typed))"
Take-Picture '9-quick-paste-done'
Check (Wait-For { Bring-Editor } 10) 'the editor is in front again'
# Now the program is there already. Like Alt+Tab: hold, press again, let go.
$second = (Recent)[1]
Remove-Item $typed -ErrorAction SilentlyContinue
[Try.Keys]::Down($win); [Try.Keys]::Down($alt); Tap $v; Start-Sleep -Milliseconds 700; Tap $v; Start-Sleep -Milliseconds 500
Take-Picture '9-quick-paste-held'
[Try.Keys]::Up($alt); [Try.Keys]::Up($win)
Check (Wait-For { (Typed) -like "*$($second.preview)*" } 8) "letting go pastes the one it stands at ($(Typed))"
$editor | Stop-Process -Force
Remove-Item "$Pictures\editor.ps1", $typed -ErrorAction SilentlyContinue

# The window with something in it, light and dark, English and Russian
$theme = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
Check (Open-Window) 'the window opens with a device'
Take-Picture '4-devices'
Press 'Recent'
Take-Picture '5-recent'
$null = Open-Window
Press 'Settings'
Take-Picture '5-settings'
Scroll-Down
Press 'Check now'
Check (Wait-For { (Find-Control 'This is the newest version.') -or (Find-Control "GitHub couldn’t be reached.") }) 'looking for updates comes to an end'
Take-Picture '5-settings-checked'
Check $script:window.Responding 'the window answers'
Set-ItemProperty $theme AppsUseLightTheme 0 -Type DWord
$env:SYNCLIKO_LANGUAGE = 'ru'
$null = Open-Window
Take-Picture '6-devices-ru'
Press 'Настройки'
Take-Picture '7-settings-ru'
$null = Open-Window 'clips'
Take-Picture '7-recent-ru'
$null = Open-Window 'add'
Take-Picture '8-add-ru'
$env:SYNCLIKO_LANGUAGE = $null
Set-ItemProperty $theme AppsUseLightTheme 1 -Type DWord
$script:window.Refresh()
Check (-not $script:window.HasExited) 'the window stays open'

# An update over a running Syncliko.
Install
Check (Wait-For { Running }) 'the agent runs after an update'
Check (Wait-For { (& $syncliko devices) -match 'Notebook' }) 'an update keeps the network'
Check ((Recent | Where-Object pinned).id -eq $old.id) 'and what was copied'
Check (@(Get-Process SynclikoWindow -ErrorAction SilentlyContinue).Count -eq 0) 'the installer closes the window, a hidden one, too'
Start-Other # the installer has closed that one, too
Check (Wait-For { (& $syncliko devices) -match 'Notebook.*connected' } 60) 'and the devices find each other again'
As-Other { & $syncliko service stop }
Check (Wait-For { @(Get-Process syncliko -ErrorAction SilentlyContinue).Count -eq 1 }) 'the one without a window stops when told'
Check ((Rules) -eq 2) 'an update leaves no second rule in the firewall'

& $syncliko service stop
Check (Wait-For { -not (Running) }) 'the agent stops when told'
& $syncliko service install
Check (Wait-For { Running }) 'and starts again'

$null = Run-Quietly "$program\unins000.exe" "/LOG=$Pictures\uninstall.log"
Check (Wait-For { -not (Test-Path $syncliko) } 60) 'uninstalling removes the program'
Check (-not (Running)) 'and stops the agent'
Check (-not (Get-ItemProperty $run).Syncliko) 'nothing starts with Windows any more'
Check ((Rules) -eq 0) 'the firewall forgets it'
Check (-not (Test-Path HKCU:\Software\Syncliko)) 'and so does the registry'
Check ([Environment]::GetEnvironmentVariable('Path', 'Machine') -notlike "*$program*") 'the PATH is as before'

# What Windows wrote down about crashes, if there were any.
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error', '.NET Runtime', 'Windows Error Reporting' } -MaxEvents 20 -ErrorAction SilentlyContinue |
    Where-Object Message -Match 'syncliko' | ForEach-Object { Write-Host $_.Message; Check $false 'Windows reports a crash' }
if ($script:failures) { throw "$script:failures checks failed" }
