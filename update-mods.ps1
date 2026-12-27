$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:Api = 'https://api.modrinth.com/v2'
$script:Headers = @{ 'User-Agent' = 'fabric-mod-updater/1.0 (powershell)' }
$script:McDir = Join-Path $env:APPDATA '.minecraft'
$script:ModsDir = Join-Path $script:McDir 'mods'

function Invoke-ApiGet([string]$Url) {
  Invoke-RestMethod -Uri $Url -Headers $script:Headers -Method Get
}

function Invoke-ApiPost([string]$Url, $BodyObj) {
  $json = $BodyObj | ConvertTo-Json -Depth 5 -Compress
  Invoke-RestMethod -Uri $Url -Headers $script:Headers -Method Post -ContentType 'application/json' -Body $json
}

function Expand-UserPath([string]$Path) {
  if ($Path -match '^~([\\/]|$)') { return $Path -replace '^~', $HOME }
  return $Path
}

function Get-SafeFilename([string]$Raw) {
  $clean = ($Raw -split '[?#]', 2)[0]
  $name = [IO.Path]::GetFileName($clean) -replace '[^A-Za-z0-9._+-]', ''
  if ([string]::IsNullOrEmpty($name) -or $name -eq '.' -or $name -eq '..') { $name = 'custom-mod.jar' }
  if ($name -notmatch '\.jar$') { $name = "$name.jar" }
  return $name
}

function Get-ParentMcVersion([string]$Ver) {
  if ($Ver -match '^([^.]+\.[^.]+)\.[^.]+$') { return $Matches[1] }
  return ''
}

function Parse-ModsList([string]$FilePath) {
  $slugs = [System.Collections.Generic.List[string]]::new()
  $urls = [System.Collections.Generic.List[string]]::new()
  $invalid = [System.Collections.Generic.List[string]]::new()

  foreach ($raw in (Get-Content -LiteralPath $FilePath)) {
    $line = $raw.Trim()
    if ([string]::IsNullOrEmpty($line) -or $line.StartsWith('#')) { continue }
    if ($line -match '^https?://') {
      $urls.Add($line)
    } elseif ($line -match '^[A-Za-z0-9_-]+$') {
      $slugs.Add($line)
    } else {
      $invalid.Add($line)
    }
  }
  return @{ Slugs = $slugs.ToArray(); Urls = $urls.ToArray(); Invalid = $invalid.ToArray() }
}

function Get-PrimaryFile($VerObj) {
  $file = $VerObj.files | Where-Object { $_.primary -eq $true } | Select-Object -First 1
  if (-not $file) { $file = $VerObj.files | Select-Object -First 1 }
  return $file
}

function Confirm-Fallback([string]$ModLabel, [string]$TargetVer, [string]$FallbackVer, [string]$FileName) {
  Write-Host ''
  Write-Host "No $TargetVer release for '$ModLabel', but found ${FallbackVer}: $FileName"
  Write-Host "  1) Use $FallbackVer fallback"
  Write-Host '  2) Skip'
  return ((Read-Host 'Choice') -eq '1')
}

function Pick-McVersion {
  Write-Host ''
  Write-Host 'Fetching Minecraft versions from Modrinth...'
  try {
    $all = Invoke-ApiGet "$script:Api/tag/game_version"
    $versions = @($all | Where-Object { $_.version_type -eq 'release' } | Select-Object -First 8 -ExpandProperty version)
  } catch {
    Write-Host 'Failed to fetch versions from Modrinth.'
    return $null
  }

  while ($true) {
    Write-Host ''
    Write-Host 'Select target Minecraft version (Fabric):'
    for ($i = 0; $i -lt $versions.Count; $i++) {
      Write-Host "  $($i + 1)) $($versions[$i])"
    }
    Write-Host '  9) Enter custom version'
    Write-Host '  0) Back'

    $c = Read-Host 'Choice'
    if ($c -eq '0') { return $null }
    if ($c -eq '9') {
      $custom = Read-Host 'Minecraft version (e.g. 26.4.1)'
      if ($custom -match '^[0-9A-Za-z._-]+$') { return $custom }
      Write-Host 'Invalid version format.'
    } elseif ($c -match '^[1-8]$' -and [int]$c -le $versions.Count) {
      return $versions[[int]$c - 1]
    } else {
      Write-Host 'Invalid choice.'
    }
  }
}

function Confirm-Install {
  $existing = @(Get-ChildItem -LiteralPath $script:ModsDir -Filter '*.jar' -File -ErrorAction SilentlyContinue)
  if ($existing.Count -gt 0) {
    Write-Host "  1) Confirm and download (back up existing mods to $script:McDir)"
    Write-Host '  2) Confirm and download (delete existing mods, no backup)'
    Write-Host '  0) Cancel'
    switch (Read-Host 'Choice') {
      '1' { return 'backup' }
      '2' { return 'nobackup' }
      default { return $null }
    }
  } else {
    Write-Host '  1) Confirm and download'
    Write-Host '  0) Cancel'
    if ((Read-Host 'Choice') -eq '1') { return 'nobackup' }
    return $null
  }
}

