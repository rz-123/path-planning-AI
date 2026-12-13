<#
.SYNOPSIS
    一键启动 AI 旅行规划后端（FastAPI + uvicorn），并确认服务真的可用。
.DESCRIPTION
    默认后台启动，日志写入 backend\logs，启动后轮询 /health 做健康检查。
    -Foreground  前台运行，能看到实时日志（Ctrl+C 停止）。
    -Stop        停止由本脚本启动的后台进程。
.NOTES
    依赖：本机已安装 Python 且已装好 backend 依赖。脚本不会自动安装任何东西。
    若关闭运行脚本的窗口后服务也跟着退出（部分终端会连带结束子进程），
    请改用 -Foreground 在独立窗口前台运行，窗口保持打开即可。
.EXAMPLE
    .\start-backend.ps1
.EXAMPLE
    .\start-backend.ps1 -Foreground
.EXAMPLE
    .\start-backend.ps1 -Stop
#>
[CmdletBinding()]
param(
    [int]$Port = 8080,
    [string]$HostAddr = "127.0.0.1",
    [switch]$Foreground,
    [switch]$Stop
)

# ===== 常量区：集中配置，避免硬编码散落在逻辑里 =====
$BackendDir       = Join-Path $PSScriptRoot "backend"    # 后端代码目录（脚本同级）
$LogDir           = Join-Path $BackendDir "logs"         # 运行日志目录，已在 .gitignore 忽略
$OutLog           = Join-Path $LogDir "server.log"       # 标准输出日志
$ErrLog           = Join-Path $LogDir "server.err.log"   # 标准错误日志（uvicorn 访问日志默认写这里）
$PidFile          = Join-Path $LogDir "server.pid"       # 后台进程 PID，供 -Stop 精确停止
$HealthUrl        = "http://${HostAddr}:${Port}/health"  # 健康检查地址，与 main.py 的路由对应
$HealthTimeoutSec = 20                                   # 启动最多等 20 秒；模型加载慢时可调大
$HealthPollMs     = 500                                  # 健康检查轮询间隔

# 检查 /health 是否 200。连接被拒、超时、非 200 一律视为未就绪，不让脚本抛异常中断
function Test-Health {
    try {
        $resp = Invoke-WebRequest -Uri $HealthUrl -UseBasicParsing -TimeoutSec 3
        return ($resp.StatusCode -eq 200)
    } catch {
        return $false
    }
}

# 查询谁在监听目标端口，用于「已在运行 / 端口被占」判断
function Get-ListenerPid {
    try {
        $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop | Select-Object -First 1
        return $conn.OwningProcess
    } catch {
        return $null
    }
}

# 停止后台进程：优先用 PID 文件，避免误杀同端口上的其他程序
function Stop-Backend {
    $serverPid = $null
    if (Test-Path $PidFile) {
        $serverPid = Get-Content $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $serverPid) {
        $serverPid = Get-ListenerPid
        if ($serverPid) {
            Write-Host "[提示] 未找到 PID 文件，将停止当前监听 $Port 的进程 PID=$serverPid" -ForegroundColor Yellow
        }
    }
    if (-not $serverPid) {
        Write-Host "[停止] 没有发现监听 $Port 的进程，无需停止。" -ForegroundColor Yellow
        return
    }
    try {
        Stop-Process -Id ([int]$serverPid) -Force -ErrorAction Stop
        Remove-Item $PidFile -ErrorAction SilentlyContinue
        Write-Host "[停止] 已停止进程 PID=$serverPid" -ForegroundColor Green
    } catch {
        Write-Host "[停止] 失败：$($_.Exception.Message)" -ForegroundColor Red
        Write-Host "        可手动执行：taskkill /PID $serverPid /F" -ForegroundColor Yellow
    }
}

# 后台启动并等待健康检查通过；任一步失败都给出明确原因和日志位置
function Start-BackendBackground {
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

    $uvicornArgs = @("-m", "uvicorn", "main:app", "--host", $HostAddr, "--port", $Port)
    $proc = Start-Process -FilePath "python" -ArgumentList $uvicornArgs -WorkingDirectory $BackendDir `
        -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog -WindowStyle Hidden -PassThru
    Set-Content -Path $PidFile -Value $proc.Id -Encoding Ascii
    Write-Host "[启动] 后台进程已拉起 PID=$($proc.Id)，等待健康检查..." -ForegroundColor Cyan

    $deadline = (Get-Date).AddSeconds($HealthTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-Health) {
            Write-Host "[成功] 后端就绪：$HealthUrl" -ForegroundColor Green
            Write-Host "       日志：$ErrLog" -ForegroundColor Gray
            Write-Host "       停止：.\start-backend.ps1 -Stop" -ForegroundColor Gray
            return
        }
        if ($proc.HasExited) {
            Write-Host "[失败] 进程已退出（ExitCode=$($proc.ExitCode)），最后 20 行日志：" -ForegroundColor Red
            Get-Content $ErrLog -Tail 20 -ErrorAction SilentlyContinue
            Get-Content $OutLog -Tail 20 -ErrorAction SilentlyContinue
            Remove-Item $PidFile -ErrorAction SilentlyContinue
            exit 1
        }
        Start-Sleep -Milliseconds $HealthPollMs
    }
    Write-Host "[超时] ${HealthTimeoutSec} 秒内健康检查未通过，进程仍在运行 PID=$($proc.Id)" -ForegroundColor Red
    Write-Host "       排查：Get-Content '$ErrLog' -Tail 30" -ForegroundColor Yellow
    exit 1
}

# ===== 主流程 =====
if (-not (Test-Path $BackendDir)) {
    Write-Host "[错误] 找不到后端目录：$BackendDir" -ForegroundColor Red
    exit 1
}

if (-not (Get-Command python -ErrorAction SilentlyContinue)) {
    Write-Host "[错误] 未找到 python 命令，请先安装 Python 并加入 PATH。" -ForegroundColor Red
    exit 1
}

if ($Stop) {
    Stop-Backend
    exit 0
}

$existingPid = Get-ListenerPid
if ($existingPid) {
    if (Test-Health) {
        Write-Host "[跳过] 后端已在运行：$HealthUrl（PID=$existingPid）" -ForegroundColor Yellow
        exit 0
    }
    Write-Host "[错误] 端口 $Port 被 PID=$existingPid 占用，但不是可用的后端服务。" -ForegroundColor Red
    Write-Host "       先执行：.\start-backend.ps1 -Stop   或者换端口：.\start-backend.ps1 -Port 8081" -ForegroundColor Yellow
    exit 1
}

if ($Foreground) {
    Write-Host "[前台] 启动中，按 Ctrl+C 停止。" -ForegroundColor Cyan
    Push-Location $BackendDir
    try {
        python -m uvicorn main:app --host $HostAddr --port $Port
    } finally {
        Pop-Location
    }
    exit 0
}

Start-BackendBackground
