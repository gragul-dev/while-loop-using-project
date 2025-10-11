#requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Info($Message) { Write-Host "[INFO] $Message" -ForegroundColor Cyan }
function Write-Success($Message) { Write-Host "[OK]   $Message" -ForegroundColor Green }
function Write-Warn($Message) { Write-Host "[WARN] $Message" -ForegroundColor Yellow }
function Write-Err($Message) { Write-Host "[ERR]  $Message" -ForegroundColor Red }

# Resolve script root
$ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ScriptRoot) { $ScriptRoot = (Get-Location).Path }

$zipPath = Join-Path $ScriptRoot 'insurance_claim_full.zip'

# Heuristic: find project root by presence of requirements.txt and app directory
function Find-ProjectRoot([string]$BaseDir) {
  $candidates = @(
    $BaseDir,
    (Join-Path $BaseDir 'insurance_claim_full')
  )
  # add immediate children as candidates
  $dirs = Get-ChildItem -Path $BaseDir -Directory -ErrorAction SilentlyContinue
  if ($dirs) { $candidates += ($dirs | ForEach-Object { $_.FullName }) }

  foreach ($dir in ($candidates | Select-Object -Unique)) {
    if (-not (Test-Path $dir)) { continue }
    $hasReq = Test-Path (Join-Path $dir 'requirements.txt')
    $hasApp = Test-Path (Join-Path $dir 'app')
    if ($hasReq -and $hasApp) { return $dir }
  }

  # deeper search as a fallback
  $possible = Get-ChildItem -Path $BaseDir -Directory -Recurse -ErrorAction SilentlyContinue |
    Where-Object {
      (Test-Path (Join-Path $_.FullName 'requirements.txt')) -and (Test-Path (Join-Path $_.FullName 'app'))
    } | Select-Object -First 1
  if ($possible) { return $possible.FullName }
  return $null
}

if (-not (Test-Path $zipPath)) {
  Write-Err "Zip not found at $zipPath. Place insurance_claim_full.zip next to this script."
  exit 1
}

# Try to detect an existing project; otherwise extract and detect
$projectDir = Find-ProjectRoot -BaseDir $ScriptRoot
if ($projectDir) {
  Write-Info "Detected existing project at $projectDir"
} else {
  Write-Info "Extracting archive to $ScriptRoot ..."
  Expand-Archive -Path $zipPath -DestinationPath $ScriptRoot -Force
  Write-Success "Archive extracted."
  $projectDir = Find-ProjectRoot -BaseDir $ScriptRoot
  if (-not $projectDir) {
    Write-Err "Could not auto-detect project root after extraction. Ensure the zip contains requirements.txt and app/."
    exit 1
  }
  Write-Info "Detected project root at $projectDir"
}

# Now that projectDir is known, compute derived paths
$venvDir = Join-Path $projectDir '.venv'
$requirementsPath = Join-Path $projectDir 'requirements.txt'
$frontendDir = Join-Path $projectDir 'frontend'
$dataDir = Join-Path $projectDir 'data'
$dotenvPath = Join-Path $projectDir '.env'

# Locate Python
function Get-PythonPath {
  foreach ($candidate in @('py -3','py','python','python3')) {
    $parts = $candidate -split ' '
    $cmd = $parts[0]
    $args = if ($parts.Length -gt 1) { $parts[1..($parts.Length-1)] } else { @() }
    if (Get-Command $cmd -ErrorAction SilentlyContinue) {
      try {
        $out = & $cmd @args -c "import sys; print(sys.executable)" 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) { return $out.Trim() }
      } catch { }
    }
  }
  return $null
}

$python = Get-PythonPath
if (-not $python) {
  Write-Err "Python 3.9+ not found. Install Python from https://www.python.org/downloads/ and re-run."
  exit 1
}
Write-Info "Using Python: $python"

# Create venv
if (-not (Test-Path $venvDir)) {
  Write-Info "Creating virtual environment ..."
  & $python -m venv $venvDir
  Write-Success "Virtual environment created."
} else {
  Write-Info "Virtual environment already exists."
}

# Determine venv python path
$venvPython = Join-Path $venvDir 'Scripts\python.exe'
if (-not (Test-Path $venvPython)) { $venvPython = Join-Path $venvDir 'bin/python' }
if (-not (Test-Path $venvPython)) {
  Write-Err "Could not locate virtual environment Python at $venvPython"
  exit 1
}

