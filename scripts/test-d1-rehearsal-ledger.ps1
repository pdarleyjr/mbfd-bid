#requires -Version 7
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'd1-rehearsal-ledger.ps1')

$repository = '0001_a.sql', '0002_b.sql', '0003_c.sql'
$cases = @(
  @{ Name = 'current snapshot'; Applied = $repository; Complete = $false; Expected = $true }
  @{ Name = 'older snapshot'; Applied = '0001_a.sql', '0002_b.sql'; Complete = $false; Expected = $true }
  @{ Name = 'older snapshot is not complete'; Applied = '0001_a.sql', '0002_b.sql'; Complete = $true; Expected = $false }
  @{ Name = 'gap in ledger'; Applied = '0001_a.sql', '0003_c.sql'; Complete = $false; Expected = $false }
  @{ Name = 'unknown migration'; Applied = '0001_a.sql', '0009_x.sql'; Complete = $false; Expected = $false }
  @{ Name = 'ledger ahead of this commit'; Applied = $repository + '0004_d.sql'; Complete = $false; Expected = $false }
  @{ Name = 'empty ledger'; Applied = @(); Complete = $false; Expected = $false }
)
foreach ($case in $cases) {
  $actual = Test-D1RehearsalLedger -Applied $case.Applied -Repository $repository -Complete:$case.Complete
  if ($actual -ne $case.Expected) { throw "Rehearsal ledger case '$($case.Name)' returned $actual." }
}

$workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../.github/workflows/d1-recovery-rehearsal.yml') -Raw
if ($workflow -notmatch 'Test-D1RehearsalLedger' -or $workflow -match "migration_count -ne \d+") {
  throw 'The recovery rehearsal must compare the ledger with the migration files, not a fixed number.'
}
Write-Host '[PASS] D1 rehearsal ledger gate follows the migration files.'
