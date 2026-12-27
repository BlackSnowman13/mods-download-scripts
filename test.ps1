$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'update-mods.ps1')

function Assert-Eq($Actual, $Expected, [string]$Label) {
  if ($Actual -ne $Expected) {
    throw "FAIL: $Label`n  got:  $Actual`n  want: $Expected"
  }
}

# 1. Get-SafeFilename
Assert-Eq (Get-SafeFilename '..\..\evil.jar') 'evil.jar' 'windows path traversal'
Assert-Eq (Get-SafeFilename '../../evil.jar') 'evil.jar' 'posix path traversal'
Assert-Eq (Get-SafeFilename 'https://example.com/mods/cool-mod-1.0.jar?dl=1#frag') 'cool-mod-1.0.jar' 'url query/fragment'
Assert-Eq (Get-SafeFilename 'https://example.com/download/latest') 'latest.jar' 'missing .jar suffix'
Assert-Eq (Get-SafeFilename '///') 'custom-mod.jar' 'empty basename fallback'

# 2. Get-ParentMcVersion
Assert-Eq (Get-ParentMcVersion '26.4.1') '26.4' 'patch version parent'
Assert-Eq (Get-ParentMcVersion '1.21.4') '1.21' 'legacy patch version parent'
Assert-Eq (Get-ParentMcVersion '26.4') '' 'two-part version has no parent'

# 3. Parse-ModsList + Install-StagedMods (backup and no-backup)
$tmp = Join-Path $env:TEMP "fabric-test-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
  $list = Join-Path $tmp 'mods.txt'
  Set-Content -LiteralPath $list -Value @('# comment', '  sodium ', '', 'https://example.com/custom.jar', 'bad slug!', 'fabric-api')
  $p = Parse-ModsList $list
  Assert-Eq ($p.Slugs -join ' ') 'sodium fabric-api' 'parsed slugs'
  Assert-Eq ($p.Urls -join ' ') 'https://example.com/custom.jar' 'parsed custom urls'
  Assert-Eq ($p.Invalid -join ' ') 'bad slug!' 'parsed invalid entries'

  $script:McDir = $tmp
  $script:ModsDir = Join-Path $tmp 'custom-mods'
  $stage = Join-Path $tmp 'stage'
  New-Item -ItemType Directory -Path $script:ModsDir, $stage -Force | Out-Null
  New-Item -ItemType File -Path (Join-Path $script:ModsDir 'old-mod.jar'), (Join-Path $stage 'new-mod.jar') | Out-Null

  Install-StagedMods $stage $true | Out-Null
  if (-not (Test-Path (Join-Path $script:ModsDir 'new-mod.jar'))) { throw 'FAIL: new-mod.jar not installed' }
  if (Test-Path (Join-Path $script:ModsDir 'old-mod.jar')) { throw 'FAIL: old-mod.jar not moved' }
  $backups = @(Get-ChildItem -LiteralPath $tmp -Directory -Filter 'mods-backup-*')
  Assert-Eq $backups.Count 1 'backup dir created'

  New-Item -ItemType File -Path (Join-Path $stage 'newer-mod.jar') | Out-Null
  Install-StagedMods $stage $false | Out-Null
  if (-not (Test-Path (Join-Path $script:ModsDir 'newer-mod.jar'))) { throw 'FAIL: newer-mod.jar not installed' }
  if (Test-Path (Join-Path $script:ModsDir 'new-mod.jar')) { throw 'FAIL: previous jar not deleted' }
  $backups = @(Get-ChildItem -LiteralPath $tmp -Directory -Filter 'mods-backup-*')
  Assert-Eq $backups.Count 1 'no extra backup dir when DoBackup=$false'

  Write-Host 'PASS: all checks passed.'
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
