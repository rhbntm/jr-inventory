<#
  J&R Inventory - run the production stack on a Windows PC.
  Start it through jr.cmd in the project folder, for example:  .\jr setup
  Works in Windows PowerShell 5.1 (built into Windows), no install needed.
#>
param(
    [Parameter(Position = 0)]
    [string]$Command = "help",

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Rest = @()
)

$ErrorActionPreference = "Stop"
$StartDir = (Get-Location).Path
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

$EnvFile = Join-Path $Root ".env"
$BackupDir = Join-Path $Root "backups"
$BackupLog = Join-Path $BackupDir "backup.log"
$TaskName = "JR Inventory daily backup"
$KeepBackups = 30

# ---------------------------------------------------------------- output

function Say([string]$Text) { Write-Host $Text }
function Step([string]$Text) { Write-Host ""; Write-Host "==> $Text" -ForegroundColor Cyan }
function Ok([string]$Text) { Write-Host "    $Text" -ForegroundColor Green }
function Warn([string]$Text) { Write-Host "    $Text" -ForegroundColor Yellow }
function Fail([string]$Text) { throw $Text }

function Ask-YesNo([string]$Question, [bool]$Default = $true) {
    $hint = if ($Default) { "[Y/n]" } else { "[y/N]" }
    $answer = Read-Host "$Question $hint"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return $answer.Trim().ToLower().StartsWith("y")
}

# ---------------------------------------------------------------- native commands
# Windows PowerShell turns a native program's stderr into errors, and docker writes
# normal progress to stderr. These helpers relax that and check the exit code instead.

function Invoke-Live {
    param([string]$Exe, [string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { & $Exe @Arguments } finally { $ErrorActionPreference = $prev }
    if ($LASTEXITCODE -ne 0) { Fail "'$Exe $($Arguments -join ' ')' failed (exit code $LASTEXITCODE)." }
}

function Invoke-Capture {
    param([string]$Exe, [string[]]$Arguments, [switch]$AllowFail)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try { $out = & $Exe @Arguments 2>&1 | ForEach-Object { $_.ToString() } } finally { $ErrorActionPreference = $prev }
    $code = $LASTEXITCODE
    $text = ($out -join "`n").Trim()
    if ($code -ne 0 -and -not $AllowFail) { Fail "'$Exe $($Arguments -join ' ')' failed (exit code $code):`n$text" }
    return [pscustomobject]@{ Code = $code; Text = $text }
}

function Compose([string[]]$Arguments) { Invoke-Live "docker" (@("compose") + $Arguments) }
function Compose-Capture([string[]]$Arguments, [switch]$AllowFail) {
    Invoke-Capture "docker" (@("compose") + $Arguments) -AllowFail:$AllowFail
}

# ---------------------------------------------------------------- .env

function Read-EnvFile {
    $values = @{}
    if (Test-Path $EnvFile) {
        foreach ($line in [IO.File]::ReadAllLines($EnvFile)) {
            if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$') {
                $values[$Matches[1]] = $Matches[2].Trim().Trim('"').Trim("'")
            }
        }
    }
    return $values
}

function Set-EnvValue([string]$Key, [string]$Value) {
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path $EnvFile) { $lines.AddRange([string[]][IO.File]::ReadAllLines($EnvFile)) }
    $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*$([regex]::Escape($Key))\s*=") { $lines[$i] = "$Key=$Value"; $found = $true }
    }
    if (-not $found) { $lines.Add("$Key=$Value") }
    [IO.File]::WriteAllLines($EnvFile, $lines, (New-Object System.Text.UTF8Encoding $false))
}

function New-Secret([int]$Bytes, [switch]$Hex) {
    $buffer = New-Object byte[] $Bytes
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($buffer)
    if ($Hex) { return (($buffer | ForEach-Object { $_.ToString("x2") }) -join "") }
    return [Convert]::ToBase64String($buffer)
}

function Read-Secret([string]$Prompt) {
    $secure = Read-Host $Prompt -AsSecureString
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}

