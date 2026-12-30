#requires -Version 7
<#
.SYNOPSIS
    Plan 09 Task 6 — D1 backup to R2.

.DESCRIPTION
    Exports the named D1 database to a .sql snapshot, validates the dump is
    non-trivial, streams gzip to R2 under `d1/<YYYY-MM-DD>/<dbname>-<HHMM>.sql.gz`,
    and deletes the temp file. Production also stores a private recovery
    receipt containing the pre-export Time Travel bookmark, original SQL
    hash/size and compressed transport hash/size.
    Designed to be invoked by the
    manually dispatched `.github/workflows/d1-backup.yml` workflow.

    DO NOT run this script against production D1 from a dev workstation
    without authorization for that production backup.

.PARAMETER Env
    Explicit `production` scope. Selects the wrangler environment.

.PARAMETER DbName
    Database name as declared in wrangler.toml.

.PARAMETER BucketName
    R2 bucket name (e.g. `mbfd-bid-prod-backups`).

.EXAMPLE
    ./scripts/d1-backup.ps1 -Env production -DbName mbfd-bid-production -BucketName mbfd-bid-prod-backups
#>
param(
  [Parameter(Mandatory)][ValidateSet('production')][string]$Env,
  [Parameter(Mandatory)][string]$DbName,
  [Parameter(Mandatory)][string]$BucketName
)
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'd1-backup-preflight.ps1')
. (Join-Path $PSScriptRoot 'd1-backup-transport.ps1')

$now = Get-Date -Format 'yyyy-MM-dd-HHmm'
$day = Get-Date -Format 'yyyy-MM-dd'

# This repository's workflow logs are public. Publish only the lines that say why
# Wrangler or Cloudflare refused, with addresses and identifiers removed.
function Get-D1SafeCliError {
  param([AllowNull()][object[]]$Output)

  $reasons = foreach ($line in (($Output | ForEach-Object { "$_" }) -join "`n") -split "`r?`n") {
    $text = $line -replace '\x1b\[[0-9;]*m', ''
    if ($text -notmatch '\[ERROR\]|\[code:\s*\d+\]') { continue }
    $text = $text -replace '[a-zA-Z][a-zA-Z0-9+.-]*://\S+', '<url>'
    $text = $text -replace '/(accounts|zones|user)/[^\s)"'']*', '<path>'
    $text = $text -replace '[^\s"''<>]+@[^\s"''<>]+', '<email>'
    $text = $text -replace '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4,})+|[A-Za-z0-9_=+\-]{24,}', '<id>'
    ($text -replace '[^\x20-\x7e]', '').Trim()
  }
  $summary = (@($reasons) | Select-Object -Unique -First 3) -join ' | '
  if (-not $summary) { return 'Wrangler gave no error line that is safe to publish.' }
  if ($summary.Length -gt 300) { $summary = $summary.Substring(0, 300) }
  return "Reported: $summary"
}

