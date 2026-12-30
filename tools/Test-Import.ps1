<#
.SYNOPSIS
    Tests Import-Release.ps1 by replaying the newest releases in this archive.

.DESCRIPTION
    Copies the archive to a temporary folder and rolls the copy back to before
    the newest firmware on each FNIRSI site and the newest UsbMeter. Then it runs
    the watcher and the importer against FNIRSI's live sites and checks that they
    rebuild the same files, byte for byte. Your own copy isn't touched.

    It also imports the plain UsbMeter .exe that FNIRSI lists as a new version.

    Works in Windows PowerShell 5.1 and PowerShell 7 on any OS.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
Add-Type -AssemblyName System.IO.Compression.FileSystem
$copy = Join-Path ([System.IO.Path]::GetTempPath()) ('fnb58-replay-' + [guid]::NewGuid().ToString('N'))
$script:failed = 0

function Assert([bool]$Ok, [string]$What) {
    if ($Ok) { Write-Host "ok    $What" -ForegroundColor Green }
    else { Write-Host "FAIL  $What" -ForegroundColor Red; $script:failed++ }
}
function Read-Lf([string]$Path) { return [System.IO.File]::ReadAllText($Path).Replace("`r`n", "`n") }
function Get-Archived([string]$Pattern) {
    # The archive's versions, newest first.
    return Get-ChildItem -LiteralPath $root | ForEach-Object { if ($_.Name -match $Pattern) { $Matches[1] } } |
        Sort-Object { [version]$_ } -Descending
}

