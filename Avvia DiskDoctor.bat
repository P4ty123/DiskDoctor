@echo off
rem Avvia DiskDoctor (chiedera' i permessi di amministratore)
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0DiskDoctor.ps1"