$result = [pscustomobject]@{ Key = $null; ReceiptKey = $null }
Invoke-D1BackupTempDirectory -Name "d1-backup-$now-$([guid]::NewGuid().ToString('N'))" -Operation {
  param([string]$TemporaryDirectory)

  $file = Join-Path $TemporaryDirectory "$DbName-$now.sql"

  $bookmark = $null
  $bookmarkCapturedAt = $null
  if ($Env -eq 'production') {
    # Capture output privately: neither recovery values nor raw CLI output
    # belong in the public workflow log. This operation only reads D1.
    try {
      $bookmarkOutput = & pnpm --dir apps/worker exec wrangler d1 time-travel info $DbName --env $Env --json *>&1
    }
    catch { throw "Production Time Travel lookup failed; no backup success recorded. $(Get-D1SafeCliError $_)" }
    if ($LASTEXITCODE -ne 0) { throw "Production Time Travel lookup failed (exit $LASTEXITCODE); no backup success recorded. $(Get-D1SafeCliError $bookmarkOutput)" }
    try {
      $bookmark = ($bookmarkOutput | Out-String | ConvertFrom-Json -ErrorAction Stop).bookmark
    }
    catch { throw 'Production Time Travel returned invalid JSON; no backup success recorded.' }
    if ($bookmark -isnot [string] -or $bookmark -notmatch '^[0-9a-f]+(?:-[0-9a-f]+)+$') {
      throw 'Production Time Travel omitted a valid bookmark; no backup success recorded.'
    }
    $bookmarkCapturedAt = [DateTimeOffset]::UtcNow.ToString('o')
  }

  Write-Host "[d1-backup] exporting D1 $DbName ($Env) -> $file"
  # Wrangler may emit a signed SQL download URL, including on failure.
  # Capture every CLI stream privately; public logs contain only our summaries.
  try {
    $exportOutput = & pnpm --dir apps/worker exec wrangler d1 export $DbName --env $Env --remote --output $file *>&1
  }
  catch { throw "wrangler d1 export failed; no backup success recorded. $(Get-D1SafeCliError $_)" }
  if ($LASTEXITCODE -ne 0) { throw "wrangler d1 export failed (exit $LASTEXITCODE). $(Get-D1SafeCliError $exportOutput)" }

  $size = (Get-Item $file).Length
  if ($size -lt 1024) {
    throw "Backup file suspiciously small: $size bytes (expected >= 1KB)"
  }
  Write-Host "[d1-backup] dump size: $size bytes"

  $transportFile = "$file.gz"
  $transport = New-D1BackupTransport -SourcePath $file -DestinationPath $transportFile
  if ($transport.RawBytes -ne $size) { throw 'SQL export changed during compression; no upload started.' }
  Write-Host "[d1-backup] gzip transport size: $($transport.TransportBytes) bytes"
  $result.Key = "d1/$day/$DbName-$now.sql.gz"
  Write-Host "[d1-backup] uploading -> r2://$BucketName/$($result.Key)"
  try {
    $uploadOutput = & pnpm --dir apps/worker exec wrangler r2 object put "$BucketName/$($result.Key)" --file=$transportFile --remote *>&1
  }
  catch { throw "wrangler r2 object put failed; no backup success recorded. $(Get-D1SafeCliError $_)" }
  if ($LASTEXITCODE -ne 0) { throw "wrangler r2 object put failed (exit $LASTEXITCODE). $(Get-D1SafeCliError $uploadOutput)" }

  if ($Env -eq 'production') {
    $receiptFile = Join-Path $TemporaryDirectory 'recovery.json'
    $result.ReceiptKey = "$($result.Key).recovery.json"
    [ordered]@{
      schema_version = 2
      environment = $Env
      database = $DbName
      backup_key = $result.Key
      backup_bytes = $size
      backup_sha256 = $transport.RawSha256
      transport_encoding = $transport.Encoding
      transport_bytes = $transport.TransportBytes
      transport_sha256 = $transport.TransportSha256
      time_travel_bookmark = $bookmark
      bookmark_captured_at = $bookmarkCapturedAt
      source_commit = $env:GITHUB_SHA
    } | ConvertTo-Json | Set-Content -LiteralPath $receiptFile -Encoding utf8NoBOM
    try {
      $receiptOutput = & pnpm --dir apps/worker exec wrangler r2 object put "$BucketName/$($result.ReceiptKey)" --file=$receiptFile --remote *>&1
    }
    catch { throw "Private recovery receipt upload failed; no backup success recorded. $(Get-D1SafeCliError $_)" }
    if ($LASTEXITCODE -ne 0) { throw "Private recovery receipt upload failed (exit $LASTEXITCODE); no backup success recorded. $(Get-D1SafeCliError $receiptOutput)" }
    Write-Host "[d1-backup] private recovery receipt -> r2://$BucketName/$($result.ReceiptKey)"
  }
}

Write-Host "[d1-backup] OK -> $($result.Key)"
