# Pester 5 unit tests for the pure functions in VHDOneClick-Main.ps1.
# Run on Windows (SID and path functions use Windows-only .NET APIs):
#   Invoke-Pester -Path tests

BeforeAll {
    . (Join-Path $PSScriptRoot '..\VHDOneClick-Main.ps1')
}

Describe 'Get-BaseFolder' {
    It 'uses the script root when it is set' {
        Get-BaseFolder -ScriptRoot 'D:\Images' -ProcessPath 'C:\Tools\VHDOneClick.exe' | Should -Be 'D:\Images'
    }
    It 'falls back to the exe folder when the script root is empty (PS2EXE)' {
        Get-BaseFolder -ScriptRoot '' -ProcessPath 'C:\Tools\VHDOneClick.exe' | Should -Be 'C:\Tools'
    }
    It 'falls back to the current process when nothing is passed' {
        $expected = [IO.Path]::GetDirectoryName([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
        Get-BaseFolder -ScriptRoot '' | Should -Be $expected
    }
}

Describe 'Image names' {
    It 'keeps the parent format for the diff' {
        Get-DiffPath 'D:\img\backup.vhdx' | Should -Be 'D:\img\backup.diff.vhdx'
        Get-DiffPath 'D:\img\backup.vhd'  | Should -Be 'D:\img\backup.diff.vhd'
    }
    It 'treats diffs as non-images' {
        Test-IsImageName 'backup.diff.vhdx' | Should -BeFalse
        Test-IsImageName 'backup.DIFF.VHD'  | Should -BeFalse
        Test-IsImageName 'backup.vhdx'      | Should -BeTrue
        Test-IsImageName 'backup.vhd'       | Should -BeTrue
        Test-IsImageName 'backup.iso'       | Should -BeFalse
    }
    It 'finds candidates in a folder and skips diffs' {
        foreach ($n in 'a.vhdx', 'a.diff.vhdx', 'b.vhd', 'b.diff.vhd', 'notes.txt') {
            Set-Content -LiteralPath (Join-Path $TestDrive $n) -Value 'x'
        }
        $names = @(Get-ImageCandidates $TestDrive | ForEach-Object { $_.Name })
        $names | Should -Be @('a.vhdx', 'b.vhd')
    }
}

Describe 'Select-TargetVolume' {
    It 'prefers the Windows volume over a bigger data volume' {
        $v = @(
            [pscustomobject]@{ Letter = 'E'; Size = 2TB;   HasSystem32 = $false; HasUsers = $false },
            [pscustomobject]@{ Letter = 'F'; Size = 200GB; HasSystem32 = $true;  HasUsers = $true }
        )
        (Select-TargetVolume $v).Volume.Letter | Should -Be 'F'
    }
    It 'falls back to a volume with Users' {
        $v = @(
            [pscustomobject]@{ Letter = 'E'; Size = 2TB;   HasSystem32 = $false; HasUsers = $false },
            [pscustomobject]@{ Letter = 'F'; Size = 200GB; HasSystem32 = $false; HasUsers = $true }
        )
        (Select-TargetVolume $v).Volume.Letter | Should -Be 'F'
    }
    It 'falls back to the largest' {
        $v = @(
            [pscustomobject]@{ Letter = 'E'; Size = 2TB;   HasSystem32 = $false; HasUsers = $false },
            [pscustomobject]@{ Letter = 'F'; Size = 200GB; HasSystem32 = $false; HasUsers = $false }
        )
        (Select-TargetVolume $v).Volume.Letter | Should -Be 'E'
    }
    It 'returns null for no volumes' {
        Select-TargetVolume @() | Should -BeNullOrEmpty
    }
}

Describe 'SID selection' {
    It 'uses the override first' {
        (Select-TargetSid -OverrideSid 'S-1-5-21-1-2-3-1001' -ExplorerSids @('S-1-5-21-9-9-9-1001') -CurrentSid 'S-1-5-21-9-9-9-500').Sid |
            Should -Be 'S-1-5-21-1-2-3-1001'
    }
    It 'uses the explorer owner next' {
        $r = Select-TargetSid -ExplorerSids @('S-1-5-21-9-9-9-1001') -CurrentSid 'S-1-5-21-9-9-9-500'
        $r.Sid | Should -Be 'S-1-5-21-9-9-9-1001'
        $r.Source | Should -Be 'explorer.exe owner'
    }
    It 'falls back to the current token' {
        (Select-TargetSid -ExplorerSids @() -CurrentSid 'S-1-5-21-9-9-9-500').Sid | Should -Be 'S-1-5-21-9-9-9-500'
    }
    It 'Get-TargetSid reads explorer owners through the mockable helper' {
        Mock Get-ExplorerOwnerSids { 'S-1-5-21-4-4-4-1001' }
        (Get-TargetSid).Sid | Should -Be 'S-1-5-21-4-4-4-1001'
    }
    It 'Get-TargetSid skips explorer lookup when overridden' {
        Mock Get-ExplorerOwnerSids { throw 'should not be called' }
        (Get-TargetSid -OverrideSid 'S-1-5-21-1-1-1-1001').Sid | Should -Be 'S-1-5-21-1-1-1-1001'
    }
    It 'validates SID strings' {
        Test-SidString 'S-1-5-21-2622925689-1543212673-3818942365-1001' | Should -BeTrue
        Test-SidString 'S-1-5-32-545' | Should -BeTrue
        Test-SidString 'S-1-5-21;calc' | Should -BeFalse
        Test-SidString 'nathan' | Should -BeFalse
    }
    It 'builds icacls grant arguments' {
        Get-GrantArguments -Sids @('S-1-5-21-1-2-3-1001', 'S-1-5-32-545') -Access 'M' |
            Should -Be @('*S-1-5-21-1-2-3-1001:(OI)(CI)M', '*S-1-5-32-545:(OI)(CI)M')
    }
}

Describe 'Path guard' {
    It 'accepts paths on the mounted drive' {
        Test-PathOnDrive 'G:\Users\pawna' 'G' | Should -BeTrue
        Test-PathOnDrive 'g:\Users' 'G' | Should -BeTrue
    }
    It 'rejects host and UNC paths' {
        Test-PathOnDrive 'C:\Users\pawna' 'G' | Should -BeFalse
        Test-PathOnDrive '\\?\C:\Users' 'G' | Should -BeFalse
        Test-PathOnDrive '\\server\share' 'G' | Should -BeFalse
        Test-PathOnDrive '' 'G' | Should -BeFalse
    }
    It 'Invoke-Icacls refuses host paths before running anything' {
        Mock Invoke-Native { throw 'icacls must not run' }
        { Invoke-Icacls -Path 'C:\Users\nathan' -Grants @('*S-1-5-21-1-2-3-1001:(OI)(CI)F') -DriveLetter 'G' } |
            Should -Throw '*outside the mounted volume*'
    }
}

Describe 'diskpart and icacls parsing' {
    It 'parses partition sizes including TB' {
        $lines = @(
            '  Partition ###  Type              Size     Offset',
            '  -------------  ----------------  -------  -------',
            '  Partition 1    System             100 MB  1024 KB',
            '  Partition 2    Reserved            16 MB   101 MB',
            '  Partition 3    Primary           1863 GB   117 MB',
            '  Partition 4    Primary              2 TB  1863 GB'
        )
        $p = @(ConvertFrom-DiskPartPartitionList $lines)
        $p.Count | Should -Be 4
        ($p | Where-Object Num -eq 4).Bytes | Should -Be (2 * 1TB)
        ($p | Where-Object Type -eq 'Primary' | Sort-Object Bytes -Descending | Select-Object -First 1).Num | Should -Be 4
    }
    It 'reads the icacls failure count' {
        Get-IcaclsFailureCount @('G:\x: Access is denied.', 'Successfully processed 10 files; Failed processing 3 files') | Should -Be 3
        Get-IcaclsFailureCount @('Successfully processed 10 files; Failed processing 0 files') | Should -Be 0
        Get-IcaclsFailureCount @('Erfolgreich verarbeitet: 10 Dateien') | Should -Be -1
    }
    It 'keeps only error lines' {
        $e = Get-IcaclsErrorLines @('G:\x: Access is denied.', '', 'Successfully processed 1 files; Failed processing 1 files')
        $e | Should -Be @('G:\x: Access is denied.')
    }
}

Describe 'State marker' {
    It 'round-trips through JSON and reports completion per SID' {
        $m = New-Marker -Version '2.0.0' -ParentSize 1234 -ParentLastWriteUtc ([datetime]'2026-01-01T00:00:00Z')
        $m = Set-MarkerGrant -Marker $m -Sid 'S-1-5-21-1-2-3-1001' -Access 'F' -Complete $true -Failures 0 -Machine 'BENCH' -When (Get-Date)
        $back = ConvertFrom-MarkerJson (ConvertTo-MarkerJson $m)
        $back.parentSize | Should -Be 1234
        Test-MarkerComplete -Marker $back -Sids @('S-1-5-21-1-2-3-1001') -Access 'F' | Should -BeTrue
        Test-MarkerComplete -Marker $back -Sids @('S-1-5-21-1-2-3-1001') -Access 'M' | Should -BeFalse
        Test-MarkerComplete -Marker $back -Sids @('S-1-5-21-9-9-9-1001') -Access 'F' | Should -BeFalse
        Test-MarkerComplete -Marker $back -Sids @('S-1-5-21-1-2-3-1001', 'S-1-5-32-545') -Access 'F' | Should -BeFalse
    }
    It 'keeps earlier users when a new one is added (diff carried to another machine)' {
        $m = New-Marker -Version '2.0.0' -ParentSize 1 -ParentLastWriteUtc (Get-Date)
        $m = Set-MarkerGrant -Marker $m -Sid 'S-1-5-21-1-1-1-1001' -Access 'F' -Complete $true -Failures 0 -Machine 'A' -When (Get-Date)
        $m = Set-MarkerGrant -Marker $m -Sid 'S-1-5-21-2-2-2-1001' -Access 'F' -Complete $true -Failures 0 -Machine 'B' -When (Get-Date)
        $back = ConvertFrom-MarkerJson (ConvertTo-MarkerJson $m)
        @($back.grants).Count | Should -Be 2
    }
    It 'an incomplete run is not complete' {
        $m = New-Marker -Version '2.0.0' -ParentSize 1 -ParentLastWriteUtc (Get-Date)
        $m = Set-MarkerGrant -Marker $m -Sid 'S-1-5-21-1-1-1-1001' -Access 'F' -Complete $false -Failures 4 -Machine 'A' -When (Get-Date)
        Test-MarkerComplete -Marker (ConvertFrom-MarkerJson (ConvertTo-MarkerJson $m)) -Sids @('S-1-5-21-1-1-1-1001') -Access 'F' | Should -BeFalse
    }
    It 'ignores garbage and wrong schemas' {
        ConvertFrom-MarkerJson 'not json' | Should -BeNullOrEmpty
        ConvertFrom-MarkerJson '{"schema":99,"grants":[]}' | Should -BeNullOrEmpty
        $m = ConvertFrom-MarkerJson '{"schema":1,"grants":[{"sid":"bogus","access":"F","complete":true}]}'
        @($m.grants).Count | Should -Be 0
    }
    It 'writes a hidden file and can overwrite it' {
        $m = New-Marker -Version '2.0.0' -ParentSize 1 -ParentLastWriteUtc (Get-Date)
        Write-Marker -Root $TestDrive -Marker $m | Should -BeTrue
        $path = Join-Path $TestDrive '.vhdoneclick.json'
        ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::Hidden) | Should -Be ([IO.FileAttributes]::Hidden)
        ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::System) | Should -Be 0
        $m = Set-MarkerGrant -Marker $m -Sid 'S-1-5-21-1-1-1-1001' -Access 'F' -Complete $true -Failures 0 -Machine 'A' -When (Get-Date)
        Write-Marker -Root $TestDrive -Marker $m | Should -BeTrue
        Test-MarkerComplete -Marker (Read-Marker -Root $TestDrive) -Sids @('S-1-5-21-1-1-1-1001') -Access 'F' | Should -BeTrue
    }
}

