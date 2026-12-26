Option Explicit
Dim fso, sh, baseDir, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
baseDir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "pythonw.exe """ & baseDir & "\main.py"""
sh.Run cmd, 0, False