function Initialize-EnvFile {
    Step "Settings file (.env)"
    $envValues = Read-EnvFile
    if ($envValues.Count -gt 0) {
        Say "    Using the existing .env. Only missing values will be asked for."
    }

    $defaults = [ordered]@{
        POSTGRES_USER     = "postgres"     # backups are dumped as this user; keep it "postgres"
        POSTGRES_DB       = "jr_inventory"
        POSTGRES_PASSWORD = (New-Secret 24 -Hex)
        NEXTAUTH_SECRET   = (New-Secret 32)
    }
    foreach ($key in $defaults.Keys) {
        if (-not $envValues[$key]) { Set-EnvValue $key $defaults[$key]; Ok "Generated $key" }
    }

    if (-not $envValues["TS_HOSTNAME"]) {
        $name = Read-Host "    Name for this server on Tailscale (becomes the web address) [jr-inventory]"
        if ([string]::IsNullOrWhiteSpace($name)) { $name = "jr-inventory" }
        Set-EnvValue "TS_HOSTNAME" $name.Trim().ToLower()
    }
    if (-not $envValues["TS_AUTHKEY"]) {
        Say "    Create a Tailscale auth key at https://login.tailscale.com/admin/settings/keys"
        $key = Read-Secret "    Paste the Tailscale auth key (input is hidden)"
        if ([string]::IsNullOrWhiteSpace($key)) { Fail "A Tailscale auth key is required for the first start." }
        Set-EnvValue "TS_AUTHKEY" $key.Trim()
    }
    foreach ($key in @("GOOGLE_CLIENT_ID", "GOOGLE_CLIENT_SECRET", "NEXTAUTH_URL", "BACKUP_REMOTE")) {
        if (-not $envValues.ContainsKey($key)) { Set-EnvValue $key "" }
    }
    if (-not $envValues["GOOGLE_CLIENT_ID"]) {
        Warn "Google sign-in is off until GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET are set in .env (email/password sign-in works without them)."
    }
    Ok ".env is ready"
}

# ---------------------------------------------------------------- checks

function Assert-Docker {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Fail "Docker is not installed. Install Docker Desktop (see README > Prerequisites), restart, then run this again."
    }
    if ((Invoke-Capture "docker" @("info", "--format", "{{.ServerVersion}}") -AllowFail).Code -eq 0) { return }

    $desktop = Join-Path $env:ProgramFiles "Docker\Docker\Docker Desktop.exe"
    if (-not (Test-Path $desktop)) { Fail "Docker is installed but not running. Start Docker Desktop and try again." }
    Say "    Starting Docker Desktop..."
    Start-Process $desktop
    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Seconds 3
        if ((Invoke-Capture "docker" @("info", "--format", "{{.ServerVersion}}") -AllowFail).Code -eq 0) { return }
    }
    Fail "Docker Desktop did not start within 3 minutes. Open it, wait until it says 'Engine running', then try again."
}

function Assert-Setup {
    if (-not (Test-Path $EnvFile)) { Fail "Not set up yet. Run:  .\jr setup" }
}

function Get-ContainerId([string]$Service) {
    return (Compose-Capture @("ps", "-q", $Service) -AllowFail).Text
}

function Wait-DbReady {
    for ($i = 0; $i -lt 40; $i++) {
        $r = Compose-Capture @("exec", "-T", "db", "sh", "-c", 'pg_isready -U $POSTGRES_USER -d $POSTGRES_DB') -AllowFail
        if ($r.Code -eq 0) { return }
        Start-Sleep -Seconds 3
    }
    Fail "The database did not become ready. See:  .\jr logs db"
}

function Get-TailscaleStatus {
    $r = Compose-Capture @("exec", "-T", "tailscale", "tailscale", "status", "--json") -AllowFail
    if ($r.Code -ne 0 -or -not $r.Text.StartsWith("{")) { return $null }
    try { return ($r.Text | ConvertFrom-Json) } catch { return $null }
}

