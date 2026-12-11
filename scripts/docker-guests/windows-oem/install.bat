@echo off
rem Runs once at the first logon of a dockurr/windows guest (mounted as /oem).
rem Sets up what scripts/windows-vm.sh expects: OpenSSH server, TCP 22, key,
rem no WER dialog, Defender exclusion for C:\blaise-test.
set LOG=C:\blaise-setup.log
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup.ps1" > %LOG% 2>&1
