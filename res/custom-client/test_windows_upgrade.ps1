<#
Checks that a new client installed over an old one keeps the ID, the key pair,
the permanent password and the options of the device.

Installs, changes and leaves behind a client: run it elevated, on a machine
that is thrown away afterwards. It stops if a client of that name is there.

The app name must be that of both clients. Values are never printed, only
whether they are still the same.
#>
param(
    [Parameter(Mandatory)] [string] $AppName,
    [Parameter(Mandatory)] [string] $OldExe,
    [Parameter(Mandatory)] [string] $NewExe,
    # Has to refuse to install over the old client, which came as an EXE.
    [string] $NewMsi = "",
    # Also installs the old client over the new one again.
    [switch] $Rollback,
    # Points the clients to a server that is not there. A server that knows the
    # ID of the test from another device makes the client pick a new one.
    [switch] $Offline
)

$ErrorActionPreference = "Stop"
# Not the ID the client derives from the network card: a client that lost its
# config would come up with that one again.
$testId = "987654321"
$exe = Join-Path $env:ProgramFiles "$AppName\$AppName.exe"
$uninstallKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$AppName"
$serviceConfig = Join-Path $env:SystemRoot "ServiceProfiles\LocalService\AppData\Roaming\$AppName\config"
$userConfig = Join-Path $env:APPDATA $AppName
$script:failed = 0

function Write-Check([bool] $Ok, [string] $Text) {
    if ($Ok) { Write-Host "ok      $Text" } else { Write-Host "FAILED  $Text"; $script:failed++ }
}

function Wait-Until([scriptblock] $Condition, [string] $What, [int] $Seconds = 180) {
    $end = (Get-Date).AddSeconds($Seconds)
    while (-not (& $Condition)) {
        if ((Get-Date) -gt $end) { throw "timed out waiting for $What" }
        Start-Sleep -Seconds 2
    }
}

function Get-InstalledVersion {
    (Get-ItemProperty $uninstallKey -ErrorAction SilentlyContinue).DisplayVersion
}

function Test-Running {
    (Get-Service $AppName -ErrorAction SilentlyContinue).Status -eq "Running"
}

function Install-Client([string] $Path) {
    $version = (Get-Item $Path).VersionInfo.ProductVersion.Trim()
    Write-Host "--- installing $version"
    Start-Process $Path -ArgumentList "--silent-install"
    Wait-Until { (Get-InstalledVersion) -like "$version*" -and (Test-Running) } "version $version to run"
    # The service is created last, but starts the server only after a moment.
    Start-Sleep -Seconds 15
}

function Invoke-Client([string[]] $Arguments) {
    # Piping makes PowerShell wait for a program without a console.
    (& $exe @Arguments | Out-String).Trim()
}

function Get-State {
    # Without the server the client answers from the config of this user.
    Remove-Item $userConfig -Recurse -Force -ErrorAction SilentlyContinue
    $id = Invoke-Client "--get-id"
    $toml = Get-Content (Join-Path $serviceConfig "$AppName.toml") -Raw
    $keys = [regex]::Match($toml, "(?sm)^key_pair\s*=(.*?)(?=^\w+\s*=|^\[[A-Za-z]|\z)").Groups[1].Value
    [pscustomobject]@{
        Id = $id
        Keys = ([regex]::Matches($keys, "\d+") | ForEach-Object Value) -join ","
        Password = [regex]::Match($toml, "(?m)^password\s*=\s*['""](.*)['""]").Groups[1].Value
        Salt = [regex]::Match($toml, "(?m)^salt\s*=\s*['""](.*)['""]").Groups[1].Value
        Option = Invoke-Client "--option", "verification-method"
    }
}

function Compare-State($Before, $After, [string] $Step) {
    Write-Check ($After.Id -eq $Before.Id) "${Step}: same ID"
    Write-Check ($After.Keys -and $After.Keys -eq $Before.Keys) "${Step}: same key pair"
    Write-Check ($After.Password -and $After.Salt -eq $Before.Salt) "${Step}: permanent password is still set"
    Write-Host "        its stored form $(if ($After.Password -ceq $Before.Password) { 'is unchanged' } else { 'was converted' })"
    Write-Check ($After.Option -eq $Before.Option) "${Step}: same options"
}

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw "run this elevated" }
if ((Get-Service $AppName -ErrorAction SilentlyContinue) -or (Test-Path $exe) -or (Test-Path $serviceConfig) -or (Test-Path $userConfig)) {
    throw "$AppName is or was installed on this machine; use one without it"
}

Install-Client $OldExe

# An ID in plain text is taken over and encrypted at the next start.
Stop-Service $AppName
Get-Process $AppName -ErrorAction SilentlyContinue | Stop-Process -Force
$file = Join-Path $serviceConfig "$AppName.toml"
$toml = (Get-Content $file -Raw) -replace "(?m)^(enc_)?id\s*=.*\r?\n", ""
[IO.File]::WriteAllText($file, "id = '$testId'`n$toml")
if ($Offline) {
    $file = Join-Path $serviceConfig "${AppName}2.toml"
    $toml = if (Test-Path $file) { Get-Content $file -Raw } else { "" }
    if ($toml -notmatch "(?m)^\[options\]") { $toml += "`n[options]`n" }
    $toml = $toml -replace "(?m)^\[options\]", "[options]`ncustom-rendezvous-server = '127.0.0.1'"
    [IO.File]::WriteAllText($file, $toml)
}
Start-Service $AppName
Start-Sleep -Seconds 15
$null = Invoke-Client "--password", ([guid]::NewGuid().ToString("N").Substring(0, 16))
$null = Invoke-Client "--option", "verification-method", "use-permanent-password"
Start-Sleep -Seconds 3

$old = Get-State
Write-Check ($old.Id -eq $testId) "old client: has the ID of the test"
Write-Check ([bool]$old.Keys) "old client: has a key pair"
Write-Check ([bool]$old.Password) "old client: has a permanent password"
Write-Check ($old.Option -eq "use-permanent-password") "old client: has the option"
if ($script:failed) {
    if ($old.Id -ne $testId) { Write-Host "        it has $($old.Id.Length) characters" }
    Get-ChildItem (Split-Path $serviceConfig) -Recurse -Filter *.log |
        Select-String "UUID_MISMATCH|id updated|Failed to load|toml" |
        ForEach-Object { Write-Host "        $($_.Line -replace '\d{6,}', '<number>')" }
    throw "the old client is not set up, nothing to compare"
}

if ($NewMsi) {
    Write-Host "--- trying the MSI"
    $version = Get-InstalledVersion
    $process = Start-Process msiexec.exe -ArgumentList "/i", "`"$((Resolve-Path $NewMsi).Path)`"", "/qn", "/norestart" -PassThru -Wait
    Write-Check ($process.ExitCode -eq 1603) "MSI: refuses to install over the EXE (exit code $($process.ExitCode))"
    Write-Check ((Get-InstalledVersion) -like "$version*" -and (Test-Running)) "MSI: the old client still runs"
}

Install-Client $NewExe
Compare-State $old (Get-State) "upgrade"

if ($Rollback) {
    Install-Client $OldExe
    Compare-State $old (Get-State) "rollback"
}

if ($script:failed) { throw "$($script:failed) checks failed" }
Write-Host "all checks passed"