Describe 'Log rotation' {
    It 'removes everything beyond the newest 10' {
        $now = Get-Date
        $files = 1..13 | ForEach-Object {
            [pscustomobject]@{ Name = "log$_"; LastWriteTimeUtc = $now.AddMinutes(-$_) }
        }
        $gone = @(Get-LogsToRemove -Files $files -Keep 10)
        $gone.Count | Should -Be 3
        ($gone | ForEach-Object Name) | Should -Be @('log11', 'log12', 'log13')
    }
    It 'removes nothing when under the limit' {
        @(Get-LogsToRemove -Files @([pscustomobject]@{ Name = 'a'; LastWriteTimeUtc = Get-Date }) -Keep 10).Count | Should -Be 0
    }
    It 'writes logs next to the image and rotates them' {
        $img = Join-Path $TestDrive 'disk.vhdx'
        Set-Content -LiteralPath $img -Value 'x'
        $folder = Join-Path $TestDrive 'VHDOneClick-logs'
        $null = New-Item -ItemType Directory -Path $folder -Force
        1..12 | ForEach-Object {
            $f = Join-Path $folder ('disk-2026010{0:D2}-000000.log' -f $_)
            Set-Content -LiteralPath $f -Value 'old'
            (Get-Item -LiteralPath $f).LastWriteTimeUtc = (Get-Date).AddDays(-$_)
        }
        $script:LogFile = $null
        Initialize-Log $img
        $script:LogFile | Should -Match 'VHDOneClick-logs'
        @(Get-ChildItem -LiteralPath $folder -Filter 'disk-*.log').Count | Should -Be 10
        $script:LogFile = $null
    }
}

