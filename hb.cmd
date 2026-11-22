@echo off
rem hb -- Windows launcher for the bash implementation.
rem
rem hb is bash all the way through (heredocs, base64, tr/grep/sed). Porting it
rem would mean keeping two copies that drift apart, so this file is only a thin
rem shim: find a bash, hand the arguments over unchanged.
rem
rem Two rules for this file:
rem   1. Nothing machine-specific. No absolute paths, no drive letters, no
rem      assumptions about where a tool was installed. We only assume bash
rem      exists somewhere reachable, then look for it in a fixed order.
rem   2. ASCII only. cmd.exe decodes batch bytes with the OEM codepage, so
rem      UTF-8 text gets split into stray characters and the rest of such a
rem      line is run as a command ("not recognized" noise).
setlocal EnableExtensions

set "HB_SELF=%~dp0"
rem cmd wants backslashes, bash wants forward slashes. Same directory, and
rem this form also keeps working when the path contains spaces.
set "HB_SELF=%HB_SELF:\=/%"
set "HB_SELF=%HB_SELF%hb"

rem Try each candidate, best first, take the first that exists.
rem One flat block on purpose: delayed expansion, subroutines and FOR-loop
rem variables all behave differently across cmd versions, and a launcher is
rem the worst place to find out.

set "HB_FOUND="

rem 1) Explicit override always wins.
if not defined HB_FOUND if defined HB_BASH if exist "%HB_BASH%" set "HB_FOUND=%HB_BASH%"

rem 2) A Git on PATH. Derive both layouts from its root, because portable
rem    installs put bash under usr\bin and not under bin.
set "HB_GIT="
for %%I in (git.exe) do set "HB_GIT=%%~$PATH:I"
if not defined HB_FOUND if defined HB_GIT for %%D in ("%HB_GIT%") do if exist "%%~dpD..\bin\bash.exe" set "HB_FOUND=%%~dpD..\bin\bash.exe"
if not defined HB_FOUND if defined HB_GIT for %%D in ("%HB_GIT%") do if exist "%%~dpD..\usr\bin\bash.exe" set "HB_FOUND=%%~dpD..\usr\bin\bash.exe"

rem 3) Standard installer locations. The per-user one is the default now.
if not defined HB_FOUND if exist "%ProgramFiles%\Git\bin\bash.exe" set "HB_FOUND=%ProgramFiles%\Git\bin\bash.exe"
if not defined HB_FOUND if exist "%ProgramFiles(x86)%\Git\bin\bash.exe" set "HB_FOUND=%ProgramFiles(x86)%\Git\bin\bash.exe"
if not defined HB_FOUND if exist "%LocalAppData%\Programs\Git\bin\bash.exe" set "HB_FOUND=%LocalAppData%\Programs\Git\bin\bash.exe"
if not defined HB_FOUND if exist "%UserProfile%\scoop\apps\git\current\bin\bash.exe" set "HB_FOUND=%UserProfile%\scoop\apps\git\current\bin\bash.exe"
if not defined HB_FOUND if exist "%ProgramData%\chocolatey\bin\bash.exe" set "HB_FOUND=%ProgramData%\chocolatey\bin\bash.exe"

rem 4) Last resort: any bash directly on PATH.
if not defined HB_FOUND for %%I in (bash.exe) do set "HB_FOUND=%%~$PATH:I"

if not defined HB_FOUND (
  >&2 echo [hb] bash not found.
  >&2 echo [hb] hb is a bash script; it needs Git for Windows, which ships one.
  >&2 echo [hb] Install it, or point HB_BASH at an existing bash.exe:
  >&2 echo [hb]   set HB_BASH=C:\path\to\bash.exe
  exit /b 127
)

"%HB_FOUND%" --noprofile --norc "%HB_SELF%" %*
exit /b %ERRORLEVEL%
