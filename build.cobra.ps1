adb devices
.\android\gradlew.bat -p .\pkgs\cobra-api assembleDebug
adb install -r .\build\cobra-api\app\outputs\apk\debug\app-debug.apk