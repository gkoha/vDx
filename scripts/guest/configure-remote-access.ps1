#requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$GuestIp = "10.0.2.15",
    [int]$PrefixLength = 24,
    [string]$Gateway = "10.0.2.2",
    [string]$DnsServer = "10.0.2.3"
)

$ErrorActionPreference = "Stop"
$ShareName = "code"
$SharePath = Join-Path $env:USERPROFILE "Desktop\code"
$SshPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHXc79K2B4RX8Ymy2s0PQWrgfiQHsjE1RcYEl/cJpovM vDx Win11 automation"
$AccountName = "$env:COMPUTERNAME\$env:USERNAME"

function Ensure-AllowTcpRule {
    param(
        [string]$Name,
        [string]$DisplayName,
        [int]$Port
    )
    if (-not (Get-NetFirewallRule -Name $Name -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule `
            -Name $Name `
            -DisplayName $DisplayName `
            -Direction Inbound `
            -Action Allow `
            -Protocol TCP `
            -LocalPort $Port `
            -Profile Any | Out-Null
    }
}

if (-not (Test-Path $SharePath)) {
    New-Item -ItemType Directory -Path $SharePath -Force | Out-Null
}

$adapter = Get-NetAdapter |
    Where-Object { $_.Status -eq "Up" -and $_.HardwareInterface } |
    Sort-Object ifIndex |
    Select-Object -First 1
if (-not $adapter) {
    throw "No active hardware network adapter was found."
}

# QEMU user networking reserves 10.0.2.15 for the guest and 10.0.2.2/3
# for the NAT gateway and DNS proxy.
Set-NetIPInterface -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Dhcp Disabled
$defaultRoutes = @(Get-NetRoute `
    -InterfaceIndex $adapter.ifIndex `
    -DestinationPrefix "0.0.0.0/0" `
    -ErrorAction SilentlyContinue)
foreach ($route in $defaultRoutes) {
    Remove-NetRoute -InputObject $route -Confirm:$false -ErrorAction SilentlyContinue
}
$addresses = @(Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
foreach ($address in $addresses) {
    if ($address.IPAddress -notlike "127.*") {
        Remove-NetIPAddress -InputObject $address -Confirm:$false
    }
}

New-NetIPAddress `
    -InterfaceIndex $adapter.ifIndex `
    -IPAddress $GuestIp `
    -PrefixLength $PrefixLength `
    -DefaultGateway $Gateway | Out-Null

if (-not (Get-NetRoute `
    -InterfaceIndex $adapter.ifIndex `
    -DestinationPrefix "0.0.0.0/0" `
    -NextHop $Gateway `
    -ErrorAction SilentlyContinue)) {
    New-NetRoute `
        -InterfaceIndex $adapter.ifIndex `
        -DestinationPrefix "0.0.0.0/0" `
        -NextHop $Gateway | Out-Null
}
Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $DnsServer

$sshCapability = Get-WindowsCapability -Online |
    Where-Object { $_.Name -like "OpenSSH.Server*" } |
    Select-Object -First 1
if (-not $sshCapability) {
    throw "OpenSSH.Server capability is unavailable in this Windows image."
}
if ($sshCapability.State -ne "Installed") {
    Add-WindowsCapability -Online -Name $sshCapability.Name | Out-Host
    $sshCapability = Get-WindowsCapability -Online |
        Where-Object { $_.Name -eq $sshCapability.Name } |
        Select-Object -First 1
    if (-not $sshCapability -or $sshCapability.State -ne "Installed") {
        $state = if ($sshCapability) { $sshCapability.State } else { "unknown" }
        throw "OpenSSH.Server is not fully installed (state: $state). Reboot Windows if requested, then run this script again."
    }
}

$sshUserDir = Join-Path $env:USERPROFILE ".ssh"
New-Item -ItemType Directory -Path $sshUserDir -Force | Out-Null
$authorizedKeys = Join-Path $sshUserDir "authorized_keys"
if (-not (Test-Path $authorizedKeys)) {
    New-Item -ItemType File -Path $authorizedKeys -Force | Out-Null
}
$existingKeys = @(Get-Content $authorizedKeys -ErrorAction SilentlyContinue)
if ($existingKeys -notcontains $SshPublicKey) {
    Add-Content -Path $authorizedKeys -Value $SshPublicKey -Encoding ascii
}

$sshdExe = Join-Path $env:SystemRoot "System32\OpenSSH\sshd.exe"
if (-not (Test-Path $sshdExe)) {
    throw "OpenSSH Server executable is missing: $sshdExe. Install the OpenSSH.Server Windows capability and run this script again."
}

$sshdConfig = Join-Path $env:ProgramData "ssh\sshd_config"
if (-not (Test-Path $sshdConfig)) {
    $sshConfigDir = Split-Path $sshdConfig -Parent
    New-Item -ItemType Directory -Path $sshConfigDir -Force | Out-Null
    $defaultConfig = Join-Path (Split-Path $sshdConfig -Parent) "sshd_config_default"
    if (-not (Test-Path $defaultConfig)) {
        $defaultConfig = Join-Path (Split-Path $sshdExe -Parent) "sshd_config_default"
    }
    if (Test-Path $defaultConfig) {
        Copy-Item -Path $defaultConfig -Destination $sshdConfig -Force
    } else {
        @(
            "Port 22",
            "PubkeyAuthentication yes",
            "PasswordAuthentication yes",
            "Subsystem sftp sftp-server.exe"
        ) | Set-Content -Path $sshdConfig -Encoding ascii
    }
}
if (-not (Test-Path $sshdConfig)) {
    throw "OpenSSH Server is installed but $sshdConfig was not created. Reboot Windows and run this script again."
}
if (Test-Path $sshdConfig) {
    $configLines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in Get-Content $sshdConfig) {
        $configLines.Add([string]$line)
    }
    $firstMatch = $configLines.Count
    for ($index = 0; $index -lt $configLines.Count; $index++) {
        if ($configLines[$index] -match '^\s*Match\s+') {
            $firstMatch = $index
            break
        }
    }
    $hasPubkeySetting = $false
    for ($index = 0; $index -lt $firstMatch; $index++) {
        if ($configLines[$index] -match '^\s*PubkeyAuthentication\s+yes\s*(#.*)?$') {
            $hasPubkeySetting = $true
            break
        }
    }
    if (-not $hasPubkeySetting) {
        $configLines.Insert($firstMatch, "PubkeyAuthentication yes")
    }
    if (($configLines -join "`n") -notmatch '(?im)^\s*AuthorizedKeysFile\s+__PROGRAMDATA__/ssh/administrators_authorized_keys\s*$') {
        $configLines.Add("")
        $configLines.Add("Match Group administrators")
        $configLines.Add("    AuthorizedKeysFile __PROGRAMDATA__/ssh/administrators_authorized_keys")
    }
    Set-Content -Path $sshdConfig -Value $configLines.ToArray() -Encoding ascii
}

$adminAuthorizedKeys = Join-Path $env:ProgramData "ssh\administrators_authorized_keys"
if (-not (Test-Path $adminAuthorizedKeys)) {
    New-Item -ItemType File -Path $adminAuthorizedKeys -Force | Out-Null
}
$adminKeys = @(Get-Content $adminAuthorizedKeys -ErrorAction SilentlyContinue)
if ($adminKeys -notcontains $SshPublicKey) {
    Add-Content -Path $adminAuthorizedKeys -Value $SshPublicKey -Encoding ascii
}
& icacls.exe $adminAuthorizedKeys /inheritance:r /grant '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Could not set permissions on $adminAuthorizedKeys."
}

& (Join-Path (Split-Path $sshdExe -Parent) "ssh-keygen.exe") -A | Out-Host
if ($LASTEXITCODE -ne 0) {
    throw "OpenSSH host key generation failed."
}
& $sshdExe -t -f $sshdConfig
if ($LASTEXITCODE -ne 0) {
    throw "OpenSSH configuration validation failed: $sshdConfig"
}
New-Item -Path "HKLM:\SOFTWARE\OpenSSH" -Force | Out-Null
New-ItemProperty `
    -Path "HKLM:\SOFTWARE\OpenSSH" `
    -Name DefaultShell `
    -PropertyType String `
    -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -Force | Out-Null

Set-Service -Name sshd -StartupType Automatic
Ensure-AllowTcpRule -Name "vDx-OpenSSH-In-TCP" -DisplayName "vDx OpenSSH Server" -Port 22
Restart-Service -Name sshd -Force

$lanmanServer = Get-Service -Name LanmanServer
Set-Service -Name $lanmanServer.Name -StartupType Automatic
Start-Service -Name $lanmanServer.Name
$existingShare = Get-SmbShare -Name $ShareName -ErrorAction SilentlyContinue
if ($existingShare) {
    if ($existingShare.Path -ne $SharePath) {
        throw "SMB share '$ShareName' already points to '$($existingShare.Path)'."
    }
} else {
    New-SmbShare `
        -Name $ShareName `
        -Path $SharePath `
        -ChangeAccess $AccountName `
        -Description "vDx Windows source workspace" | Out-Null
}
Grant-SmbShareAccess `
    -Name $ShareName `
    -AccountName $AccountName `
    -AccessRight Change `
    -Force | Out-Null
Ensure-AllowTcpRule -Name "vDx-SMB-In-TCP" -DisplayName "vDx SMB source share" -Port 445

Write-Host ""
Write-Host "vDx remote access is configured."
Write-Host "Guest IPv4: $GuestIp/$PrefixLength"
Write-Host ("SSH:       {0}:22 (host forwarding uses 127.0.0.1:2222)" -f $GuestIp)
Write-Host ("SMB share: \\{0}\{1} -> {2}" -f $env:COMPUTERNAME, $ShareName, $SharePath)
Write-Host "Keep QEMU user networking enabled."