Describe 'Version helpers' {
    It 'turns a tag version into a four-part file version' {
        Get-ReleaseVersionNumber '2.0.0' | Should -Be '2.0.0.0'
        Get-ReleaseVersionNumber '2.1.0-rc1' | Should -Be '2.1.0.0'
        Get-ReleaseVersionNumber '2.0.0-dev' | Should -Be '2.0.0.0'
    }
}

Describe 'Release notes' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\tools\New-ReleaseNotes.ps1')
    }
    It 'picks the previous stable tag for a stable release' {
        Get-PreviousTag -SortedTags @('v2.0.0', 'v2.0.0-rc2', 'v2.0.0-rc1', 'v1.2.0', 'v1.1.0') -Current 'v2.0.0' | Should -Be 'v1.2.0'
    }
    It 'treats any suffix as a pre-release' {
        Test-PreReleaseTag 'v2.1.0-alpha1' | Should -BeTrue
        Test-PreReleaseTag 'v2.1.0-pre' | Should -BeTrue
        Test-PreReleaseTag 'v2.1.0' | Should -BeFalse
    }
    It 'puts generated notes between markers and replaces only that block on a rerun' {
        $first = Merge-ReleaseNotes -Existing 'Hand-written intro.' -Generated 'Generated one'
        $first | Should -Match 'Hand-written intro\.'
        $first | Should -Match ([regex]::Escape('<!-- auto-notes:start -->'))
        $second = Merge-ReleaseNotes -Existing $first -Generated 'Generated two'
        $second | Should -Match 'Hand-written intro\.'
        $second | Should -Match 'Generated two'
        $second | Should -Not -Match 'Generated one'
        ([regex]::Matches($second, 'auto-notes:start')).Count | Should -Be 1
        Merge-ReleaseNotes -Existing '' -Generated 'Only' | Should -Match 'Only'
    }
    It 'summarizes only the changes.md entries this release adds' {
        $cur = "# Changes`n`n2026.12.06 - Bug fixes`n`n* b`n`n2026.12.02 - Big one`n`n* a`n`n2026.04.27 - Initial`n`n* old"
        $prev = "# Changes`n`n2026.04.27 - Initial`n`n* old"
        $n = Get-NewChangeEntries -Current $cur -Previous $prev
        $n | Should -Match 'Bug fixes'
        $n | Should -Match 'Big one'
        $n | Should -Not -Match 'Initial'
        $byDate = Get-NewChangeEntries -Current $cur -Previous '' -PreviousDate '2026.04.27'
        $byDate | Should -Match 'Big one'
        $byDate | Should -Not -Match 'Initial'
    }
    It 'lets a pre-release compare against the previous pre-release' {
        Get-PreviousTag -SortedTags @('v2.0.0-rc2', 'v2.0.0-rc1', 'v1.2.0') -Current 'v2.0.0-rc2' | Should -Be 'v2.0.0-rc1'
    }
    It 'returns null on the first tag' {
        Get-PreviousTag -SortedTags @('v1.0.0') -Current 'v1.0.0' | Should -BeNullOrEmpty
    }
    It 'groups commits and drops docs/ci/chore' {
        $commits = @(
            [pscustomobject]@{ Hash = 'a1'; Subject = 'fix: grant user SID' },
            [pscustomobject]@{ Hash = 'b2'; Subject = 'security(perm): pass /L' },
            [pscustomobject]@{ Hash = 'c3'; Subject = 'docs: readme' },
            [pscustomobject]@{ Hash = 'd4'; Subject = 'Refactor drive mounting' }
        )
        $n = ConvertTo-ReleaseNotes -Commits $commits -Tag 'v2.0.0' -PreviousTag 'v1.2.0' -Repository 'o/r' -Signed $true
        $n | Should -Match '### Fixes'
        $n | Should -Match '### Security'
        $n | Should -Match '### Other'
        $n | Should -Not -Match 'docs: readme'
        $n | Should -Match 'compare/v1.2.0...v2.0.0'
        $n | Should -Not -Match 'unsigned'
    }
    It 'keeps dropped types when they are all there is' {
        $n = ConvertTo-ReleaseNotes -Commits @([pscustomobject]@{ Hash = 'c3'; Subject = 'docs: readme' }) -Tag 'v2.0.1' -PreviousTag 'v2.0.0' -Repository 'o/r' -Signed $false
        $n | Should -Match 'docs: readme'
        $n | Should -Match 'unsigned'
    }
}

