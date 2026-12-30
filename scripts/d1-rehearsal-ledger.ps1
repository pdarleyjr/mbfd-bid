#requires -Version 7
# The rehearsal compares a restored migration ledger with this commit's migration
# files, so a new migration does not make the gate stale.

function Test-D1RehearsalLedger {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Applied,
    [Parameter(Mandatory)][string[]]$Repository,
    [switch]$Complete
  )
  if ($Applied.Count -eq 0 -or $Applied.Count -gt $Repository.Count) { return $false }
  if ($Complete -and $Applied.Count -ne $Repository.Count) { return $false }
  $expected = @($Repository | Sort-Object -CaseSensitive)[0..($Applied.Count - 1)]
  $actual = @($Applied | Sort-Object -CaseSensitive)
  return ($expected -join '|') -ceq ($actual -join '|')
}