function Show-Running {
    $url = Get-PublicUrl
    if ($url) { Ok "Running: $url" }
    else { Warn "The app is running, but Tailscale is not online yet, so there is no public address. See:  .\jr logs tailscale" }
}

function Get-PublicUrl {
    $status = Get-TailscaleStatus
    if ($status -and $status.BackendState -eq "Running" -and $status.Self.DNSName) {
        return "https://" + $status.Self.DNSName.TrimEnd(".")
    }
    return $null
}

function Wait-Tailscale {
    for ($i = 0; $i -lt 40; $i++) {
        $url = Get-PublicUrl
        if ($url) { return $url }
        Start-Sleep -Seconds 3
    }
    Warn "Tailscale did not log in. Its log says:"
    Invoke-Live "docker" @("compose", "logs", "--tail", "25", "tailscale")
    Fail ("Usually the auth key was wrong, expired or already used. Put a new one in .env as TS_AUTHKEY, " +
        "then run:  .\jr reset-tailscale")
}

function Wait-AppHealthy {
    $id = Get-ContainerId "app"
    if (-not $id) { Fail "The app container is not running. See:  .\jr logs app" }
    for ($i = 0; $i -lt 60; $i++) {
        $health = (Invoke-Capture "docker" @("inspect", "--format", "{{.State.Health.Status}}", $id) -AllowFail).Text
        if ($health -eq "healthy") { return }
        if ($health -eq "unhealthy") { break }
        Start-Sleep -Seconds 5
    }
    Warn "The app did not report healthy. Last log lines:"
    Invoke-Live "docker" @("compose", "logs", "--tail", "40", "app")
    Fail "The app is not healthy. See the log above, or run:  .\jr logs app"
}

function Get-UserCount {
    $r = Compose-Capture @("exec", "-T", "db", "sh", "-c", 'psql -U $POSTGRES_USER -d $POSTGRES_DB -tAc ''select count(*) from users''') -AllowFail
    $n = 0
    if ($r.Code -eq 0 -and [int]::TryParse($r.Text, [ref]$n)) { return $n }
    return -1
}

# ---------------------------------------------------------------- backup / restore

function Write-BackupLog([string]$Text) {
    if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir | Out-Null }
    Add-Content -Path $BackupLog -Value ("{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Text)
}

function Invoke-Backup {
    if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir | Out-Null }
    $file = "jr_inventory_{0}.sql.gz" -f (Get-Date -Format "yyyy-MM-dd_HH-mm-ss")
    $target = Join-Path $BackupDir $file

    # Dump and compress inside the container, then copy the file out. Piping the dump
    # through PowerShell would re-encode it and corrupt non-English text.
    Compose-Capture @("exec", "-T", "db", "sh", "-c",
        'set -o pipefail; pg_dump -U $POSTGRES_USER $POSTGRES_DB | gzip > /tmp/jr-backup.sql.gz') | Out-Null
    $size = (Compose-Capture @("exec", "-T", "db", "sh", "-c", 'gunzip -c /tmp/jr-backup.sql.gz | wc -c')).Text
    if ([int64]$size -lt 1000) { Fail "Backup failed: the dump was only $size bytes." }
    Compose-Capture @("cp", "db:/tmp/jr-backup.sql.gz", $target) | Out-Null
    Compose-Capture @("exec", "-T", "db", "rm", "-f", "/tmp/jr-backup.sql.gz") -AllowFail | Out-Null

    # Keep the newest $KeepBackups dumps on this PC.
    Get-ChildItem $BackupDir -Filter "jr_inventory_*.sql.gz" | Sort-Object Name -Descending |
        Select-Object -Skip $KeepBackups | Remove-Item -Force

    $kb = [math]::Round((Get-Item $target).Length / 1KB, 1)
    Write-BackupLog "OK   $file ($kb KB)"
    Ok "Saved backups\$file ($kb KB)"

    $remote = (Read-EnvFile)["BACKUP_REMOTE"]
    if ($remote) {
        if (-not (Get-Command rclone -ErrorAction SilentlyContinue)) {
            Write-BackupLog "FAIL off-site copy: rclone is not installed"
            Fail "Saved locally, but the off-site copy failed: rclone is not installed."
        }
        $r = Invoke-Capture "rclone" @("copy", $BackupDir, $remote, "--include", "jr_inventory_*.sql.gz") -AllowFail
        if ($r.Code -ne 0) {
            Write-BackupLog "FAIL off-site copy to ${remote}: $($r.Text)"
            Fail "Saved locally, but the off-site copy to $remote failed:`n$($r.Text)"
        }
        Write-BackupLog "OK   copied to $remote"
        Ok "Copied to $remote"
    }
    else {
        Warn "No off-site copy: BACKUP_REMOTE is empty in .env, so this backup exists only on this PC."
    }
}

