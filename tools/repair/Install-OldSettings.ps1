#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$SourceUser = 'D:\Game\Eglantine\Eglantine\日用版本\Lichii-主线-85068da4\user',
    [string]$SharedUser = 'D:\Game\Eglantine\UserData'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$stageRoot = $null
$targetUser = Join-Path $PSScriptRoot 'user'
$completionPath = Join-Path $targetUser 'settings-import.complete.json'
$utf8 = New-Object Text.UTF8Encoding($true)
$files = New-Object 'System.Collections.Generic.List[object]'
$directories = New-Object 'System.Collections.Generic.List[string]'
$copiedParts = New-Object 'System.Collections.Generic.List[string]'
$missingParts = New-Object 'System.Collections.Generic.List[string]'
$runtimeParts = @('streamline', 'fidelityfx', 'lossless', 'flyhigh')
$copyParts = @('config', 'artwork', 'names', 'play_time', 'post_presets', 'post_shaders',
               'streamline', 'fidelityfx', 'lossless', 'flyhigh', 'icons', 'tas')
$sharedParts = @('nand', 'sdmc', 'keys', 'load')

function Get-ExistingItem([string]$Path) {
    try { return Get-Item -LiteralPath $Path -Force -ErrorAction Stop }
    catch [System.Management.Automation.ItemNotFoundException] { return $null }
}

function Assert-NoReparsePath([string]$Path) {
    $chain = New-Object 'System.Collections.Generic.List[string]'
    $current = [IO.Path]::GetFullPath($Path)
    while ($current) {
        $chain.Add($current)
        $parent = [IO.Directory]::GetParent($current)
        if ($null -eq $parent) { break }
        $current = $parent.FullName
    }
    $chain.Reverse()
    foreach ($candidate in $chain) {
        $item = Get-ExistingItem $candidate
        if ($null -ne $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw ('A source or destination path passes through a link: ' + $candidate)
        }
    }
}

function Assert-RealDirectory([string]$Path) {
    Assert-NoReparsePath $Path
    $item = Get-ExistingItem $Path
    if ($null -eq $item -or -not $item.PSIsContainer) { throw ('Required folder not found: ' + $Path) }
}

function Assert-NoEmulatorRunning {
    $running = @(Get-Process -Name lichii,Momo,eden,eglantine -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) { throw 'Close all Lichii, Momo, Eden and Eglantine windows before importing settings.' }
}

