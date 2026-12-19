@echo off
rem Double-click this file to open the WindowsEssentials browser interface.
rem It starts a local server that only this PC can reach; keep its window open while you use the page.
call "%~dp0WindowsEssentials.bat" -UI
if errorlevel 1 pause
