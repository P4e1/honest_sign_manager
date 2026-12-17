@echo off
setlocal EnableExtensions
cd /d "%~dp0.."

echo ============================================
echo   Remove files of the old project (v1.7)
echo ============================================
echo.
echo These files belong to the removed "withdraw codes" feature and to the
echo old "Stock" page. They were left over after copying the merged project
echo over the old one, and they break "flutter analyze".
echo.

set COUNT=0
for %%F in (
  lib\models\vault.dart
  lib\providers\stock_provider.dart
  lib\providers\vault_provider.dart
  lib\screens\stock_screen.dart
  lib\screens\vault_panel.dart
  lib\services\vault_service.dart
  test\card_route_test.dart
  test\report_test.dart
  test\vault_test.dart
  test\vault_withdraw_restore_test.dart
  test\zz_debug_test.dart
  tool\probe_url.dart
) do (
  if exist "%%F" (
    del /f /q "%%F"
    echo deleted: %%F
    set /a COUNT+=1
  )
)

echo.
echo Deleted files: %COUNT%
echo Now run: git add -A ^&^& git commit -m "remove files of the old project"
echo You can delete tool\remove_stale_files.bat afterwards.
echo.
pause
exit /b 0
