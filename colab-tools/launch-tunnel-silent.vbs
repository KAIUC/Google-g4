Option Explicit
Dim shell, fso, procEnv, vars, i, scriptDir, tunnelPs1, cmd
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
Set procEnv = shell.Environment("PROCESS")

vars = Array("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "WS_PROXY", "WSS_PROXY", "http_proxy", "https_proxy", "all_proxy", "ws_proxy", "wss_proxy", "BUNDLE_HTTP_PROXY", "BUNDLE_HTTPS_PROXY")
For i = 0 To UBound(vars)
    On Error Resume Next
    procEnv.Remove vars(i)
    On Error GoTo 0
Next
procEnv("NO_PROXY") = "*"
procEnv("no_proxy") = "*"
procEnv("COLAB_CLI_REQUEST_TIMEOUT") = "180"

scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
tunnelPs1 = fso.BuildPath(scriptDir, "tunnel-colab-llm.ps1")
cmd = "powershell.exe -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & tunnelPs1 & """"
shell.Run cmd, 0, False