function Install-StagedMods([string]$StageDir, [bool]$DoBackup = $true) {
  if (-not (Test-Path -LiteralPath $script:ModsDir)) {
    New-Item -ItemType Directory -Path $script:ModsDir -Force | Out-Null
  }
  $oldJars = @(Get-ChildItem -LiteralPath $script:ModsDir -Filter '*.jar' -File -ErrorAction SilentlyContinue)
  $newJars = @(Get-ChildItem -LiteralPath $StageDir -Filter '*.jar' -File -ErrorAction SilentlyContinue)

  if ($newJars.Count -eq 0) {
    Write-Host "No jars downloaded; $script:ModsDir left untouched."
    return $false
  }

  if ($oldJars.Count -gt 0) {
    if ($DoBackup) {
      $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
      $backupDir = Join-Path $script:McDir "mods-backup-$stamp"
      New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
      foreach ($jar in $oldJars) { Move-Item -LiteralPath $jar.FullName -Destination $backupDir }
      Write-Host "Backup created in: $backupDir ($($oldJars.Count) old mod(s))"
    } else {
      foreach ($jar in $oldJars) { Remove-Item -LiteralPath $jar.FullName -Force }
      Write-Host "Removed $($oldJars.Count) old mod(s) without backup."
    }
  }

  foreach ($jar in $newJars) { Move-Item -LiteralPath $jar.FullName -Destination $script:ModsDir -Force }
  Write-Host "Installed $($newJars.Count) mod(s) into: $script:ModsDir"
  return $true
}

