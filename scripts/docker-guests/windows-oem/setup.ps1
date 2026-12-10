$ErrorActionPreference = 'Continue'
New-Item -ItemType Directory -Force C:\blaise-test | Out-Null
try { Add-MpPreference -ExclusionPath 'C:\blaise-test' } catch { }
try { Set-MpPreference -DisableRealtimeMonitoring $true } catch { }
# No Windows Error Reporting dialog: a crashed test must exit, not hang.
New-Item -Force 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting' | Out-Null
Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting' -Name DontShowUI -Value 1 -Type DWord
Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting' -Name Disabled -Value 1 -Type DWord
Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting' -Name LoggingDisabled -Value 1 -Type DWord
Set-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Windows' -Name ErrorMode -Value 2 -Type DWord
# OpenSSH server: the Windows capability, else the Win32-OpenSSH release zip.
$have = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $have) {
  try { Add-WindowsCapability -Online -Name 'OpenSSH.Server~~~~0.0.1.0' } catch { }
  $have = Get-Service sshd -ErrorAction SilentlyContinue
}
if (-not $have) {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $z = 'C:\OpenSSH-Win64.zip'
  Invoke-WebRequest -UseBasicParsing 'https://github.com/PowerShell/Win32-OpenSSH/releases/download/v9.8.1.0p1-Preview/OpenSSH-Win64.zip' -OutFile $z
  Expand-Archive $z 'C:\Program Files' -Force
  & 'C:\Program Files\OpenSSH-Win64\install-sshd.ps1'
}
Set-Service sshd -StartupType Automatic
New-Item -ItemType Directory -Force C:\ProgramData\ssh | Out-Null
$key = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPmSVFFLmaV2bSChuYbf9afVjRvFsM1uTLQswqVvI3Y8 blaise-windows'
$ak = 'C:\ProgramData\ssh\administrators_authorized_keys'
Set-Content -Path $ak -Value $key -Encoding ascii
icacls $ak /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' | Out-Null
# default shell stays cmd.exe (the scripts send cmd.exe commands)
if (-not (Get-NetFirewallRule -Name 'sshd-in' -ErrorAction SilentlyContinue)) {
  New-NetFirewallRule -Name 'sshd-in' -DisplayName 'OpenSSH' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 | Out-Null
}
Start-Service sshd
'blaise-setup-done' | Out-File C:\blaise-setup.done
