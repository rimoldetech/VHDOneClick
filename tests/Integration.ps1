# End-to-end test. Needs an elevated Windows session that can mount VHDX
# files (GitHub windows-latest, or a local Windows VM).
#
#   powershell -NoProfile -File tests\Integration.ps1 -Exe out\VHDOneClick.exe
#   powershell -NoProfile -File tests\Integration.ps1 -Script <unzipped VHDOneClick-scripts.zip>\VHDOneClick-Main.ps1
#   powershell -NoProfile -File tests\Integration.ps1        (runs the repo .ps1)
#
# Builds a small NTFS image with a Users\test profile that has explicit,
# protected DACLs, and every way out of the image a link can offer: a
# junction, a directory symlink, a file symlink and a volume mount point,
# all aimed at the host. Runs the tool against it with the SID of a temporary
# local user (created and deleted here; icacls refuses SIDs it cannot
# resolve, so a made-up one will not do), in normal
# and -Deep mode, and checks: ACEs present (past MAX_PATH and behind a
# SYSTEM-only folder too), host ACLs untouched, parent read-only and
# unchanged, marker hidden inside the diff, logs next to the image, toggle,
# permission flags never unmounting, and the access downgrade guard.
#
# Run it against old code once before trusting it: the host checks must fail
# there, or they are not testing anything.

param(
    [string]$Exe,
    [string]$Script,
    [string]$WorkDir = (Join-Path ([IO.Path]::GetTempPath()) ('vhdoneclick-it-' + [IO.Path]::GetRandomFileName()))
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$mainScript = Join-Path $repo 'VHDOneClick-Main.ps1'
if ($Script) { $mainScript = (Resolve-Path -LiteralPath $Script).Path }
# A SID no machine knows. Only used to check the tool refuses it up front.
$unknownSid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
$testUser = 'vhdoc-it-' + (Get-Random -Minimum 10000 -Maximum 99999)
$testUserMade = $false
$testSid = $null
$hostDir = Join-Path $env:SystemDrive ('vhdoneclick-host-' + [IO.Path]::GetRandomFileName())
$failures = New-Object System.Collections.Generic.List[string]
$substLetters = New-Object System.Collections.Generic.List[string]

function Assert-True {
    param([bool]$Condition, [string]$What)
    if ($Condition) { Write-Host ('PASS ' + $What) -ForegroundColor Green }
    else { Write-Host ('FAIL ' + $What) -ForegroundColor Red; $failures.Add($What) }
}

function Invoke-Tool {
    param([string[]]$ToolArgs)
    if ($Exe) {
        & $Exe @ToolArgs | Out-Host
    } else {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $mainScript @ToolArgs | Out-Host
    }
    return $LASTEXITCODE
}

function Invoke-DiskPartScript {
    param([string[]]$Lines)
    $f = Join-Path $WorkDir ('dp-' + [IO.Path]::GetRandomFileName() + '.txt')
    [IO.File]::WriteAllText($f, (($Lines + 'exit') -join "`r`n"), [Text.Encoding]::ASCII)
    $out = & diskpart.exe /s $f 2>&1
    Remove-Item -LiteralPath $f -Force
    if ($LASTEXITCODE -ne 0) { throw ('diskpart failed: ' + ($out -join "`n")) }
}

function Get-FreeLetter {
    $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) })
    foreach ($c in [char[]]([int][char]'Z'..[int][char]'H')) { if ($used -notcontains [string]$c) { return [string]$c } }
    throw 'No free drive letter.'
}

function New-TestVolume {
    # Creates, formats and attaches a small VHDX; returns its drive letter.
    param([string]$Path, [string]$Label)
    $letter = Get-FreeLetter
    Invoke-DiskPartScript @(
        ('create vdisk file="{0}" maximum=64 type=expandable' -f $Path),
        ('select vdisk file="{0}"' -f $Path),
        'attach vdisk',
        'convert gpt',
        'create partition primary',
        ('format fs=ntfs quick label={0}' -f $Label),
        ('assign letter={0}' -f $letter)
    )
    return $letter
}

function Use-Subst {
    # Maps a free letter onto a folder, so paths past MAX_PATH below it can be
    # created and checked with short paths. Returns 'Q:'.
    param([string]$Folder)
    $l = (Get-FreeLetter) + ':'
    & subst.exe $l $Folder | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "subst $l $Folder failed" }
    $substLetters.Add($l)
    return $l
}

function Remove-Subst {
    param([string]$Letter)
    & subst.exe $Letter /D | Out-Null
    $null = $substLetters.Remove($Letter)
}

