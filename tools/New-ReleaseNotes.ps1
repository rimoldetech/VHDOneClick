# Builds release notes from git history since the previous tag, and merges
# them into a release body someone may already have written by hand.
# Used by .github/workflows/release.yml. Run from the repo root.
#
#   pwsh tools/New-ReleaseNotes.ps1 -Tag v2.0.0 -OutFile notes.md [-Signed] [-HashFile SHA256SUMS.txt] [-ExistingFile body.md]
#
# The generated part sits between two HTML comment markers. With
# -ExistingFile, the output is that body with its old generated block
# replaced, or with the block added at the end. Rerunning the release
# workflow on the same tag therefore replaces the notes instead of stacking
# copies, and anything typed into the release by hand stays.

param(
    [string]$Tag,
    [string]$OutFile = 'release-notes.md',
    [string]$Repository = $(if ($env:GITHUB_REPOSITORY) { $env:GITHUB_REPOSITORY } else { 'rimoldetech/VHDOneClick' }),
    [switch]$Signed,
    [string]$HashFile,
    [string]$ExistingFile
)

$script:NotesStart = '<!-- auto-notes:start -->'
$script:NotesEnd = '<!-- auto-notes:end -->'

function Test-PreReleaseTag {
    # Any suffix after X.Y.Z (-rc1, -beta2, -alpha1, -pre) is a pre-release.
    param([string]$Name)
    return ($Name -match '^v?\d+\.\d+\.\d+-')
}

function Split-ChangeEntries {
    # changes.md as a list of entries, each starting at a "YYYY.MM.DD" line.
    param([string]$Text)
    $entries = New-Object System.Collections.Generic.List[object]
    $cur = $null
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^(?<d>\d{4}\.\d{2}\.\d{2})\b') {
            if ($cur) { $entries.Add($cur) }
            $cur = [pscustomobject]@{ Heading = $line.Trim(); Date = $Matches['d']; Lines = New-Object System.Collections.Generic.List[string] }
        }
        if ($cur) { $cur.Lines.Add($line) }
    }
    if ($cur) { $entries.Add($cur) }
    return , $entries
}

function Get-NewChangeEntries {
    # The changes.md entries this release adds: those whose heading line is
    # not in the previous tag's changes.md. When the previous tag has no
    # changes.md, those dated after PreviousDate (YYYY.MM.DD).
    param([string]$Current, [string]$Previous, [string]$PreviousDate)
    $cur = Split-ChangeEntries $Current
    $keep = @()
    if ($Previous) {
        $old = @((Split-ChangeEntries $Previous) | ForEach-Object { $_.Heading })
        $keep = @($cur | Where-Object { $old -notcontains $_.Heading })
    } elseif ($PreviousDate) {
        $keep = @($cur | Where-Object { [string]::CompareOrdinal($_.Date, $PreviousDate) -gt 0 })
    } else {
        $keep = @($cur | Select-Object -First 1)
    }
    return ((@($keep | ForEach-Object { ($_.Lines -join "`n").TrimEnd() }) -join "`n`n").Trim())
}

function Merge-ReleaseNotes {
    # Existing body with its generated block replaced by Generated, or with
    # Generated added at the end when it has none.
    param([string]$Existing, [string]$Generated)
    $block = $script:NotesStart + "`n" + $Generated.Trim() + "`n" + $script:NotesEnd
    if (-not $Existing -or -not $Existing.Trim()) { return ($block + "`n") }
    $s = $Existing.IndexOf($script:NotesStart)
    $e = $Existing.IndexOf($script:NotesEnd)
    if ($s -ge 0 -and $e -gt $s) {
        $before = $Existing.Substring(0, $s)
        $after = $Existing.Substring($e + $script:NotesEnd.Length)
        return ($before + $block + $after)
    }
    return ($Existing.TrimEnd() + "`n`n" + $block + "`n")
}

function Get-PreviousTag {
    # Tags arrive newest first. Takes the first tag below the current one.
    # A stable tag skips pre-release tags, so v2.0.0 compares against v1.2.0,
    # not v2.0.0-rc2. If the current tag is not in the list, takes the first
    # other tag.
    param(
        [string[]]$SortedTags,
        [string]$Current
    )
    $stable = -not (Test-PreReleaseTag $Current)
    $tags = @($SortedTags | Where-Object { $_ })
    $idx = [array]::IndexOf($tags, $Current)
    $start = 0
    if ($idx -ge 0) { $start = $idx + 1 }
    for ($i = $start; $i -lt $tags.Count; $i++) {
        $t = $tags[$i]
        if ($t -eq $Current) { continue }
        if ($stable -and (Test-PreReleaseTag $t)) { continue }
        return $t
    }
    return $null
}

function Get-CommitCategory {
    param([string]$Subject)
    if ($Subject -match '^(?<type>[a-zA-Z]+)(\([^)]*\))?!?:\s*') {
        switch ($Matches['type'].ToLowerInvariant()) {
            'security' { return 'Security' }
            'fix'      { return 'Fixes' }
            'feat'     { return 'Features' }
            'perf'     { return 'Performance' }
            'docs'     { return 'Drop' }
            'ci'       { return 'Drop' }
            'chore'    { return 'Drop' }
        }
    }
    return 'Other'
}

