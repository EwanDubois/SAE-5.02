@echo off
REM Lance create-vms.ps1 en administrateur (creation d'une interface reseau)
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile','-ExecutionPolicy','Bypass','-File','%~dp0create-vms.ps1'"