function Test-SameOrChild([string]$Path, [string]$Parent) {
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $base = [IO.Path]::GetFullPath($Parent).TrimEnd('\')
    return $full.Equals($base, [StringComparison]::OrdinalIgnoreCase) -or
           $full.StartsWith($base + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Assert-EmptyTree([string]$Path) {
    Assert-RealDirectory $Path
    foreach ($child in @(Get-ChildItem -LiteralPath $Path -Force)) {
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw ('The destination contains a link and will not be overwritten: ' + $child.FullName)
        }
        if (-not $child.PSIsContainer) {
            throw ('The destination already contains files. Extract a fresh package to a new folder: ' + $child.FullName)
        }
        Assert-EmptyTree $child.FullName
    }
}

function Assert-EmptyDestination {
    Assert-NoReparsePath $targetUser
    $item = Get-ExistingItem $targetUser
    if ($null -ne $item) {
        if (-not $item.PSIsContainer) { throw ('The user path is not a folder: ' + $targetUser) }
        Assert-EmptyTree $targetUser
        foreach ($part in $sharedParts) {
            if ($null -ne (Get-ExistingItem (Join-Path $targetUser $part))) {
                throw ('A destination data folder already exists and will not be replaced: ' + $part)
            }
        }
    }
}

function Add-CopyTree([string]$Source, [string]$Relative) {
    Assert-RealDirectory $Source
    $directories.Add($Relative)
    foreach ($child in @(Get-ChildItem -LiteralPath $Source -Force)) {
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw ('A selected source folder contains a link; nothing will be copied through it: ' + $child.FullName)
        }
        $childRelative = Join-Path $Relative $child.Name
        if ($child.PSIsContainer) {
            Add-CopyTree $child.FullName $childRelative
        } else {
            $files.Add([pscustomobject]@{
                relative_path = $childRelative
                source_path = $child.FullName
                source_bytes = $child.Length
                source_sha256 = (Get-FileHash -LiteralPath $child.FullName -Algorithm SHA256).Hash
                installed_sha256 = $null
            })
        }
    }
}

function Get-IniValue([string]$Text, [string]$Section, [string]$Key) {
    $currentSection = ''
    $found = $false
    $value = $null
    foreach ($line in [regex]::Split($Text, '\r\n|\n|\r')) {
        if ($line -match '^\s*\[([^\]]+)\]\s*(?:[;#].*)?$') {
            $currentSection = $Matches[1]
        } elseif ($currentSection -ieq $Section -and $line -match '^\s*([^;#][^=]*)=(.*)$') {
            if ($Matches[1].Trim() -ieq $Key) {
                if ($found) { throw ('Duplicate configuration key: ' + $Section + '/' + $Key) }
                $found = $true
                $value = $Matches[2]
            }
        }
    }
    return [pscustomobject]@{ found = $found; value = $value }
}

function Set-IniSectionValues([string]$Text, [string]$Section, [System.Collections.IDictionary]$Values) {
    $newline = "`r`n"
    if (-not $Text.Contains("`r`n") -and $Text.Contains("`n")) { $newline = "`n" }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($line in [regex]::Split($Text, '\r\n|\n|\r')) { $lines.Add($line) }
    $start = -1
    $end = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[([^\]]+)\]\s*(?:[;#].*)?$') {
            if ($Matches[1] -ieq $Section) {
                if ($start -ge 0) { throw ('Duplicate configuration section: ' + $Section) }
                $start = $i
            } elseif ($start -ge 0 -and $end -eq $lines.Count) {
                $end = $i
            }
        }
    }
    if ($start -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne '') { $lines.Add('') }
        $start = $lines.Count
        $lines.Add('[' + $Section + ']')
        $end = $lines.Count
    }
    $found = @{}
    for ($i = $start + 1; $i -lt $end; $i++) {
        if ($lines[$i] -match '^\s*([^;#][^=]*)=(.*)$') {
            $key = $Matches[1].Trim()
            if ($Values.Contains($key)) {
                if ($found.ContainsKey($key)) { throw ('Duplicate configuration key: ' + $Section + '/' + $key) }
                $lines[$i] = $key + '=' + [string]$Values[$key]
                $found[$key] = $true
            }
        }
    }
    foreach ($key in $Values.Keys) {
        if (-not $found.ContainsKey($key)) {
            $lines.Insert($end, $key + '=' + [string]$Values[$key])
            $end++
        }
    }
    if ($lines[$lines.Count - 1] -ne '') { $lines.Add('') }
    return [string]::Join($newline, $lines.ToArray())
}

