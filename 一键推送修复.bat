@echo off
cd /d "%~dp0"
echo ================================
echo  Push compile-error fixes
echo ================================
git push origin main
echo.
if %errorlevel%==0 (
  echo SUCCESS: Fixes pushed. Re-run the Actions workflow.
) else (
  echo FAILED: See the error message above.
)
pause
