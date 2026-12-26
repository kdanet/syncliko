<#
Installs Syncliko on a Windows that nobody works at, tries what a person would do first, takes pictures of the screen and uninstalls it again.
It changes the clipboard and the settings of the machine: only for CI or a virtual machine.
  try-installer.ps1 -Installer Syncliko-x64.exe -Version 0.6.0 -Pictures <folder>
#>
param([Parameter(Mandatory)] $Installer, [Parameter(Mandatory)] $Version, [Parameter(Mandatory)] $Pictures)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (-not $env:CI -and -not $env:SYNCLIKO_DESKTOP) { throw 'This changes the clipboard and the settings of this computer. Set SYNCLIKO_DESKTOP=1 if that is fine.' }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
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
    $code = Run-Quietly $Installer "/LOG=$Pictures\install.log"
    Check ($code -eq 0) "the installer ends well ($code)"
}
function Running { @(Get-Process syncliko -ErrorAction SilentlyContinue).Count -gt 0 }
function Rules { (netsh advfirewall firewall show rule name=all verbose | Select-String -SimpleMatch $syncliko | Measure-Object).Count }

Write-Host "On $((Get-CimInstance Win32_OperatingSystem).Caption) $([Environment]::OSVersion.Version), $env:PROCESSOR_ARCHITECTURE"

Install
Check ((& $syncliko --version) -eq "syncliko $Version") 'the command line starts and knows its version'
Check (Wait-For { Running }) 'the agent runs after the installation'
Check ((Get-ItemProperty $run).Syncliko -like "*syncliko.exe*run") 'it starts with Windows'
Check ((Rules) -eq 2) 'the firewall lets it through'
Check ([Environment]::GetEnvironmentVariable('Path', 'Machine') -like "*$program*") 'its folder is on the PATH'
& $syncliko status; Check ($LASTEXITCODE -eq 0) 'the service answers'
& $syncliko devices; Check ($LASTEXITCODE -eq 0) 'it lists the devices'

# The clipboard, both ways.
'from the command line' | & $syncliko copy
Check (Wait-For { (Get-Clipboard -Raw) -like 'from the command line*' }) 'a copy on the command line is on the clipboard'
Set-Clipboard 'Привет 👋 from a program'
Check (Wait-For { (& $syncliko paste) -like '*from a program' }) 'a copy in a program reaches the command line'

# The window.
$window = Start-Process "$program\SynclikoWindow.exe" -PassThru
Check (Wait-For { $window.Refresh(); $window.MainWindowHandle -ne 0 } 40) 'the window opens'
Start-Sleep 5
Take-Picture 'devices'
Start-Process "$program\SynclikoWindow.exe" add
Start-Sleep 5
Take-Picture 'add'
$window.Refresh()
Check (-not $window.HasExited) 'the window stays open'
Check (@(Get-Process SynclikoWindow -ErrorAction SilentlyContinue).Count -eq 1) 'a second start brings the first window forward'
Check $window.Responding 'the window answers'

# An update over a running Syncliko.
$key = & $syncliko --json devices
Install
Check (Wait-For { Running }) 'the agent runs after an update'
Check ((& $syncliko --json devices) -eq $key) 'an update keeps the network'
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
Check ([Environment]::GetEnvironmentVariable('Path', 'Machine') -notlike "*$program*") 'the PATH is as before'

# What Windows wrote down about crashes, if there were any.
Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Application Error', '.NET Runtime', 'Windows Error Reporting' } -MaxEvents 20 -ErrorAction SilentlyContinue |
    Where-Object Message -Match 'syncliko' | ForEach-Object { Write-Host $_.Message; Check $false 'Windows reports a crash' }
if ($script:failures) { throw "$script:failures checks failed" }