function Update-ExistingMods {
  $jars = @(Get-ChildItem -LiteralPath $script:ModsDir -Filter '*.jar' -File -ErrorAction SilentlyContinue)
  if ($jars.Count -eq 0) {
    Write-Host "No .jar files found in $script:ModsDir."
    return
  }

  $mcVer = Pick-McVersion
  if (-not $mcVer) { return }
  $parentVer = Get-ParentMcVersion $mcVer

  Write-Host "Hashing $($jars.Count) mod(s) and checking Modrinth for Fabric $mcVer..."
  $hashToFile = @{}
  $hashes = @()
  foreach ($jar in $jars) {
    $h = (Get-FileHash -LiteralPath $jar.FullName -Algorithm SHA1).Hash.ToLowerInvariant()
    $hashToFile[$h] = $jar.Name
    $hashes += $h
  }

  try {
    $resp = Invoke-ApiPost "$script:Api/version_files/update" @{
      hashes = @($hashes); algorithm = 'sha1'; loaders = @('fabric'); game_versions = @($mcVer)
    }
  } catch {
    Write-Host 'Modrinth API request failed.'
    return
  }

  $downloads = @()
  $missHashes = @()
  $skipped = @()
  $preview = @()

  foreach ($h in $hashes) {
    $prop = $resp.PSObject.Properties[$h]
    if ($prop -and $prop.Value) {
      $file = Get-PrimaryFile $prop.Value
      $fname = Get-SafeFilename $file.filename
      $downloads += @{ Url = $file.url; Name = $fname }
      $preview += "  [UPDATE]        $($hashToFile[$h]) -> $fname"
    } else {
      $missHashes += $h
    }
  }

  if ($missHashes.Count -gt 0) {
    $fbResp = $null
    if ($parentVer) {
      try {
        $fbResp = Invoke-ApiPost "$script:Api/version_files/update" @{
          hashes = @($missHashes); algorithm = 'sha1'; loaders = @('fabric'); game_versions = @($parentVer)
        }
      } catch { $fbResp = $null }
    }
    foreach ($h in $missHashes) {
      $prop = if ($fbResp) { $fbResp.PSObject.Properties[$h] } else { $null }
      if ($prop -and $prop.Value) {
        $file = Get-PrimaryFile $prop.Value
        $fname = Get-SafeFilename $file.filename
        if (Confirm-Fallback $hashToFile[$h] $mcVer $parentVer $fname) {
          $downloads += @{ Url = $file.url; Name = $fname }
          $preview += "  [FALLBACK $parentVer] $($hashToFile[$h]) -> $fname"
          continue
        }
      }
      $skipped += $hashToFile[$h]
      $preview += "  [SKIP]          $($hashToFile[$h])"
    }
  }

  Write-Host ''
  Write-Host "=== Update Preview (Fabric $mcVer) ==="
  $preview | ForEach-Object { Write-Host $_ }

  if ($downloads.Count -eq 0) {
    Write-Host "No updates selected for Fabric $mcVer."
    return
  }

  Write-Host ''
  Write-Host "Ready to download $($downloads.Count) mod(s) ($($skipped.Count) skipped)."
  $mode = Confirm-Install
  if (-not $mode) { Write-Host 'Cancelled.'; return }

  $stageDir = Join-Path $env:TEMP "fabric-mods-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
  try {
    foreach ($d in $downloads) {
      Write-Host "Downloading $($d.Name)..."
      try {
        Invoke-WebRequest -Uri $d.Url -Headers $script:Headers -OutFile (Join-Path $stageDir $d.Name)
      } catch {
        Write-Host "  Failed: $($d.Name)"
      }
    }
    Install-StagedMods $stageDir ($mode -eq 'backup') | Out-Null
  } finally {
    Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Install-FromList {
  $src = Read-Host 'Path or URL to mods.txt'
  if ([string]::IsNullOrWhiteSpace($src)) { return }

  $tmpDir = Join-Path $env:TEMP "fabric-list-$([guid]::NewGuid().ToString('N'))"
  New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
  try {
    $listFile = Join-Path $tmpDir 'mods.txt'
    if ($src -match '^https?://') {
      Write-Host "Fetching $src..."
      try { Invoke-WebRequest -Uri $src -OutFile $listFile }
      catch { Write-Host "Failed to download $src."; return }
    } else {
      $src = Expand-UserPath $src
      if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { Write-Host "Cannot read file: $src"; return }
      Copy-Item -LiteralPath $src -Destination $listFile
    }

    $parsed = Parse-ModsList $listFile
    if ($parsed.Slugs.Count -eq 0 -and $parsed.Urls.Count -eq 0) {
      Write-Host "No valid mod slugs or URLs found in $src."
      return
    }

    $mcVer = ''
    $parentVer = ''
    if ($parsed.Slugs.Count -gt 0) {
      $mcVer = Pick-McVersion
      if (-not $mcVer) { return }
      $parentVer = Get-ParentMcVersion $mcVer
    }

    $downloads = @()
    $skipped = @()
    # shortcut: sequential per-slug API calls; switch to batch /projects lookup if lists exceed ~50 mods
    foreach ($s in $parsed.Slugs) {
      $hit = $null
      try {
        $vers = @(Invoke-ApiGet "$script:Api/project/$s/version?loaders=%5B%22fabric%22%5D&game_versions=%5B%22$mcVer%22%5D")
        if ($vers.Count -gt 0) { $hit = $vers[0] }
      } catch { $hit = $null }

      if ($hit) {
        $file = Get-PrimaryFile $hit
        $downloads += @{ Url = $file.url; Name = (Get-SafeFilename $file.filename); Tag = 'MODRINTH' }
        continue
      }
      if ($parentVer) {
        try {
          $vers = @(Invoke-ApiGet "$script:Api/project/$s/version?loaders=%5B%22fabric%22%5D&game_versions=%5B%22$parentVer%22%5D")
          if ($vers.Count -gt 0) { $hit = $vers[0] }
        } catch { $hit = $null }

        if ($hit) {
          $file = Get-PrimaryFile $hit
          $fname = Get-SafeFilename $file.filename
          if (Confirm-Fallback $s $mcVer $parentVer $fname) {
            $downloads += @{ Url = $file.url; Name = $fname; Tag = "FALLBACK $parentVer" }
            continue
          }
        }
      }
      $skipped += $s
    }

    Write-Host ''
    $hdr = if ($mcVer) { "=== Install Preview (Fabric $mcVer) ===" } else { '=== Install Preview ===' }
    Write-Host $hdr
    foreach ($d in $downloads) { Write-Host "  [$($d.Tag)] $($d.Name)" }
    foreach ($s in $skipped) { Write-Host "  [MISSING]  $s (no Fabric $mcVer release found)" }
    foreach ($inv in $parsed.Invalid) { Write-Host "  [IGNORED]  $inv (invalid entry)" }

    if ($parsed.Urls.Count -gt 0) {
      Write-Host ''
      Write-Host "WARNING: mods.txt contains $($parsed.Urls.Count) custom URL(s)."
      Write-Host '  These are NOT verified by Modrinth or checked for Minecraft/Fabric compatibility:'
      foreach ($u in $parsed.Urls) { Write-Host "  [CUSTOM URL] $u" }
    }

    if ($downloads.Count -eq 0 -and $parsed.Urls.Count -eq 0) {
      Write-Host 'Nothing to download.'
      return
    }

    Write-Host ''
    $mode = Confirm-Install
    if (-not $mode) { Write-Host 'Cancelled.'; return }

    $stageDir = Join-Path $tmpDir 'stage'
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    foreach ($d in $downloads) {
      Write-Host "Downloading $($d.Name)..."
      try { Invoke-WebRequest -Uri $d.Url -Headers $script:Headers -OutFile (Join-Path $stageDir $d.Name) }
      catch { Write-Host "  Failed: $($d.Name)" }
    }
    foreach ($u in $parsed.Urls) {
      $fname = Get-SafeFilename $u
      Write-Host "Downloading custom mod $fname..."
      try { Invoke-WebRequest -Uri $u -OutFile (Join-Path $stageDir $fname) }
      catch { Write-Host "  WARNING: failed to download custom URL: $u" }
    }
    Install-StagedMods $stageDir ($mode -eq 'backup') | Out-Null
  } finally {
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}

function Generate-ModsTxt {
  $jars = @(Get-ChildItem -LiteralPath $script:ModsDir -Filter '*.jar' -File -ErrorAction SilentlyContinue)
  if ($jars.Count -eq 0) {
    Write-Host "No .jar files found in $script:ModsDir."
    return
  }

  $out = Read-Host 'Output file [.\mods.txt]'
  if ([string]::IsNullOrWhiteSpace($out)) { $out = '.\mods.txt' }
  $out = Expand-UserPath $out

  if (Test-Path -LiteralPath $out) {
    Write-Host "File already exists: $out"
    Write-Host '  1) Overwrite'
    Write-Host '  0) Cancel'
    if ((Read-Host 'Choice') -ne '1') { Write-Host 'Cancelled.'; return }
  }

  Write-Host "Identifying $($jars.Count) mod(s) via Modrinth..."
  $hashToFile = @{}
  $hashes = @()
  foreach ($jar in $jars) {
    $h = (Get-FileHash -LiteralPath $jar.FullName -Algorithm SHA1).Hash.ToLowerInvariant()
    $hashToFile[$h] = $jar.Name
    $hashes += $h
  }

  try {
    $resp = Invoke-ApiPost "$script:Api/version_files" @{ hashes = @($hashes); algorithm = 'sha1' }
  } catch {
    Write-Host 'Modrinth API request failed.'
    return
  }

  $ids = @()
  $unknown = @()
  foreach ($h in $hashes) {
    $prop = $resp.PSObject.Properties[$h]
    if ($prop -and $prop.Value) { $ids += $prop.Value.project_id }
    else { $unknown += $hashToFile[$h] }
  }
  $ids = @($ids | Select-Object -Unique)

  $slugs = @()
  if ($ids.Count -gt 0) {
    $idsJson = ConvertTo-Json -InputObject @($ids) -Compress
    try {
      $projects = @(Invoke-ApiGet "$script:Api/projects?ids=$([Uri]::EscapeDataString($idsJson))")
      $slugs = @($projects | ForEach-Object { $_.slug } | Sort-Object -Unique)
    } catch {
      Write-Host 'Failed to resolve project slugs.'
      return
    }
  }

  $lines = @("# Generated from $script:ModsDir on $(Get-Date -Format 'yyyy-MM-dd')")
  $lines += $slugs
  if ($unknown.Count -gt 0) {
    $lines += ''
    $lines += '# Not found on Modrinth (replace with a direct .jar URL if needed):'
    foreach ($u in $unknown) { $lines += "# $u" }
  }

  Set-Content -LiteralPath $out -Value $lines -Encoding UTF8
  Write-Host "Wrote $out ($($slugs.Count) Modrinth mod(s), $($unknown.Count) unrecognized)."
}

function Change-ModsDir {
  $dir = Read-Host "New mods folder [$script:ModsDir]"
  if ([string]::IsNullOrWhiteSpace($dir)) { return }
  $script:ModsDir = Expand-UserPath $dir
}

function Main {
  while ($true) {
    $jars = @(Get-ChildItem -LiteralPath $script:ModsDir -Filter '*.jar' -File -ErrorAction SilentlyContinue)
    Write-Host ''
    Write-Host '=== Fabric Mod Updater ==='
    Write-Host "Mods folder: $script:ModsDir ($($jars.Count) .jar file(s))"
    Write-Host '  1) Update existing mods (auto-detect via Modrinth)'
    Write-Host '  2) Install mods from mods.txt (URL or local file)'
    Write-Host '  3) Generate mods.txt from current mods folder'
    Write-Host '  4) Change mods folder'
    Write-Host '  0) Exit'

    switch (Read-Host 'Choice') {
      '1' { Update-ExistingMods }
      '2' { Install-FromList }
      '3' { Generate-ModsTxt }
      '4' { Change-ModsDir }
      '0' { return }
      default { Write-Host 'Invalid choice.' }
    }
  }
}

if ($MyInvocation.InvocationName -ne '.') { Main }
