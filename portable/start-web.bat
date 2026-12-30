@echo off
cd /d "%~dp0"
python magic_cut.py serve %*
if errorlevel 1 pause