function ConvertTo-ReleaseNotes {
    # Commits: objects with Hash and Subject.
    param(
        [object[]]$Commits,
        [string]$Tag,
        [string]$PreviousTag,
        [string]$Repository,
        [bool]$Signed,
        [string[]]$HashLines,
        [string]$Summary
    )
    $order = @('Security', 'Fixes', 'Features', 'Performance', 'Other')
    $groups = @{}
    $dropped = New-Object System.Collections.Generic.List[object]
    foreach ($c in $Commits) {
        $cat = Get-CommitCategory $c.Subject
        if ($cat -eq 'Drop') { $dropped.Add($c); continue }
        if (-not $groups.ContainsKey($cat)) { $groups[$cat] = New-Object System.Collections.Generic.List[object] }
        $groups[$cat].Add($c)
    }
    if ($groups.Count -eq 0 -and $dropped.Count -gt 0) {
        $groups['Other'] = $dropped
    }

    $sb = New-Object System.Text.StringBuilder
    if ($PreviousTag) {
        [void]$sb.AppendLine("Changes since $PreviousTag.")
    } else {
        [void]$sb.AppendLine('First release. Changes cover the full history.')
    }
    [void]$sb.AppendLine()
    if ($Summary) {
        [void]$sb.AppendLine('### Summary (changes.md)')
        [void]$sb.AppendLine()
        [void]$sb.AppendLine($Summary)
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('### Commits')
        [void]$sb.AppendLine()
    }
    foreach ($h in $order) {
        if (-not $groups.ContainsKey($h)) { continue }
        [void]$sb.AppendLine("### $h")
        [void]$sb.AppendLine()
        foreach ($c in $groups[$h]) { [void]$sb.AppendLine(('- {0} ({1})' -f $c.Subject, $c.Hash)) }
        [void]$sb.AppendLine()
    }
    if ($groups.Count -eq 0) {
        [void]$sb.AppendLine('No commits in range.')
        [void]$sb.AppendLine()
    }

    if (-not $Signed) {
        [void]$sb.AppendLine('**This build is unsigned.** Windows SmartScreen and Defender may warn. Check the SHA-256 below, or use VHDOneClick-Entrypoint.bat and VHDOneClick-Main.ps1 (also in VHDOneClick-scripts.zip) instead.')
        [void]$sb.AppendLine()
    }
    if ($HashLines) {
        [void]$sb.AppendLine('### SHA-256')
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('```')
        foreach ($l in $HashLines) { [void]$sb.AppendLine($l) }
        [void]$sb.AppendLine('```')
        [void]$sb.AppendLine()
    }
    if ($PreviousTag) {
        [void]$sb.AppendLine(('Full diff: https://github.com/{0}/compare/{1}...{2}' -f $Repository, $PreviousTag, $Tag))
    }
    [void]$sb.AppendLine(('Source for this release (GPL-3.0): https://github.com/{0}/tree/{1}' -f $Repository, $Tag))
    return $sb.ToString()
}

function Invoke-ReleaseNotes {
    if (-not $Tag) { throw 'Pass -Tag.' }
    # versionsort.suffix makes v2.0.0-rc1 sort below v2.0.0.
    $tags = @(& git -c 'versionsort.suffix=-' tag --sort=-v:refname)
    if ($LASTEXITCODE -ne 0) { throw 'git tag failed.' }
    $prev = Get-PreviousTag -SortedTags $tags -Current $Tag
    if ($prev) { $range = "$prev..$Tag" } else { $range = $Tag }
    $raw = @(& git log $range --no-merges '--pretty=format:%h%x09%s')
    if ($LASTEXITCODE -ne 0) { throw "git log $range failed." }
    $commits = @($raw | Where-Object { $_ } | ForEach-Object {
        $parts = $_.Split("`t", 2)
        [pscustomobject]@{ Hash = $parts[0]; Subject = $parts[1] }
    })
    $hashLines = @()
    if ($HashFile -and (Test-Path -LiteralPath $HashFile)) { $hashLines = @(Get-Content -LiteralPath $HashFile) }

    # changes.md entries added since the previous tag, read from the tags
    # themselves, not the working tree.
    $curText = (@(& git show "$($Tag):changes.md" 2>$null) -join "`n")
    $prevText = ''
    $prevDate = ''
    if ($prev) {
        $prevText = (@(& git show "$($prev):changes.md" 2>$null) -join "`n")
        $prevDate = (& git log -1 --format=%cd --date=format:%Y.%m.%d $prev 2>$null)
    }
    $global:LASTEXITCODE = 0
    $summary = ''
    if ($curText) { $summary = Get-NewChangeEntries -Current $curText -Previous $prevText -PreviousDate $prevDate }

    $notes = ConvertTo-ReleaseNotes -Commits $commits -Tag $Tag -PreviousTag $prev -Repository $Repository -Signed ([bool]$Signed) -HashLines $hashLines -Summary $summary
    if ($ExistingFile) {
        $existing = ''
        if (Test-Path -LiteralPath $ExistingFile) { $existing = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $ExistingFile).Path) }
        $notes = Merge-ReleaseNotes -Existing $existing -Generated $notes
    }
    [IO.File]::WriteAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile), $notes)
    Write-Output ("Previous tag: " + $(if ($prev) { $prev } else { '(none)' }))
    Write-Output ("Commits: " + $commits.Count)
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-ReleaseNotes }