function Invoke-Restore([string]$File, [switch]$SkipConfirm) {
    if (-not $File) { Fail "Usage:  .\jr restore <path to jr_inventory_....sql.gz>" }
    # Relative paths are relative to where the command was run, not the project folder.
    if (-not [IO.Path]::IsPathRooted($File)) { $File = Join-Path $StartDir $File }
    $path = (Resolve-Path $File -ErrorAction SilentlyContinue)
    if (-not $path) { Fail "File not found: $File" }
    $path = $path.Path
    if ($path -notmatch '\.sql\.gz$') { Fail "Expected a .sql.gz backup file." }

    if (-not $SkipConfirm) {
        Warn "This REPLACES all data in the app's database with: $(Split-Path -Leaf $path)"
        Warn "A backup of the current data is taken first."
        $answer = Read-Host "    Type RESTORE to continue"
        if ($answer -cne "RESTORE") { Say "    Cancelled."; return $false }
        Step "Backing up the current data first"
        Invoke-Backup
    }

    Step "Restoring $(Split-Path -Leaf $path)"
    Compose-Capture @("stop", "app") -AllowFail | Out-Null
    Compose-Capture @("cp", $path, "db:/tmp/jr-restore.sql.gz") | Out-Null
    $script = 'set -o pipefail; dropdb -U $POSTGRES_USER --if-exists --force $POSTGRES_DB && ' +
        'createdb -U $POSTGRES_USER $POSTGRES_DB && ' +
        'gunzip -c /tmp/jr-restore.sql.gz | psql -v ON_ERROR_STOP=1 -q -U $POSTGRES_USER -d $POSTGRES_DB > /dev/null'
    $r = Compose-Capture @("exec", "-T", "db", "sh", "-c", $script) -AllowFail
    Compose-Capture @("exec", "-T", "db", "rm", "-f", "/tmp/jr-restore.sql.gz") -AllowFail | Out-Null
    if ($r.Code -ne 0) { Fail "Restore failed:`n$($r.Text)" }
    Ok "Restored. $(Get-UserCount) user(s) in the restored data."
    return $true
}

# ---------------------------------------------------------------- Windows settings

function Set-NoSleep {
    Step "Power settings"
    Say "    A server must not sleep. When plugged in, this PC will never sleep or hibernate,"
    Say "    and closing the lid will do nothing. On battery nothing changes."
    if (-not (Ask-YesNo "    Apply these power settings?")) { Warn "Skipped. Make sure this PC never sleeps."; return }
    powercfg /change standby-timeout-ac 0 | Out-Null
    powercfg /change hibernate-timeout-ac 0 | Out-Null
    powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS LIDACTION 0 | Out-Null
    powercfg /setactive SCHEME_CURRENT | Out-Null
    Ok "Done"
}