Describe 'Long paths' {
    It 'prefixes only long local paths' {
        ConvertTo-LongPath 'G:\Users\pawna' | Should -Be 'G:\Users\pawna'
        $long = 'G:\' + ('a' * 250)
        ConvertTo-LongPath $long | Should -Be ('\\?\' + $long)
        ConvertTo-LongPath ('\\?\' + $long) | Should -Be ('\\?\' + $long)
        ConvertTo-LongPath '\\server\share' | Should -Be '\\server\share'
    }
    It 'strips the prefix, but not from UNC' {
        ConvertFrom-LongPath '\\?\G:\Users' | Should -Be 'G:\Users'
        ConvertFrom-LongPath '\\?\UNC\srv\share' | Should -Be '\\?\UNC\srv\share'
        ConvertFrom-LongPath 'G:\Users' | Should -Be 'G:\Users'
    }
    It 'path guard understands the prefix and long paths' {
        Test-PathOnDrive '\\?\G:\Users\x' 'G' | Should -BeTrue
        Test-PathOnDrive ('G:\' + ('a' * 300)) 'G' | Should -BeTrue
        Test-PathOnDrive '\\?\UNC\server\share' 'G' | Should -BeFalse
        Test-PathOnDrive 'G:\Users\..\..\x' 'G' | Should -BeFalse
        Test-PathOnDrive 'G:/Users' 'G' | Should -BeFalse
    }
}

Describe 'Reparse tags' {
    It 'treats name surrogates as links' {
        Test-NameSurrogateTag 0xA0000003 | Should -BeTrue    # junction and volume mount point
        Test-NameSurrogateTag 0xA000000C | Should -BeTrue    # symlink
        Test-NameSurrogateTag 0xA000001D | Should -BeTrue    # WSL symlink
    }
    It 'treats cloud placeholders and app aliases as real entries' {
        Test-NameSurrogateTag 0x9000001A | Should -BeFalse   # OneDrive placeholder folder
        Test-NameSurrogateTag 0x8000001B | Should -BeFalse   # app execution alias
    }
    It 'reads the tag from fsutil output' {
        $out = @('Reparse Tag Value : 0xa0000003', 'Tag value: Microsoft', 'Tag value: Name Surrogate')
        ConvertFrom-FsutilReparseOutput $out | Should -Be 2684354563
        ConvertFrom-FsutilReparseOutput @('Error:  The file or directory is not a reparse point.') | Should -BeNullOrEmpty
    }
    It 'does not run fsutil for files or plain folders' {
        Mock Get-ReparseTag { throw 'fsutil must not run' }
        $file = [pscustomobject]@{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::ReparsePoint; FullName = 'G:\x.txt' }
        $dir = [pscustomobject]@{ PSIsContainer = $true; Attributes = [IO.FileAttributes]::Directory; FullName = 'G:\d' }
        Test-IsLinkEntry $file | Should -BeFalse
        Test-IsLinkEntry $dir | Should -BeFalse
    }
    It 'counts a folder reparse point with an unreadable tag as a link' {
        Mock Get-ReparseTag { $null }
        $dir = [pscustomobject]@{ PSIsContainer = $true; Attributes = [IO.FileAttributes]'Directory, ReparsePoint'; FullName = 'G:\d' }
        Test-IsLinkEntry $dir | Should -BeTrue
    }
}

Describe 'Access levels' {
    It 'ranks F over M over RX' {
        Compare-AccessLevel 'F' 'RX' | Should -BeGreaterThan 0
        Compare-AccessLevel 'M' 'F' | Should -BeLessThan 0
        Compare-AccessLevel 'RX' 'RX' | Should -Be 0
        Compare-AccessLevel 'junk' 'RX' | Should -BeLessThan 0
    }
    It 'finds a higher level already granted to these SIDs' {
        $m = [pscustomobject]@{ grants = @(
            [pscustomobject]@{ sid = 'S-1-5-21-1-2-3-1001'; access = 'F' },
            [pscustomobject]@{ sid = 'S-1-5-32-545'; access = 'M' }
        ) }
        Get-HigherGrantedAccess $m @('S-1-5-21-1-2-3-1001') 'RX' | Should -Be 'F'
        Get-HigherGrantedAccess $m @('S-1-5-32-545') 'RX' | Should -Be 'M'
        Get-HigherGrantedAccess $m @('S-1-5-21-1-2-3-1001', 'S-1-5-32-545') 'M' | Should -Be 'F'
        Get-HigherGrantedAccess $m @('S-1-5-21-1-2-3-1001') 'F' | Should -BeNullOrEmpty
        Get-HigherGrantedAccess $m @('S-1-5-21-9-9-9-1001') 'RX' | Should -BeNullOrEmpty
        Get-HigherGrantedAccess $null @('S-1-5-21-1-2-3-1001') 'RX' | Should -BeNullOrEmpty
    }
    It 'keeps the recorded level when -Access is not given' {
        $m = [pscustomobject]@{ grants = @([pscustomobject]@{ sid = 'S-1-5-21-1-2-3-1001'; access = 'RX' }) }
        Get-RecordedAccess $m @('S-1-5-21-1-2-3-1001') | Should -Be 'RX'
        Get-RecordedAccess $m @('S-1-5-21-9-9-9-1001') | Should -BeNullOrEmpty
        $junk = [pscustomobject]@{ grants = @([pscustomobject]@{ sid = 'S-1-5-21-1-2-3-1001'; access = 'GA' }) }
        Get-RecordedAccess $junk @('S-1-5-21-1-2-3-1001') | Should -BeNullOrEmpty
    }
    It 'builds non-inheritable grants for files and \Users' {
        Get-GrantArguments -Sids @('S-1-5-21-1-2-3-1001') -Access 'RX' -NoInherit | Should -Be @('*S-1-5-21-1-2-3-1001:RX')
    }
}

Describe 'Resolve-Action' {
    It 'toggles with no flags' {
        Resolve-Action $false $false $false $false $true | Should -Be 'unmount'
        Resolve-Action $false $false $false $false $false | Should -Be 'mount'
    }
    It 'never unmounts for permission flags' {
        Resolve-Action $false $false $false $true $true | Should -Be 'mount'
        Resolve-Action $true $false $false $false $true | Should -Be 'mount'
    }
    It 'honors -Unmount and -Reset' {
        Resolve-Action $false $true $false $true $true | Should -Be 'unmount'
        Resolve-Action $false $false $true $false $true | Should -Be 'reset'
    }
}

Describe 'Failure summary' {
    It 'sorts icacls error lines by cause' {
        Get-IcaclsFailureCategory 'G:\x: Access is denied.' | Should -Be 'AccessDenied'
        Get-IcaclsFailureCategory 'G:\x: The system cannot find the path specified.' | Should -Be 'NotFound'
        Get-IcaclsFailureCategory 'G:\x: The cloud file provider is not running.' | Should -Be 'Other'
    }
    It 'counts what the lines did not explain as other' {
        Format-FailureSummary -Total 151 -Stats @{ AccessDenied = 6; NotFound = 140; Other = 0 } |
            Should -Be '6 access denied, 140 not found or path too long, 5 other'
        Format-FailureSummary -Total 2 -Stats @{ AccessDenied = 2; NotFound = 0; Other = 0 } | Should -Be '2 access denied'
    }
}

Describe 'Safe tree grant' {
    # Junctions need no elevation. fsutil may, and without it the tag is
    # unreadable, which also counts as a link. Either way the junction is skipped.
    BeforeAll {
        $script:root = Join-Path $TestDrive 'profile'
        $script:outside = Join-Path $TestDrive 'outside'
        foreach ($d in @("$root\clean\deeper", "$root\mixed\sub", $outside)) {
            $null = New-Item -ItemType Directory -Path $d -Force
        }
        Set-Content -LiteralPath "$root\mixed\file.txt" -Value 'x'
        Set-Content -LiteralPath "$root\clean\deeper\file.txt" -Value 'x'
        & cmd.exe /c mklink /J "$root\mixed\link" "$outside" | Out-Null
        $script:drive = $root.Substring(0, 1)
    }
    BeforeEach {
        Mock Invoke-GrantWithRetry { [pscustomobject]@{ Failures = 0 } }
    }
    It 'never touches the junction or anything behind it' {
        Invoke-SafeTreeGrant -Root $root -Grants @('*S-1-5-32-545:(OI)(CI)RX') -FileGrants @('*S-1-5-32-545:RX') -DriveLetter $drive | Should -Be 0
        Should -Invoke Invoke-GrantWithRetry -Times 0 -Exactly -ParameterFilter { $Path -like '*\link*' -or $Path -like "$outside*" }
    }
    It 'hands clean subtrees to /T and walks the rest' {
        Invoke-SafeTreeGrant -Root $root -Grants @('*S-1-5-32-545:(OI)(CI)RX') -FileGrants @('*S-1-5-32-545:RX') -DriveLetter $drive | Out-Null
        Should -Invoke Invoke-GrantWithRetry -Times 1 -Exactly -ParameterFilter { $Path -eq "$root\clean" -and $Recurse }
        Should -Invoke Invoke-GrantWithRetry -Times 1 -Exactly -ParameterFilter { $Path -eq "$root\mixed\sub" -and $Recurse }
        Should -Invoke Invoke-GrantWithRetry -Times 1 -Exactly -ParameterFilter { $Path -eq "$root\mixed" -and -not $Recurse }
        Should -Invoke Invoke-GrantWithRetry -Times 1 -Exactly -ParameterFilter { $Path -eq $root -and -not $Recurse }
        Should -Invoke Invoke-GrantWithRetry -Times 1 -Exactly -ParameterFilter { $Path -eq "$root\mixed\file.txt" -and -not $Recurse }
    }
}

Describe 'Access denied inside a /T grant' {
    It 'reads denied paths out of icacls error lines' {
        $lines = @(
            'G:\Users\p\AppData\Local\Packages\x\Cache\a.dat: Access is denied.',
            'G:\Users\p\b: The system cannot find the path specified.',
            '\\?\G:\Users\p\long\c.dat: Access is denied.',
            'G:\Users\p\AppData\Local\Packages\x\Cache\a.dat: Access is denied.'
        )
        $d = @(Get-IcaclsDeniedPaths $lines)
        $d.Count | Should -Be 2
        $d[0] | Should -Be 'G:\Users\p\AppData\Local\Packages\x\Cache\a.dat'
        $d[1] | Should -Be 'G:\Users\p\long\c.dat'
    }
    It 'drops inheritance flags for a file' {
        Get-FileGrants @('*S-1-5-21-1-2-3-1001:(OI)(CI)F') | Should -Be @('*S-1-5-21-1-2-3-1001:F')
    }
    It 'takes ownership of each denied entry, not the subtree root' {
        Mock Invoke-Icacls {
            if ($Recurse) {
                [pscustomobject]@{ Path = $Path; ExitCode = 0; Failures = 2; Denied = $true
                    ErrorLines = @('G:\Users\p\sub\a.dat: Access is denied.', 'G:\Users\p\sub\b.dat: Access is denied.') }
            } elseif ($Path -like '*b.dat') {
                [pscustomobject]@{ Path = $Path; ExitCode = 0; Failures = 1; Denied = $true; ErrorLines = @('G:\Users\p\sub\b.dat: Access is denied.') }
            } else {
                [pscustomobject]@{ Path = $Path; ExitCode = 0; Failures = 0; Denied = $false; ErrorLines = @() }
            }
        }
        Mock Invoke-Native { [pscustomobject]@{ ExitCode = 0; Output = @() } }
        Mock Get-Item { [pscustomobject]@{ PSIsContainer = $false; Attributes = [IO.FileAttributes]::Archive; FullName = $LiteralPath } }
        $script:FailureStats = @{ AccessDenied = 0; NotFound = 0; Other = 0 }
        $script:FirstFailure = ''
        $r = Invoke-GrantWithRetry -Path 'G:\Users\p\sub' -Grants @('*S-1-5-32-545:(OI)(CI)RX') -Recurse -DriveLetter 'G'
        $r.Failures | Should -Be 1
        @($r.ErrorLines).Count | Should -Be 1
        $r.ErrorLines[0] | Should -Match 'b\.dat'
        Should -Invoke Invoke-Native -Times 0 -Exactly -ParameterFilter { $ArgumentList -contains 'G:\Users\p\sub' }
        Should -Invoke Invoke-Native -Times 1 -Exactly -ParameterFilter { $ArgumentList -contains 'G:\Users\p\sub\a.dat' }
        Should -Invoke Invoke-Icacls -Times 1 -Exactly -ParameterFilter { $Path -eq 'G:\Users\p\sub\a.dat' -and -not $Recurse -and $Grants[0] -eq '*S-1-5-32-545:RX' }
        $script:FirstFailure | Should -Be 'G:\Users\p\sub\b.dat: Access is denied.'
    }
}

Describe '\Users already listable' {
    It 'needs an Allow ACE with list and traverse for a group every user is in' {
        $users = [pscustomobject]@{ IdentityReference = 'S-1-5-32-545'; AccessControlType = 'Allow'; FileSystemRights = 0x1200A9; PropagationFlags = 0 }
        Test-RulesAllowList -Rules @($users) -Sids $script:EveryUserSids -DenySids $script:EveryUserSids | Should -BeTrue
    }
    It 'ignores inherit-only ACEs and other SIDs' {
        $inheritOnly = [pscustomobject]@{ IdentityReference = 'S-1-5-32-545'; AccessControlType = 'Allow'; FileSystemRights = 0x1200A9; PropagationFlags = 2 }
        $admins = [pscustomobject]@{ IdentityReference = 'S-1-5-32-544'; AccessControlType = 'Allow'; FileSystemRights = 0x1F01FF; PropagationFlags = 0 }
        Test-RulesAllowList -Rules @($inheritOnly, $admins) -Sids $script:EveryUserSids -DenySids $script:EveryUserSids | Should -BeFalse
    }
    It 'gives up on any Deny ACE for the user or those groups' {
        $users = [pscustomobject]@{ IdentityReference = 'S-1-1-0'; AccessControlType = 'Allow'; FileSystemRights = 0x1200A9; PropagationFlags = 0 }
        $deny = [pscustomobject]@{ IdentityReference = 'S-1-5-21-1-2-3-1001'; AccessControlType = 'Deny'; FileSystemRights = 0x1; PropagationFlags = 0 }
        Test-RulesAllowList -Rules @($users, $deny) -Sids $script:EveryUserSids -DenySids (@($script:EveryUserSids) + 'S-1-5-21-1-2-3-1001') | Should -BeFalse
    }
}