function Get-SidRights {
    # Allow rights this SID holds on a path, as an int; 0 when none.
    param([string]$Path, [string]$SidValue)
    $rules = (Get-Acl -LiteralPath $Path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    $mask = 0
    foreach ($r in $rules) {
        if ($r.IdentityReference.Value -eq $SidValue -and $r.AccessControlType -eq 'Allow') { $mask = $mask -bor [int]$r.FileSystemRights }
    }
    return $mask
}

function Test-HasSid {
    param([string]$Path, [string]$SidValue)
    return ((Get-SidRights -Path $Path -SidValue $SidValue) -ne 0)
}

function Test-ListableByAll {
    # Whether a group every user is in already lists this folder.
    param([string]$Path)
    $everyone = @('S-1-1-0', 'S-1-5-11', 'S-1-5-4', 'S-1-5-32-545')
    foreach ($r in (Get-Acl -LiteralPath $Path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -eq 'Allow' -and $everyone -contains $r.IdentityReference.Value -and (([int]$r.FileSystemRights -band 0x21) -eq 0x21)) { return $true }
    }
    return $false
}

function Get-DiffLetter {
    param([string]$DiffPath)
    $di = Get-DiskImage -ImagePath $DiffPath
    @(Get-Partition -DiskNumber $di.Number | ForEach-Object { [string]$_.DriveLetter } | Where-Object { $_ -match '^[A-Z]$' }) | Select-Object -First 1
}

function Get-HostSddl {
    # Everything a link in the image points at, so one compare covers all.
    @(
        (Get-Acl -LiteralPath $hostDir).Sddl,
        (Get-Acl -LiteralPath (Join-Path $hostDir 'host.txt')).Sddl,
        (Get-Acl -LiteralPath ($hostVolLetter + ':\')).Sddl,
        (Get-Acl -LiteralPath ($hostVolLetter + ':\hostvol.txt')).Sddl
    ) -join '|'
}

$null = New-Item -ItemType Directory -Path $WorkDir -Force
$parent = Join-Path $WorkDir 'testimage.vhdx'
$diff = Join-Path $WorkDir 'testimage.diff.vhdx'
$hostVol = Join-Path $WorkDir 'hostvol.vhdx'
$hostVolLetter = $null
$longSeg = 'L' * 60
$longRel = @($longSeg, $longSeg, $longSeg, $longSeg) -join '\'

function Invoke-Quiet {
    # Runs a native command with stderr folded into the output. Windows
    # PowerShell 5.1 turns redirected stderr into an error record, and with
    # ErrorActionPreference Stop that ends the script, so relax it here.
    param([scriptblock]$Command)
    $ErrorActionPreference = 'Continue'
    $out = @(& $Command 2>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out }
}

try {
    # A real account to grant. net user prompts when a password is over 14
    # characters, so this one is exactly 14.
    $pw = 'Aa1!' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    $nu = Invoke-Quiet { & net.exe user $testUser $pw /add }
    if ($nu.ExitCode -ne 0) { throw ('net user /add failed: ' + ($nu.Output -join ' | ')) }
    $testUserMade = $true
    $testSid = (New-Object Security.Principal.NTAccount($env:COMPUTERNAME, $testUser)).Translate([Security.Principal.SecurityIdentifier]).Value
    Write-Host ('Test user {0} is {1}' -f $testUser, $testSid)

    # Host targets for the links: a folder on the system drive, and a small
    # separate volume for the mount point, so a broken build cannot touch C:\.
    $null = New-Item -ItemType Directory -Path $hostDir -Force
    Set-Content -LiteralPath (Join-Path $hostDir 'host.txt') -Value 'host'
    $hostVolLetter = New-TestVolume -Path $hostVol -Label 'HOSTVOL'
    Set-Content -LiteralPath ($hostVolLetter + ':\hostvol.txt') -Value 'hostvol'
    $hostVolName = @(& mountvol.exe ($hostVolLetter + ':\') /L | ForEach-Object { $_.Trim() } | Where-Object { $_ -like '\\?\Volume*' }) | Select-Object -First 1
    if (-not $hostVolName) { throw 'Could not read the host test volume name.' }
    $hostSddlBefore = Get-HostSddl

    # Build the parent image.
    $L = New-TestVolume -Path $parent -Label 'VHDTEST'
    $R = $L + ':'
    $null = New-Item -ItemType Directory -Path "$R\Windows\System32" -Force
    $null = New-Item -ItemType Directory -Path "$R\Users\test\Documents" -Force
    $null = New-Item -ItemType Directory -Path "$R\Users\test\Private\Deeper" -Force
    $null = New-Item -ItemType Directory -Path "$R\Users\test\Locked" -Force
    Set-Content -LiteralPath "$R\Users\test\Documents\doc.txt" -Value 'doc'
    Set-Content -LiteralPath "$R\Users\test\Private\Deeper\secret.txt" -Value 'secret'
    Set-Content -LiteralPath "$R\Users\test\Locked\locked.txt" -Value 'locked'
    $null = New-Item -ItemType Directory -Path "$R\Users\test\Documents\Deny" -Force
    Set-Content -LiteralPath "$R\Users\test\Documents\Deny\locked.dat" -Value 'hive'

    # Like a real image: explicit, protected profile root, plus protected subfolders.
    & icacls.exe "$R\Users\test" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    & icacls.exe "$R\Users\test\Private" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    & icacls.exe "$R\Users\test\Private\Deeper" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null

    # A folder only SYSTEM can open, owned by SYSTEM: the tool needs its
    # takeown fallback to get in.
    & icacls.exe "$R\Users\test\Locked" /setowner '*S-1-5-18' | Out-Null
    & icacls.exe "$R\Users\test\Locked" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' | Out-Null

    # A file deep in an ordinary folder that shuts out Administrators, like
    # the app registry hives under AppData\Local\Packages. icacls /T reports
    # it as denied; the tool has to take ownership of that one file.
    & icacls.exe "$R\Users\test\Documents\Deny\locked.dat" /setowner '*S-1-5-18' | Out-Null
    & icacls.exe "$R\Users\test\Documents\Deny\locked.dat" /inheritance:r /grant:r '*S-1-5-18:F' | Out-Null

    # A protected folder whose contents run past MAX_PATH. Built through
    # subst, since the full path is too long to create directly.
    $null = New-Item -ItemType Directory -Path "$R\Users\test\Documents\LongTop" -Force
    & icacls.exe "$R\Users\test\Documents\LongTop" /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
    $q = Use-Subst "$R\Users\test\Documents\LongTop"
    $null = New-Item -ItemType Directory -Path "$q\$longRel" -Force
    Set-Content -LiteralPath "$q\$longRel\deep.txt" -Value 'deep'
    Remove-Subst $q

    # Every kind of link, aimed at the host. Some at profile level
    # (enumeration must skip them), some inside a protected subtree (the
    # repair runs over them).
    & cmd.exe /c mklink /J "$R\Users\test\Application Data" "$hostDir" | Out-Null
    & cmd.exe /c mklink /J "$R\Users\test\Private\HostLink" "$hostDir" | Out-Null
    & cmd.exe /c mklink /D "$R\Users\test\HostDirLink" "$hostDir" | Out-Null
    & cmd.exe /c mklink /D "$R\Users\test\Private\HostDirLink" "$hostDir" | Out-Null
    & cmd.exe /c mklink "$R\Users\test\Private\host-file-link.txt" (Join-Path $hostDir 'host.txt') | Out-Null
    $null = New-Item -ItemType Directory -Path "$R\Users\test\Private\Vol" -Force
    & mountvol.exe "$R\Users\test\Private\Vol" $hostVolName | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'mountvol could not create the test mount point.' }

    Dismount-DiskImage -ImagePath $parent | Out-Null
    $hashBefore = (Get-FileHash -LiteralPath $parent -Algorithm SHA256).Hash

    # Preflight: the same icacls call the tool makes, on a plain folder, so a
    # problem with icacls or the test SID shows up here and not as a wall of
    # ACE failures below.
    $pre = Join-Path $WorkDir 'icacls-preflight'
    $null = New-Item -ItemType Directory -Path $pre -Force
    $preRun = Invoke-Quiet { & icacls.exe $pre /grant ('*' + $testSid + ':(OI)(CI)F') /C /L /Q }
    Write-Host ('icacls preflight exit {0}: {1}' -f $preRun.ExitCode, ($preRun.Output -join ' | '))
    Assert-True (($preRun.ExitCode -eq 0) -and (Test-HasSid $pre $testSid)) 'icacls grants the test SID on a plain folder'

    # Version smoke test.
    $code = Invoke-Tool @('-ShowVersion')
    Assert-True ($code -eq 0) '-ShowVersion exits 0'

    # A SID this machine cannot resolve is refused before anything is mounted.
    $code = Invoke-Tool @('-Image', $parent, '-Sid', $unknownSid, '-Mount')
    Assert-True ($code -eq 1) ('unresolvable -Sid exits 1 (got {0})' -f $code)
    Assert-True (-not (Test-Path -LiteralPath $diff)) 'unresolvable -Sid created no diff'

    # First mount, normal mode, default access F.
    $code = Invoke-Tool @('-Image', $parent, '-Sid', $testSid, '-Mount')
    Assert-True ($code -eq 0) ('first mount exits 0 (got {0})' -f $code)
    Assert-True ((Get-DiskImage -ImagePath $diff).Attached) 'diff is attached'
    $X = (Get-DiffLetter $diff) + ':'
    Assert-True ($X.Length -eq 2) ('diff has a drive letter ({0})' -f $X)

    # The tool only grants on \Users when no group every user is in can list it.
    Assert-True ((Test-HasSid "$X\Users" $testSid) -or (Test-ListableByAll "$X\Users")) 'test user can list \Users'
    Assert-True (Test-HasSid "$X\Users\test" $testSid) 'ACE on profile root'
    Assert-True (Test-HasSid "$X\Users\test\Documents" $testSid) 'ACE inherited by Documents'
    Assert-True (Test-HasSid "$X\Users\test\Documents\doc.txt" $testSid) 'ACE inherited by a file'
    Assert-True (Test-HasSid "$X\Users\test\Private" $testSid) 'ACE on protected subfolder (repair)'
    Assert-True (Test-HasSid "$X\Users\test\Private\Deeper\secret.txt" $testSid) 'ACE under nested protected folder (repair)'
    Assert-True (Test-HasSid "$X\Users\test\Locked" $testSid) 'ACE on SYSTEM-only folder (takeown fallback)'
    Assert-True (Test-HasSid "$X\Users\test\Locked\locked.txt" $testSid) 'ACE on a file in the SYSTEM-only folder'
    Assert-True ((Get-HostSddl) -eq $hostSddlBefore) 'host ACLs untouched by the normal pass (junction, symlinks, mount point)'

    Assert-True ((Get-Item -LiteralPath $parent).IsReadOnly) 'parent is read-only'

    $marker = Get-Item -LiteralPath "$X\.vhdoneclick.json" -Force -ErrorAction SilentlyContinue
    Assert-True ($null -ne $marker) 'marker exists in the diff'
    if ($marker) {
        Assert-True ([bool]($marker.Attributes -band [IO.FileAttributes]::Hidden)) 'marker is hidden'
        Assert-True (-not ($marker.Attributes -band [IO.FileAttributes]::System)) 'marker is not System'
        $m = Get-Content -LiteralPath $marker.FullName -Raw | ConvertFrom-Json
        Assert-True ([bool](@($m.grants | Where-Object { $_.sid -eq $testSid -and $_.complete }).Count)) 'marker records the SID as complete'
    }

    $logs = @(Get-ChildItem -LiteralPath (Join-Path $WorkDir 'VHDOneClick-logs') -Filter '*.log' -ErrorAction SilentlyContinue)
    Assert-True ($logs.Count -ge 1) 'log written next to the image'

    # Lowering the access level on an existing diff must stop, not silently keep F.
    $code = Invoke-Tool @('-Image', $parent, '-Sid', $testSid, '-Mount', '-Access', 'RX')
    Assert-True ($code -eq 1) ('-Access RX over an F diff exits 1 (got {0})' -f $code)
    Assert-True ((Get-DiskImage -ImagePath $diff).Attached) 'still mounted after the refused downgrade'

    # Permission flags on a mounted image re-run the pass instead of unmounting.
    $code = Invoke-Tool @('-Image', $parent, '-Sid', $testSid, '-Deep')
    Assert-True ($code -eq 0) ('-Deep on a mounted image exits 0 (got {0})' -f $code)
    Assert-True ((Get-DiskImage -ImagePath $diff).Attached) '-Deep without -Mount did not unmount'
    Assert-True ((Get-HostSddl) -eq $hostSddlBefore) 'host ACLs untouched by -Deep (junction, symlinks, mount point)'
    $q = Use-Subst "$X\Users\test\Documents\LongTop"
    Assert-True (Test-HasSid "$q\$longRel" $testSid) 'ACE on a folder past MAX_PATH after -Deep'
    Assert-True (Test-HasSid "$q\$longRel\deep.txt" $testSid) 'ACE on a file past MAX_PATH after -Deep'
    Assert-True (Test-HasSid "$X\Users\test\Documents\Deny\locked.dat" $testSid) 'ACE on a SYSTEM-only file deep in a /T subtree after -Deep (targeted takeown)'
    Remove-Subst $q

    # Toggle: no arguments unmounts.
    $code = Invoke-Tool @('-Image', $parent)
    Assert-True ($code -eq 0) 'second run exits 0'
    Assert-True (-not (Get-DiskImage -ImagePath $diff).Attached) 'second run unmounted'

    # Remount an existing diff: marker skips the permission pass.
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $code = Invoke-Tool @('-Image', $parent, '-Sid', $testSid)
    $sw.Stop()
    Assert-True ($code -eq 0) 'remount exits 0'
    Write-Host ('Remount of existing diff took {0:N1} s' -f $sw.Elapsed.TotalSeconds)
    Assert-True ($sw.Elapsed.TotalSeconds -lt 15) 'remount is quick (CI allowance 15 s; spec target 5 s on real hardware)'
    $null = Invoke-Tool @('-Image', $parent, '-Unmount')
    Assert-True (-not (Get-DiskImage -ImagePath $diff).Attached) '-Unmount unmounted'

    # -Reset applies a lower level on a fresh diff.
    $code = Invoke-Tool @('-Image', $parent, '-Sid', $testSid, '-Reset', '-Access', 'RX')
    Assert-True ($code -eq 0) ('-Reset -Access RX exits 0 (got {0})' -f $code)
    $X = (Get-DiffLetter $diff) + ':'
    $rx = [int][Security.AccessControl.FileSystemRights]::ReadAndExecute
    $full = [int][Security.AccessControl.FileSystemRights]::FullControl
    $rights = Get-SidRights -Path "$X\Users\test" -SidValue $testSid
    Assert-True ((($rights -band $rx) -eq $rx) -and (($rights -band $full) -ne $full)) 'after -Reset -Access RX the profile root grants ReadAndExecute, not FullControl'
    $null = Invoke-Tool @('-Image', $parent, '-Unmount')

    # Two images: no -Image and no console must fail instead of guessing.
    Copy-Item -LiteralPath $parent -Destination (Join-Path $WorkDir 'second.vhdx')
    Set-ItemProperty -LiteralPath (Join-Path $WorkDir 'second.vhdx') -Name IsReadOnly -Value $false
    # The tool must sit in the image folder for the folder scan, so copy it there.
    if ($Exe) {
        $copy = Join-Path $WorkDir 'VHDOneClick.exe'
        Copy-Item -LiteralPath $Exe -Destination $copy
        $null = '' | & $copy 2>&1
    } else {
        $copy = Join-Path $WorkDir 'VHDOneClick-Main.ps1'
        Copy-Item -LiteralPath $mainScript -Destination $copy
        $null = '' | & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $copy 2>&1
    }
    Assert-True ($LASTEXITCODE -eq 1) 'two images with no console refuses to pick'
    Assert-True (-not (Get-DiskImage -ImagePath $diff).Attached) 'nothing was mounted when it refused'

    $hashAfter = (Get-FileHash -LiteralPath $parent -Algorithm SHA256).Hash
    Assert-True ($hashBefore -eq $hashAfter) 'parent SHA-256 unchanged'
    Assert-True ((Get-HostSddl) -eq $hostSddlBefore) 'host ACLs untouched at the end'
}
finally {
    if ($failures.Count -gt 0) {
        # The tool's logs hold every icacls error line. Print them before the
        # work folder goes away.
        $logDir = Join-Path $WorkDir 'VHDOneClick-logs'
        foreach ($f in @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -ErrorAction SilentlyContinue | Sort-Object Name)) {
            Write-Host ('===== ' + $f.Name)
            Get-Content -LiteralPath $f.FullName | Out-Host
        }
    }
    foreach ($l in @($substLetters)) { & subst.exe $l /D 2>&1 | Out-Null }
    foreach ($p in @($diff, $parent, (Join-Path $WorkDir 'second.vhdx'), $hostVol)) {
        if (Test-Path -LiteralPath $p) {
            Dismount-DiskImage -ImagePath $p -ErrorAction SilentlyContinue | Out-Null
        }
    }
    Get-ChildItem -LiteralPath $WorkDir -Force -ErrorAction SilentlyContinue | ForEach-Object {
        if (-not $_.PSIsContainer) { $_.IsReadOnly = $false }
    }
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $hostDir -Recurse -Force -ErrorAction SilentlyContinue
    if ($testUserMade) { $null = Invoke-Quiet { & net.exe user $testUser /delete } }
}

if ($failures.Count -gt 0) {
    Write-Host ('{0} check(s) failed.' -f $failures.Count) -ForegroundColor Red
    exit 1
}
Write-Host 'All integration checks passed.' -ForegroundColor Green