# Upgrade pip and install deps
Write-Info "Upgrading pip ..."
& $venvPython -m pip install --upgrade pip

if (-not (Test-Path $requirementsPath)) {
  Write-Err "requirements.txt not found at $requirementsPath"
  exit 1
}
Write-Info "Installing dependencies from requirements.txt ..."
& $venvPython -m pip install -r $requirementsPath
Write-Success "Dependencies installed."

# Ensure data dir
if (-not (Test-Path $dataDir)) { New-Item -ItemType Directory -Path $dataDir | Out-Null }

# Helper to read secrets
function Read-Secret([string]$Prompt) {
  $secure = Read-Host -AsSecureString -Prompt $Prompt
  $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
  try { [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# Create or load .env
if (Test-Path $dotenvPath) {
  Write-Info ".env already exists at $dotenvPath"
  # Load into current process environment to help child processes if dotenv isn't used
  Get-Content $dotenvPath | ForEach-Object {
    if ($_ -match '^[\s#]') { return }
    $kv = $_ -split '=',2
    if ($kv.Length -eq 2) {
      $key = $kv[0].Trim()
      $val = $kv[1]
      $env:$key = $val
    }
  }
} else {
  Write-Info "Configuring credentials for notifications (.env will be created)."
  $twSid   = Read-Host "TWILIO_SID"
  $twToken = Read-Secret "TWILIO_TOKEN"
  $twFrom  = Read-Host "TWILIO_FROM (e.g., whatsapp:+1415XXXXXXX or +1XXXXXXXXXX)"
  $smtpHost = Read-Host "SMTP_HOST (default: smtp.gmail.com)"; if (-not $smtpHost) { $smtpHost = 'smtp.gmail.com' }
  $smtpPort = Read-Host "SMTP_PORT (default: 587)"; if (-not $smtpPort) { $smtpPort = '587' }
  $smtpUser = Read-Host "SMTP_USER (your Gmail address)"
  $smtpPass = Read-Secret "SMTP_PASS (Gmail App Password)"
  $dbPath = 'data/claims_demo.db'

  $envContent = @(
    "TWILIO_SID=$twSid",
    "TWILIO_TOKEN=$twToken",
    "TWILIO_FROM=$twFrom",
    "SMTP_HOST=$smtpHost",
    "SMTP_PORT=$smtpPort",
    "SMTP_USER=$smtpUser",
    "SMTP_PASS=$smtpPass",
    "DB_PATH=$dbPath"
  ) -join "`r`n"

  Set-Content -Path $dotenvPath -Value $envContent -Encoding UTF8
  Write-Success ".env written to $dotenvPath"

  # Export to current session so children inherit
  foreach ($line in $envContent -split "`r`n") {
    $kv = $line -split '=',2
    if ($kv.Length -eq 2) { $env:$($kv[0]) = $kv[1] }
  }
}

# Launch backend
Write-Info "Starting backend (FastAPI) at http://127.0.0.1:8000 ..."
$backendArgs = @('-m','uvicorn','app.main:app','--host','127.0.0.1','--port','8000','--reload')
$backend = Start-Process -FilePath $venvPython -ArgumentList $backendArgs -WorkingDirectory $projectDir -PassThru
Write-Success "Backend started. PID: $($backend.Id)"

# Launch frontend
if (Test-Path $frontendDir) {
  Write-Info "Starting frontend at http://127.0.0.1:8080 ..."
  $frontendArgs = @('-m','http.server','8080')
  $frontend = Start-Process -FilePath $venvPython -ArgumentList $frontendArgs -WorkingDirectory $frontendDir -PassThru
  Write-Success "Frontend started. PID: $($frontend.Id)"
} else {
  Write-Warn "Frontend directory not found at $frontendDir. Skipping frontend server."
}

Start-Sleep -Seconds 2
try { Start-Process 'http://127.0.0.1:8080' } catch { }

Write-Host ""; Write-Success "All set!"
Write-Info "Visit http://127.0.0.1:8080 for the UI"
Write-Info "Backend API at http://127.0.0.1:8000"
Write-Info "Use Stop-Process -Id <PID> to stop servers, or close their windows."