try {
    [void](New-Item -ItemType Directory -Path $copy)
    Get-ChildItem -LiteralPath $root | Where-Object { $_.Name -ne '.git' } | Copy-Item -Destination $copy -Recurse

    # Pick what to replay: the newest firmware each FNIRSI site lists, and the
    # newest UsbMeter. FNIRSI's Chinese site only lists its newest firmware, so a
    # fixed version would stop being downloadable.
    $snapshotPath = Join-Path $copy 'tools/fnirsi-watch.json'
    $snapshot = [System.IO.File]::ReadAllText($snapshotPath) | ConvertFrom-Json
    $archived = @(Get-Archived '^FNB58-firmware-v(\d+\.\d+)$')
    $listed = @{}
    foreach ($site in 'fnirsi.com', 'fnirsi.cn') {
        $versions = @($snapshot | Where-Object { $_.Source -eq $site -and $_.Kind -like 'firmware*' } | ForEach-Object { $_.Version })
        $listed[$site] = @($archived | Where-Object { $versions -contains $_ })
    }
    $fw = @(@($listed['fnirsi.com'])[0], @($listed['fnirsi.cn'])[0] | Where-Object { $_ } | Select-Object -Unique)
    $software = @(Get-Archived '^UsbMeter-software-v(\d+\.\d+\.\d+)\.zip$')
    $sw = $software[0]
    if ($fw.Count -eq 0) { throw 'FNIRSI lists no firmware that the archive has.' }
    Write-Host "Replaying firmware v$($fw -join ' and v') and UsbMeter v$sw."

    # Roll the copy back.
    $gone = @($fw | ForEach-Object { "FNB58-firmware-v$_" }) + "UsbMeter-software-v$sw.zip"
    foreach ($name in $gone) { Remove-Item -LiteralPath (Join-Path $copy $name) -Recurse -Force }
    # Whatever isn't a firmware version the archive has is UsbMeter or a manual.
    # If both sites offer UsbMeter as a zip, replay fnirsi.cn's: it has had new
    # versions first, and the two sites may pack the same version differently. A
    # plain .exe is always replayed: it has to match the one in the zip.
    $cnUsbMeter = @($snapshot | Where-Object { $_.Kind -eq 'firmware list' -and $archived -notcontains $_.Version }).Count -gt 0
    $kept = @($snapshot | Where-Object {
        $_.Kind -eq 'manuals' -or ($_.Kind -eq 'updateTool' -and $cnUsbMeter -and $_.Name -notmatch '\.exe$') -or
        ($_.Kind -like 'firmware*' -and $archived -contains $_.Version -and $fw -notcontains $_.Version)
    })
    # Two downloads FNIRSI never had, so the watcher reports them as removed.
    $kept += [pscustomobject]@{ Source = 'fnirsi.com'; Kind = 'manuals'; Name = 'Replay manual.pdf'; Version = ''; Url = 'https://example.com/replay-manual.pdf' }
    $kept += [pscustomobject]@{ Source = 'fnirsi.com'; Kind = 'firmwares'; Name = 'Replay firmware.zip'; Version = $fw[0]; Url = 'https://example.com/replay-firmware.zip' }
    [System.IO.File]::WriteAllText($snapshotPath, (ConvertTo-Json -InputObject $kept), $utf8NoBom)

    # The README goes back to the versions that came before.
    $readmePath = Join-Path $copy 'README.md'
    $original = (Read-Lf (Join-Path $root 'README.md')) -split "`n"
    $fwRe = ($fw | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $removedRows = "^\| \[\*\*v(?:$fwRe)\*\*\]|^\| \*\*v$([regex]::Escape($sw))\*\*"
    $fwBefore = @($archived | Where-Object { $fw -notcontains $_ })[0]
    $rolled = $original | Where-Object { $_ -notmatch $removedRows } | ForEach-Object {
        if ($fw -contains $archived[0] -and $_ -match '<b>Firmware v|^The latest, v|^Get-FileHash \.|^sha256sum Fnb') {
            $_ -replace [regex]::Escape($archived[0]), $fwBefore
        } elseif ($_ -match "\*\*UsbMeter v$([regex]::Escape($sw))\*\* \(") { $_ -replace [regex]::Escape($sw), $software[1] }
        else { $_ }
    }
    [System.IO.File]::WriteAllText($readmePath, ($rolled -join "`n"), $utf8NoBom)

    # Watch, then import.
    $changesPath = Join-Path $copy 'changes.json'
    & (Join-Path $copy 'tools/Watch-Fnirsi.ps1') -ChangesPath $changesPath | Out-Null
    Assert ($LASTEXITCODE -eq 10) 'the watcher notices the missing releases'
    if ($LASTEXITCODE -ne 10) { throw "The watcher exited with $LASTEXITCODE, so there's nothing to import." }
    $out = Join-Path $copy 'out'
    & (Join-Path $copy 'tools/Import-Release.ps1') -ChangesPath $changesPath -OutDir $out

    # Same bytes as the files that were added by hand.
    $files = @(foreach ($name in $gone) { Get-ChildItem -LiteralPath (Join-Path $root $name) -Recurse -File })
    foreach ($file in $files) {
        $rel = $file.FullName.Substring($root.Length + 1) -replace '\\', '/'
        # A folder with a Chinese changelog came from fnirsi.cn first. If fnirsi.com
        # has that version too, the importer takes only the English Readme.txt from
        # there, and the archive should have the same one. If it doesn't, the
        # archive's Readme.txt was translated by hand.
        if ($file.Name -like '*.txt' -and (Get-ChildItem -LiteralPath $file.DirectoryName | Where-Object { $_.Name -match '[^\x00-\x7F]' })) {
            $onCom = $listed['fnirsi.com'] -contains ($file.Directory.Name -replace '^FNB58-firmware-v')
            if (($file.Name -eq 'Readme.txt') -ne $onCom) { continue }
        }
        $made = Join-Path $copy $rel
        $same = (Test-Path -LiteralPath $made) -and
            (Get-FileHash -LiteralPath $made).Hash -eq (Get-FileHash -LiteralPath $file.FullName).Hash
        Assert $same "$rel is rebuilt byte for byte"
    }

    & (Join-Path $copy 'tools/Update-Checksums.ps1') | Out-Null
    Assert ((Read-Lf (Join-Path $copy 'SHA256SUMS')) -eq (Read-Lf (Join-Path $root 'SHA256SUMS'))) 'SHA256SUMS matches'

    # Everything in the README comes back except the wording of the new rows.
    $result = (Read-Lf $readmePath) -split "`n"
    $lost = @($original | Where-Object { $_ -notmatch $removedRows -and $result -cnotcontains $_ })
    Assert ($lost.Count -eq 0) "README lines are restored$(if ($lost.Count) { ': missing ' + ($lost -join ' // ') })"
    $order = @($result | ForEach-Object { if ($_ -match '^\| \[?\*{0,2}v([\d.]+)\*{0,2}.*\((?:FNB58-firmware|UsbMeter-software)') { $Matches[1] } })
    $expected = @($original | ForEach-Object { if ($_ -match '^\| \[?\*{0,2}v([\d.]+)\*{0,2}.*\((?:FNB58-firmware|UsbMeter-software)') { $Matches[1] } })
    Assert (($order -join ' ') -eq ($expected -join ' ')) "README rows are in order ($($order -join ' '))"
    $latest = @($result | Where-Object { $_ -match '^\|.*!\[latest\]' })
    Assert ($latest.Count -eq 3) 'one latest badge per table'

    $info = [System.IO.File]::ReadAllText((Join-Path $out 'result.json')) | ConvertFrom-Json
    Assert ($info.Ready -and $info.Draft) 'a new UsbMeter makes the pull request a draft'

    $body = Read-Lf (Join-Path $out 'body.md')
    Assert ($body -match 'Replay firmware\.zip\. The archive keeps its copy\.') 'removed firmware that the archive has is described as kept'
    Assert ($body -notmatch 'Replay manual\.pdf\. The archive keeps' -and $body.Contains('<https://example.com/replay-manual.pdf>')) 'a removed manual asks you to check for a copy'

    # A plain UsbMeter .exe of a version the archive has must match the one in its
    # zip. Without this, a mismatch would only show up as a note below.
    $current = ([System.IO.File]::ReadAllText($changesPath) | ConvertFrom-Json).Current
    foreach ($item in @($current | Where-Object { $_.Kind -eq 'updateTool' -and $_.Name -match '\.exe$' -and $software -contains $_.Version })) {
        Assert ($body.Contains("UsbMeter v$($item.Version) is now listed on $($item.Source) too, byte-identical to the .exe in the zip")) "$($item.Name) matches the one in the zip"
    }

    if ($info.Leftover -eq 0) {
        # What the watcher compares, without fetching FNIRSI's pages again.
        $list = { param($Items) (@($Items | ForEach-Object { "$($_.Source)|$($_.Url)|$($_.Name)|$($_.Version)" }) | Sort-Object) -join "`n" }
        $saved = [System.IO.File]::ReadAllText($snapshotPath) | ConvertFrom-Json
        Assert ((& $list $saved) -ceq (& $list $current)) 'the new snapshot matches what FNIRSI lists'
    } else { Write-Host "note  $($info.Leftover) current listing(s) need a person" -ForegroundColor Yellow }

    # Import a plain UsbMeter .exe as if its version were new. The one FNIRSI lists
    # now stands in for it. A zip that's only named .exe has to be refused.
    $current = @(([System.IO.File]::ReadAllText($changesPath) | ConvertFrom-Json).Current)
    $bare = @($current | Where-Object { $_.Kind -eq 'updateTool' -and $_.Name -match '\.exe$' -and $_.Version })[0]
    $notExe = @($current | Where-Object { $_.Kind -like 'firmware*' -and $_.Url -match '\.zip(\?|$)' })[0]
    if ($bare -and $notExe) {
        $v = $bare.Version
        $zipName = "UsbMeter-software-v$v.zip"
        $zipPath = Join-Path $copy $zipName
        if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath }
        $row = "^\| \*\*v$([regex]::Escape($v))\*\*"
        [System.IO.File]::WriteAllText($readmePath, (@($rolled | Where-Object { $_ -notmatch $row }) -join "`n"), $utf8NoBom)
        $fake = [pscustomobject]@{ Source = 'fnirsi.com'; Kind = 'updateTool'; Name = 'FnirsiUsbMeter_V9.9.9_x64.exe'; Version = '9.9.9'; Url = $notExe.Url }
        $changes = [pscustomobject]@{ Added = @($bare, $fake); Changed = @(); Removed = @(); Current = $current }
        [System.IO.File]::WriteAllText($changesPath, (ConvertTo-Json -InputObject $changes -Depth 4), $utf8NoBom)
        & (Join-Path $copy 'tools/Import-Release.ps1') -ChangesPath $changesPath -OutDir $out

        $made = @()
        if (Test-Path -LiteralPath $zipPath) {
            $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
            try { $made = @($zip.Entries | ForEach-Object { $_.FullName }) } finally { $zip.Dispose() }
        }
        Assert (($made -join '|') -ceq $bare.Name) "a new plain .exe is saved in $zipName"
        $info = [System.IO.File]::ReadAllText((Join-Path $out 'result.json')) | ConvertFrom-Json
        Assert ($info.Title -ceq "Add UsbMeter v$v" -and $info.Draft) 'a new plain .exe makes a draft pull request'
        $result = (Read-Lf $readmePath) -split "`n"
        Assert (@($result | Where-Object { $_ -match $row -and $_.Contains("($zipName)") }).Count -eq 1) "a new plain .exe gets a README row"
        $body = Read-Lf (Join-Path $out 'body.md')
        if (-not @(Get-ChildItem -LiteralPath $copy -Filter 'UsbMeter-software-v*.zip' | Where-Object { $_.Name -match 'v([\d.]+)\.zip$' -and [version]$Matches[1] -gt [version]$v })) {
            Assert (@($result | Where-Object { $_.Contains("**UsbMeter v$v** (") -and $_.Contains("]($zipName)") }).Count -eq 1 -and
                -not $body.Contains("The script couldn't find it")) 'a new plain .exe updates the README download link'
            Assert ($body.Contains('TODO in the quick download note')) 'the missing date in the quick download note is a to-do'
        }
        Assert ($info.Leftover -eq 1 -and $body.Contains("it isn't a Windows program") -and
            -not (Test-Path -LiteralPath (Join-Path $copy 'UsbMeter-software-v9.9.9.zip'))) 'a file only named .exe is left for a person'

        # Import it again: FNIRSI's file has to match the one that was just zipped.
        $changes.Added = @($bare)
        [System.IO.File]::WriteAllText($changesPath, (ConvertTo-Json -InputObject $changes -Depth 4), $utf8NoBom)
        & (Join-Path $copy 'tools/Import-Release.ps1') -ChangesPath $changesPath -OutDir $out
        $body = Read-Lf (Join-Path $out 'body.md')
        Assert ($body.Contains("UsbMeter v$v is now listed on $($bare.Source) too, byte-identical to the .exe in the zip")) 'the .exe in the new zip is unchanged'
    } else { Write-Host 'note  FNIRSI lists no plain UsbMeter .exe, so importing one is not tested' -ForegroundColor Yellow }
} finally {
    Remove-Item -LiteralPath $copy -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed) { Write-Host "$($script:failed) check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
exit 0
