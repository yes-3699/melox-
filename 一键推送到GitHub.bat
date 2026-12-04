@echo off
cd /d "%~dp0"
echo ================================
echo  Push MeloX to GitHub
echo ================================
git remote remove origin 2>nul
git remote add origin https://github.com/yes-3699/melox-.git
echo.
echo Pushing... If a GitHub sign-in window appears, please log in.
echo.
git push -u origin main
echo.
if %errorlevel%==0 (
  echo SUCCESS: Code pushed. You can now run the Actions workflow.
) else (
  echo FAILED: See the error message above.
)
pause