try {
    if ($env:OS -ne 'Windows_NT') { throw 'Run this installer on the Windows PC that runs Lichii.' }
    Assert-NoEmulatorRunning
    $SourceUser = [IO.Path]::GetFullPath($SourceUser)
    $SharedUser = [IO.Path]::GetFullPath($SharedUser)
    $packagePath = [IO.Path]::GetFullPath($PSScriptRoot)
    Assert-RealDirectory $packagePath
    Assert-RealDirectory $SourceUser
    Assert-RealDirectory $SharedUser
    foreach ($dataRoot in @($SourceUser, $SharedUser)) {
        if ((Test-SameOrChild $packagePath $dataRoot) -or (Test-SameOrChild $dataRoot $packagePath)) {
            throw 'The new package must be in a separate folder from the old user and shared-data folders.'
        }
    }
    $exePath = Join-Path $packagePath 'lichii.exe'
    Assert-NoReparsePath $exePath
    $exe = Get-ExistingItem $exePath
    if ($null -eq $exe -or $exe.PSIsContainer) { throw 'Place this installer beside the new package lichii.exe.' }
    Assert-EmptyDestination
    foreach ($part in $sharedParts) { Assert-RealDirectory (Join-Path $SharedUser $part) }
    $sourceConfig = Join-Path $SourceUser 'config'
    Assert-RealDirectory $sourceConfig
    $sourceIni = Join-Path $sourceConfig 'qt-config.ini'
    Assert-NoReparsePath $sourceIni
    $iniItem = Get-ExistingItem $sourceIni
    if ($null -eq $iniItem -or $iniItem.PSIsContainer -or $iniItem.Length -eq 0) {
        throw 'The selected old user folder has no usable config\qt-config.ini.'
    }
    $sourceText = [IO.File]::ReadAllText($sourceIni)
    $language = Get-IniValue $sourceText 'UI' 'Paths\language'
    if (-not $language.found) { throw 'The selected old configuration has no UI language value; its language cannot be preserved automatically.' }
    # Explicit data paths must agree with the shared folders, so copied settings cannot redirect saves.
    foreach ($entry in @(@{key='nand_directory';part='nand'}, @{key='sdmc_directory';part='sdmc'},
                         @{key='load_directory';part='load'}, @{key='save_directory';part='nand'})) {
        $configured = Get-IniValue $sourceText 'Data%20Storage' $entry.key
        if ($configured.found -and -not [string]::IsNullOrWhiteSpace($configured.value)) {
            $actual = [IO.Path]::GetFullPath($configured.value.Trim().Trim('"')).TrimEnd('\')
            $expected = [IO.Path]::GetFullPath((Join-Path $SharedUser $entry.part)).TrimEnd('\')
            if (-not $actual.Equals($expected, [StringComparison]::OrdinalIgnoreCase)) {
                throw ('The old configuration uses a different ' + $entry.key + '. Select the matching shared-data folder before importing.')
            }
        }
    }
    Write-Host 'Checking the original settings and local runtime assets...'
    foreach ($part in $copyParts) {
        $partPath = Join-Path $SourceUser $part
        if ($null -eq (Get-ExistingItem $partPath)) { $missingParts.Add($part); continue }
        Add-CopyTree $partPath $part
        $copiedParts.Add($part)
    }

    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ')
    $stageRoot = Join-Path $packagePath ('settings-stage-' + $stamp + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    $stageUser = Join-Path $stageRoot 'user'
    Assert-NoReparsePath $stageRoot
    [IO.Directory]::CreateDirectory($stageUser) | Out-Null
    Write-Host ('Copying ' + $files.Count + ' local settings and runtime files into the new package...')
    foreach ($relative in $directories) { [IO.Directory]::CreateDirectory((Join-Path $stageUser $relative)) | Out-Null }
    foreach ($file in $files) {
        Assert-NoReparsePath $file.source_path
        $stagedFile = Join-Path $stageUser $file.relative_path
        [IO.File]::Copy($file.source_path, $stagedFile, $false)
        if ((Get-FileHash -LiteralPath $stagedFile -Algorithm SHA256).Hash -ne $file.source_sha256) {
            throw ('Source changed or staging verification failed: ' + $file.relative_path)
        }
    }
    $stagedIni = Join-Path $stageUser 'config\qt-config.ini'
    $text = [IO.File]::ReadAllText($stagedIni)
    $patchGroups = @(
        @{section='Renderer';settings=[ordered]@{'render_thread'='false';'render_thread\default'='false';'render_thread_default_migrated'='true'}},
        @{section='UI';settings=[ordered]@{'enable_gamemode'='false';'enable_gamemode\default'='false';'Paths\language\default'='false'}}
    )
    $normalizedKeys = New-Object 'System.Collections.Generic.List[string]'
    $changedKeys = New-Object 'System.Collections.Generic.List[string]'
    foreach ($group in $patchGroups) {
        foreach ($key in $group.settings.Keys) {
            $keyName = $group.section + '/' + $key
            $normalizedKeys.Add($keyName)
            $prior = Get-IniValue $text $group.section $key
            if (-not $prior.found -or $prior.value -cne $group.settings[$key]) { $changedKeys.Add($keyName) }
        }
        $text = Set-IniSectionValues $text $group.section $group.settings
    }
    [IO.File]::WriteAllText($stagedIni, $text, $utf8)
    $stagedLanguage = Get-IniValue $text 'UI' 'Paths\language'
    if (-not $stagedLanguage.found -or $stagedLanguage.value -cne $language.value) { throw 'The UI language did not survive staging unchanged.' }
    foreach ($file in $files) {
        $file.installed_sha256 = (Get-FileHash -LiteralPath (Join-Path $stageUser $file.relative_path) -Algorithm SHA256).Hash
    }

    Assert-NoEmulatorRunning
    Assert-EmptyDestination
    foreach ($part in $sharedParts) { Assert-RealDirectory (Join-Path $SharedUser $part) }
    # Only the empty destination receives files. File.Copy(false) never overwrites an existing file.
    [IO.Directory]::CreateDirectory($targetUser) | Out-Null
    foreach ($relative in $directories) {
        $destination = Join-Path $targetUser $relative
        Assert-NoReparsePath $destination
        [IO.Directory]::CreateDirectory($destination) | Out-Null
    }
    foreach ($file in $files) {
        $destination = Join-Path $targetUser $file.relative_path
        Assert-NoReparsePath $destination
        [IO.File]::Copy((Join-Path $stageUser $file.relative_path), $destination, $false)
        if ((Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -ne $file.installed_sha256) {
            throw ('Destination verification failed: ' + $file.relative_path)
        }
    }
    $junctions = New-Object 'System.Collections.Generic.List[object]'
    foreach ($part in $sharedParts) {
        $linkPath = Join-Path $targetUser $part
        $sharedPath = Join-Path $SharedUser $part
        if ($null -ne (Get-ExistingItem $linkPath)) { throw ('A data path appeared during installation and will not be replaced: ' + $part) }
        New-Item -ItemType Junction -Path $linkPath -Target $sharedPath | Out-Null
        $link = Get-Item -LiteralPath $linkPath -Force
        $targets = @($link.Target)
        if ($link.LinkType -ne 'Junction' -or $targets.Count -ne 1 -or
            -not ([IO.Path]::GetFullPath([string]$targets[0]).TrimEnd('\')).Equals(
                [IO.Path]::GetFullPath($sharedPath).TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase)) {
            throw ('Could not verify the new shared-data junction: ' + $part)
        }
        $junctions.Add([pscustomobject]@{name=$part;target=$sharedPath})
    }
    $runtimeCopies = @($runtimeParts | Where-Object { $copiedParts.Contains($_) } | ForEach-Object {
        $partName = $_
        [pscustomobject]@{folder=$partName;files=@($files | Where-Object { $_.relative_path.StartsWith($partName + '\', [StringComparison]::OrdinalIgnoreCase) }).Count;source='local_old_user_only'}
    })
    $report = [ordered]@{
        completed=$true;completed_utc=[DateTime]::UtcNow.ToString('o')
        source_user=$SourceUser;destination_user=$targetUser
        executable_sha256=(Get-FileHash -LiteralPath $exePath -Algorithm SHA256).Hash
        file_count=$files.Count;directories=$directories.ToArray();copied_parts=$copiedParts.ToArray();absent_optional_parts=$missingParts.ToArray()
        normalized_keys=$normalizedKeys.ToArray();changed_keys=$changedKeys.ToArray()
        ui_language='Original source value preserved; default marker made explicit.'
        per_game_overrides='Copied unchanged, including every use_global flag.'
        runtime_asset_copies=$runtimeCopies
        shared_junctions=$junctions.ToArray();files=$files.ToArray()
        notes=@('Original source and shared data were not modified.',
                'Runtime assets were copied locally from the old user folder; nothing was uploaded.',
                'No emulator was started and no program files, game files, caches, logs, NAND, SDMC or keys were copied.',
                'Existing custom paths outside user/config were preserved as configured.',
                'The fixed settings reproduce the observed old configuration; this is not proof that the game crash is resolved.')
    }
    $reportTemporary = Join-Path $targetUser ('settings-import-report-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    [IO.File]::WriteAllText($reportTemporary, (ConvertTo-Json -InputObject $report -Depth 8), $utf8)
    [IO.File]::Move($reportTemporary, $completionPath)
    try {
        Assert-NoReparsePath $stageRoot
        # This folder was created by this invocation and contains only the verified staging copy.
        [IO.Directory]::Delete($stageRoot, $true)
        $stageRoot = $null
    } catch { Write-Warning ('Setup succeeded; the staging folder could not be removed: ' + $stageRoot) }
    Write-Host ('Settings imported: ' + $files.Count + ' files; shared data remains in its original folders.') -ForegroundColor Green
    Write-Host ('Migration report: ' + $completionPath)
    Write-Host 'The installer has not started Lichii. Use lichii.exe in this package for later launches.'
    exit 0
} catch {
    Write-Host ('SETUP STOPPED: ' + $_.Exception.Message) -ForegroundColor Red
    if ($stageRoot) { Write-Host ('Staging evidence remains at: ' + $stageRoot) }
    Write-Host 'Original settings and shared data were not renamed or deleted. No emulator was started.'
    Write-Host 'If a partial user folder was created in this package, extract a fresh package to a new folder before retrying.'
    exit 1
}
