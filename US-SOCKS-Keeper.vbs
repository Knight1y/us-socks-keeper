Set sh = CreateObject("WScript.Shell")
ps = Replace(WScript.ScriptFullName, ".vbs", ".ps1")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & ps & """", 0, False