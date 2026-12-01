# clip-sync 客户端：Windows（PowerShell 5.1+，文字同步，v1）
#
# 原理：本地剪切板变了 -> 推给服务器；服务器有新内容 -> 写回本地剪切板。
# 防回环：只认 hash——本地 hash 与“上次同步的 hash”不同才推，拉到不同
# 的 hash 才写；A 推给 B，B 不会再原样推回来。
#
# 安装（用管理员 PowerShell 跑下面两行，或按 README 来）：
#   1. 把本文件存到 C:\Tools\clip-sync\clip-sync.ps1，改下面 $ServerUrl 和 $Token
#   2. 注册开机自启任务：
#      $a = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-WindowStyle Hidden -ExecutionPolicy Bypass -File C:\Tools\clip-sync\clip-sync.ps1"
#      Register-ScheduledTask -TaskName "ClipSync" -Action $a -Trigger (New-ScheduledTaskTrigger -AtLogOn) -Settings (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit 0)
#   手动跑一次测试：powershell -ExecutionPolicy Bypass -File C:\Tools\clip-sync\clip-sync.ps1

$ServerUrl = "http://8.148.235.80:8899"   # 改成你的服务器地址
$Token     = "__TOKEN__"               # 改成你的 token
$Device    = "windows"

$Headers = @{ Authorization = "Bearer $Token" }
$LastHash = ""

function Get-TextHash([string]$s) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($s)
    $hash = [System.Security.Cryptography.SHA256]::Create().ComputeHash($bytes)
    return -join ($hash | ForEach-Object { $_.ToString("x2") })
}

function Get-ClipText {
    try { $t = Get-Clipboard -Raw -ErrorAction Stop; if ($null -eq $t) { "" } else { $t } }
    catch { "" }  # 剪切板被别的程序锁住时等下一轮
}

$tick = 0
while ($true) {
    # --- 本地变了就推 ---
    $cur = Get-ClipText
    if ($cur -ne "" -and (Get-TextHash $cur) -ne $LastHash) {
        try {
            $body = @{ text = $cur; device = $Device } | ConvertTo-Json
            $r = Invoke-RestMethod -Uri "$ServerUrl/clip" -Method Post -Headers $Headers -Body $body -ContentType "application/json" -TimeoutSec 5
            $LastHash = $r.hash
            Write-Host "$(Get-Date -Format HH:mm:ss) 推了一条（$($cur.Length) 字）"
        } catch { Write-Host "$(Get-Date -Format HH:mm:ss) 推送失败：$($_.Exception.Message)" }
    }

    # --- 每 4 轮（约 2 秒）拉一次服务器 ---
    $tick++
    if ($tick -ge 4) {
        $tick = 0
        try {
            $r = Invoke-RestMethod -Uri "$ServerUrl/clip?since=$LastHash" -Method Get -Headers $Headers -TimeoutSec 5
            if ($null -ne $r -and $r.changed -and $r.text -ne "" -and (Get-TextHash $r.text) -ne $LastHash) {
                Set-Clipboard -Value $r.text
                $LastHash = $r.hash
                Write-Host "$(Get-Date -Format HH:mm:ss) 拉了一条（$($r.text.Length) 字，来自 $($r.device)）"
            }
        } catch {
            # 204（服务器还是空的）或网络抖动：不报错，下一轮再试
            if ($_.Exception.Response -and $_.Exception.Response.StatusCode.value__ -ne 204) {
                Write-Host "$(Get-Date -Format HH:mm:ss) 拉取失败：$($_.Exception.Message)"
            }
        }
    }

    Start-Sleep -Milliseconds 500
}