function Test-DockerAutostart {
    foreach ($name in @("settings-store.json", "settings.json")) {
        $file = Join-Path $env:APPDATA "Docker\$name"
        if (Test-Path $file) {
            try {
                $s = Get-Content $file -Raw | ConvertFrom-Json
                if ($s.PSObject.Properties.Name -contains "AutoStart" -and -not $s.AutoStart) {
                    Warn "Docker Desktop does not start when you sign in, so the app stays off after a restart."
                    Warn "Fix: Docker Desktop > Settings > General > tick 'Start Docker Desktop when you sign in'."
                }
            } catch { }
            return
        }
    }
}

function Register-BackupTask {
    Step "Daily backup"
    $ps = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    $arg = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" backup"
    $action = New-ScheduledTaskAction -Execute $ps -Argument $arg -WorkingDirectory $Root
    $trigger = New-ScheduledTaskTrigger -Daily -At "3:00AM"
    # If the PC was off at 3 AM, run as soon as it is back on.
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30) `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
        -Description "Backs up the J&R Inventory database to $BackupDir" -Force | Out-Null
    Ok "Scheduled every day at 3:00 AM (or at the next start-up if the PC was off). Log: backups\backup.log"
}

# ---------------------------------------------------------------- commands

function Invoke-Setup {
    Say "J&R Inventory setup. Safe to run again: finished steps are kept."
    Step "Checking Docker"
    Assert-Docker
    Ok "Docker is running"
    Test-DockerAutostart

    Initialize-EnvFile

    Step "Starting the database and Tailscale"
    Compose @("up", "-d", "db", "tailscale")
    Wait-DbReady
    Ok "Database is ready"
    $url = Wait-Tailscale
    Ok "Tailscale is online: $url"
    if ((Read-EnvFile)["NEXTAUTH_URL"] -ne $url) { Set-EnvValue "NEXTAUTH_URL" $url; Ok "Saved NEXTAUTH_URL=$url" }

    $users = Get-UserCount
    if ($users -le 0) {
        Step "Existing data"
        Say "    The database is empty. To bring over data from another server, give the path of a"
        Say "    jr_inventory_....sql.gz backup (for example one downloaded from Backblaze)."
        $file = Read-Host "    Backup file to restore (press Enter to start with no data)"
        if (-not [string]::IsNullOrWhiteSpace($file)) { Invoke-Restore $file.Trim().Trim('"') -SkipConfirm | Out-Null }
    }

    Step "Building and starting the app (the first build takes a few minutes)"
    Compose @("up", "-d", "--build", "app")
    Wait-AppHealthy
    Ok "App is running"

    if ((Get-UserCount) -eq 0) {
        Step "First owner account"
        $email = Read-Host "    Owner email"
        $name = Read-Host "    Owner name"
        $password = Read-Secret "    Password (at least 8 characters, input is hidden)"
        Invoke-CreateUser @("--email", $email, "--name", $name, "--role", "OWNER", "--password", $password)
    }

    Set-NoSleep
    Register-BackupTask
    Step "Taking a first backup"
    Invoke-Backup

    Step "All done"
    Ok "Open: $url"
    Say ""
    Say "    Still to do once, in the Tailscale admin console (https://login.tailscale.com/admin/machines):"
    Say "    open this machine > ... > Disable key expiry. Otherwise the site goes offline in about 6 months."
    Say "    If Google sign-in is used, add $url/api/auth/callback/google as an authorized redirect URI."
}

function Invoke-CreateUser([string[]]$Arguments) {
    if ($Arguments.Count -eq 0) {
        Say "Usage:  .\jr create-user --email <email> --name <name> [--role OWNER|PARTNER] [--password <password>] [--update]"
        return
    }
    Invoke-Live "docker" (@("compose", "exec", "-T", "app", "node_modules/.bin/tsx", "create-user.ts") + $Arguments)
}

function Invoke-Update {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Fail "Git is not installed (see README > Prerequisites)." }
    Step "Backing up before updating"
    Invoke-Backup
    Step "Downloading the latest version"
    Invoke-Live "git" @("pull", "--ff-only")
    Step "Rebuilding the app (database changes are applied automatically)"
    Compose @("up", "-d", "--build")
    Wait-AppHealthy
    Ok "Updated"; Show-Running
}

function Show-Status {
    Compose @("ps")
    $url = Get-PublicUrl
    Say ""
    if ($url) { Ok "Public address: $url" } else { Warn "Tailscale is not online." }
    $last = Get-ChildItem $BackupDir -Filter "jr_inventory_*.sql.gz" -ErrorAction SilentlyContinue |
        Sort-Object Name -Descending | Select-Object -First 1
    if ($last) { Say "    Last backup: $($last.Name)" } else { Warn "No backups yet." }
    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($task) {
        $info = $task | Get-ScheduledTaskInfo
        Say "    Daily backup task: last run $($info.LastRunTime), result $($info.LastTaskResult) (0 = success)"
    }
    else { Warn "The daily backup task is not set up. Run:  .\jr setup" }
}

function Show-Help {
    Say @"
J&R Inventory server commands (run in this folder):

  .\jr setup              First-time setup, or repair. Safe to run again.
  .\jr status             What is running, the public address, last backup
  .\jr start              Start everything
  .\jr stop               Stop everything (data is kept)
  .\jr restart            Stop and start again
  .\jr update             Back up, download the latest version, rebuild
  .\jr backup             Back up the database now
  .\jr restore <file>     Replace all data with a backup (.sql.gz)
  .\jr create-user ...    Add a user or reset a password, e.g.
                          .\jr create-user --email a@b.com --name "Ana" --role PARTNER --password "secret123"
                          (add --update to change an existing user)
  .\jr logs [service]     Follow the logs (app, db or tailscale). Ctrl+C to stop.
  .\jr reset-tailscale    Log Tailscale in again with the TS_AUTHKEY in .env
"@
}

try {
    switch ($Command.ToLower()) {
        "setup" { Invoke-Setup }
        "status" { Assert-Setup; Assert-Docker; Show-Status }
        "start" { Assert-Setup; Assert-Docker; Compose @("up", "-d"); Wait-AppHealthy; Show-Running }
        "stop" { Assert-Setup; Assert-Docker; Compose @("stop") }
        "restart" { Assert-Setup; Assert-Docker; Compose @("stop"); Compose @("up", "-d"); Wait-AppHealthy; Show-Running }
        "update" { Assert-Setup; Assert-Docker; Invoke-Update }
        "backup" {
            Assert-Setup
            try { Assert-Docker; Invoke-Backup }
            catch { Write-BackupLog "FAIL $($_.Exception.Message)"; throw }
        }
        "restore" {
            Assert-Setup; Assert-Docker
            if (-not (Invoke-Restore ($Rest | Select-Object -First 1))) { return }
            Step "Starting the app (applies any newer database changes)"
            Compose @("up", "-d", "app"); Wait-AppHealthy; Show-Running
        }
        "create-user" { Assert-Setup; Assert-Docker; Invoke-CreateUser $Rest }
        "logs" {
            Assert-Setup; Assert-Docker
            $service = $Rest | Select-Object -First 1
            if ($service) { Compose @("logs", "-f", "--tail", "100", $service) } else { Compose @("logs", "-f", "--tail", "100") }
        }
        "reset-tailscale" {
            Assert-Setup; Assert-Docker
            Warn "This logs Tailscale out and in again with TS_AUTHKEY from .env."
            if (-not (Ask-YesNo "    Continue?" $false)) { return }
            Compose @("rm", "-s", "-f", "tailscale")
            Invoke-Live "docker" @("volume", "rm", "jr-inventory-prod_tailscale_data")
            Compose @("up", "-d", "tailscale")
            $url = Wait-Tailscale
            Set-EnvValue "NEXTAUTH_URL" $url
            # Recreates the app only if NEXTAUTH_URL changed.
            Compose @("up", "-d", "app"); Wait-AppHealthy; Ok "Running: $url"
        }
        default { Show-Help }
    }
}
catch {
    Write-Host ""
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
