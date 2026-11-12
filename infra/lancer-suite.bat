@echo off
REM Reprise sans elevation : l'interface reseau host-only est deja creee.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0create-vms.ps1"
