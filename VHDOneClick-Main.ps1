# ============================================================
#  VHDOneClick-Main.ps1
#  Mounts a VHD/VHDX through a differencing disk so the original
#  image is never written, grants the interactive user access to
#  the profile folders inside it, and opens it in Explorer.
#
#  No arguments: mount if unmounted, unmount if mounted.
#  Run with -? for parameters, or see README.md.
#
#  Target: Windows PowerShell 5.1. Keep this file ASCII-only and
#  free of Add-Type, Invoke-Expression, base64 and downloads, since
#  the release exe is a PS2EXE build and AMSI scans it at runtime.
#
#  License: GPL-3.0. Source: https://github.com/rimoldetech/VHDOneClick
# ============================================================

<#
.SYNOPSIS
Mounts a VHD/VHDX through a differencing disk and opens it in Explorer.
No arguments: mount if unmounted, unmount if mounted.

.PARAMETER Image
Use this image instead of scanning the tool's folder.

.PARAMETER Mount
Mount only. If already mounted, re-check permissions and open Explorer.

.PARAMETER Unmount
Unmount only.

.PARAMETER Reset
Unmount, delete the diff, create a fresh one and mount it.

.PARAMETER GrantAllUsers
Also grant BUILTIN\Users.

.PARAMETER Access
F, M or RX. Default F. Applies to the detected user and, with
-GrantAllUsers, to BUILTIN\Users. Lowering it on an existing diff
needs -Reset.

.PARAMETER Deep
Walk every folder and file in every profile instead of the first
three levels.

.PARAMETER ClearReadOnly
Clear the read-only flag the tool set on the image, then exit.

.PARAMETER Sid
Grant this SID instead of the detected user. It must resolve to an
account on this machine (local, or a domain it can reach), since icacls
refuses SIDs it cannot resolve.

.PARAMETER ShowVersion
Print the version and exit.

.NOTES
-Deep, -Access, -GrantAllUsers and -Sid never unmount. On a mounted
image they re-run the permission pass, the same as -Mount.
#>

param(
    [string]$Image,
    [switch]$Mount,
    [switch]$Unmount,
    [switch]$Reset,
    [switch]$GrantAllUsers,
    [ValidateSet('F', 'M', 'RX')]
    [string]$Access = 'F',
    [switch]$Deep,
    [switch]$ClearReadOnly,
    [string]$Sid,
    [switch]$ShowVersion
)

# Stamped by the release workflow in a build copy. Do not reformat this line.
$ScriptVersion = '2.0.0-dev'

# Captured at load time. Empty inside a PS2EXE build.
$script:LoadScriptRoot = $PSScriptRoot

# Functions have their own $PSBoundParameters, so record this here.
$script:AccessGiven = $PSBoundParameters.ContainsKey('Access')

$script:AllUsersSid       = 'S-1-5-32-545'
$script:MarkerName        = '.vhdoneclick.json'
$script:MarkerSchema      = 1
$script:LogFolderName     = 'VHDOneClick-logs'
$script:LogKeep           = 10
$script:PollMs            = 200
$script:AttachTimeoutSec  = 20
$script:LetterTimeoutSec  = 20
$script:LetterSettleMs    = 1000
$script:VerifyDepth       = 3
# Paths at or over this length get the \\?\ prefix, and a subtree that
# contains one is walked by the script instead of handed to icacls /T.
$script:LongPathAt        = 240
# Cap on entries denied inside one /T grant that get their own takeown.
$script:MaxTargetedRetries = 500
# Every interactive user carries these: Everyone, Authenticated Users,
# INTERACTIVE, BUILTIN\Users. Same SIDs on every machine.
$script:EveryUserSids = @('S-1-1-0', 'S-1-5-11', 'S-1-5-4', 'S-1-5-32-545')

$script:LogFile    = $null
$script:LogBuffer  = New-Object System.Collections.Generic.List[string]
$script:ExitCode   = 0
$script:FromExplorer = $null
$script:FailureStats = @{ AccessDenied = 0; NotFound = 0; Other = 0 }
$script:FirstFailure = ''

# ------------------------------------------------------------
#  Pure helpers (no system changes; covered by Pester)
# ------------------------------------------------------------

function Get-BaseFolder {
    # $PSScriptRoot is empty inside a PS2EXE build, so fall back to the
    # folder of the running exe.
    param(
        [string]$ScriptRoot,
        [string]$ProcessPath
    )
    if ($ScriptRoot) { return $ScriptRoot }
    if (-not $ProcessPath) {
        $ProcessPath = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    }
    return [IO.Path]::GetDirectoryName($ProcessPath)
}

function Test-IsDiffName {
    param([string]$Name)
    return ($Name -like '*.diff.vhd' -or $Name -like '*.diff.vhdx')
}

function Test-IsImageName {
    param([string]$Name)
    $ext = [IO.Path]::GetExtension($Name)
    return (($ext -eq '.vhd' -or $ext -eq '.vhdx') -and -not (Test-IsDiffName $Name))
}

function Get-ImageCandidates {
    param([string]$Folder)
    @(Get-ChildItem -LiteralPath $Folder -File -Force -ErrorAction SilentlyContinue |
        Where-Object { Test-IsImageName $_.Name } |
        Sort-Object Name)
}

function Get-DiffPath {
    # A differencing disk must match its parent's format, so .vhd gets .diff.vhd.
    param([string]$ImagePath)
    $dir  = [IO.Path]::GetDirectoryName($ImagePath)
    $base = [IO.Path]::GetFileNameWithoutExtension($ImagePath)
    $ext  = [IO.Path]::GetExtension($ImagePath)
    return (Join-Path $dir ($base + '.diff' + $ext))
}

function Test-PathOnDrive {
    # True only when Path resolves to somewhere under the mounted drive root.
    # Guards against acting on host paths through junction targets.
    param(
        [string]$Path,
        [string]$DriveLetter
    )
    # A pure string check, so it also works past MAX_PATH where
    # GetFullPath throws. Paths here come from enumeration, never from
    # user input, but . and .. segments are refused anyway.
    if (-not $Path -or -not $DriveLetter) { return $false }
    $p = ConvertFrom-LongPath $Path
    if ($p.StartsWith('\\') -or $p.Contains('/')) { return $false }
    if ($p -match '(^|\\)\.{1,2}(\\|$)') { return $false }
    $root = ($DriveLetter.Substring(0, 1) + ':\')
    return $p.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
}

function ConvertTo-LongPath {
    # Adds the \\?\ prefix to local paths at or over LongPathAt, so icacls,
    # fsutil and the FileSystem provider reach past MAX_PATH.
    param([string]$Path)
    if (-not $Path -or $Path.StartsWith('\\')) { return $Path }
    if ($Path.Length -lt $script:LongPathAt) { return $Path }
    return ('\\?\' + $Path)
}

function ConvertFrom-LongPath {
    param([string]$Path)
    if ($Path -and $Path.StartsWith('\\?\') -and -not $Path.StartsWith('\\?\UNC\', [StringComparison]::OrdinalIgnoreCase)) {
        return $Path.Substring(4)
    }
    return $Path
}

function Test-NameSurrogateTag {
    # Bit 29 of a reparse tag marks a name surrogate: junctions
    # (0xA0000003, also volume mount points), symlinks (0xA000000C), WSL
    # links and anything else that points at another path. Cloud-file
    # placeholders (OneDrive) do not have it and are real folders.
    # [long], so a hex literal past 0x7FFFFFFF (an Int32 in PowerShell)
    # still works.
    param([long]$Tag)
    return (($Tag -band 0x20000000L) -ne 0)
}

function ConvertFrom-FsutilReparseOutput {
    # The tag is the first 8-digit hex value fsutil prints. Its labels are
    # localized, the hex is not. $null when there is none.
    param([string[]]$Lines)
    foreach ($l in $Lines) {
        if ($l -match '0x([0-9A-Fa-f]{8})\b') { return [Convert]::ToUInt32($Matches[1], 16) }
    }
    return $null
}

function Compare-AccessLevel {
    # Positive when A grants more than B. Unknown levels rank lowest.
    param([string]$A, [string]$B)
    $rank = @{ 'RX' = 1; 'M' = 2; 'F' = 3 }
    $ra = 0; $rb = 0
    if ($A -and $rank.ContainsKey($A)) { $ra = $rank[$A] }
    if ($B -and $rank.ContainsKey($B)) { $rb = $rank[$B] }
    return ($ra - $rb)
}

function Get-HigherGrantedAccess {
    # The highest level the marker records for any of these SIDs, when it is
    # above the requested level. icacls /grant only adds, so lowering a level
    # on an existing diff needs a fresh diff.
    param([object]$Marker, [string[]]$Sids, [string]$Access)
    if (-not $Marker -or -not $Marker.grants) { return $null }
    $best = $null
    foreach ($g in @($Marker.grants)) {
        if (-not $g -or ($Sids -notcontains [string]$g.sid)) { continue }
        $lvl = [string]$g.access
        if ((Compare-AccessLevel $lvl $Access) -le 0) { continue }
        if (-not $best -or (Compare-AccessLevel $lvl $best) -gt 0) { $best = $lvl }
    }
    return $best
}

function Get-RecordedAccess {
    # The highest level the marker records for any of these SIDs, or $null.
    # Used when -Access is not given, so a plain double-click keeps the level
    # someone chose earlier instead of raising it back to the default F.
    param([object]$Marker, [string[]]$Sids)
    if (-not $Marker -or -not $Marker.grants) { return $null }
    $best = $null
    foreach ($g in @($Marker.grants)) {
        if (-not $g -or ($Sids -notcontains [string]$g.sid)) { continue }
        $lvl = [string]$g.access
        if ((Compare-AccessLevel $lvl 'RX') -lt 0) { continue }
        if (-not $best -or (Compare-AccessLevel $lvl $best) -gt 0) { $best = $lvl }
    }
    return $best
}

function Resolve-Action {
    # What a run does. Permission flags never unmount: on a mounted image
    # they re-run the pass, the same as -Mount.
    param(
        [bool]$Mount,
        [bool]$Unmount,
        [bool]$Reset,
        [bool]$PermissionFlags,
        [bool]$Attached
    )
    if ($Unmount) { return 'unmount' }
    if ($Reset) { return 'reset' }
    if ($Mount -or $PermissionFlags) { return 'mount' }
    if ($Attached) { return 'unmount' }
    return 'mount'
}

function Test-SidString {
    param([string]$Value)
    if ($Value -notmatch '^S-1-\d+(-\d+)+$') { return $false }
    try {
        $null = New-Object System.Security.Principal.SecurityIdentifier($Value)
        return $true
    } catch {
        return $false
    }
}

function Select-TargetSid {
    # Order: -Sid override, owner of explorer.exe in this session, current token.
    param(
        [string]$OverrideSid,
        [string[]]$ExplorerSids,
        [string]$CurrentSid
    )
    if ($OverrideSid) {
        return [pscustomobject]@{ Sid = $OverrideSid; Source = 'parameter' }
    }
    $first = @($ExplorerSids | Where-Object { $_ }) | Select-Object -First 1
    if ($first) {
        return [pscustomobject]@{ Sid = $first; Source = 'explorer.exe owner' }
    }
    return [pscustomobject]@{ Sid = $CurrentSid; Source = 'current process' }
}

function Select-TargetVolume {
    # Volumes: objects with Letter, Size, HasSystem32, HasUsers.
    # First a Windows volume, else one with \Users, else the largest.
    param([object[]]$Volumes)
    $v = @($Volumes | Where-Object { $_ })
    if ($v.Count -eq 0) { return $null }
    $win = @($v | Where-Object { $_.HasSystem32 } | Sort-Object Size -Descending)
    if ($win.Count -gt 0) { return [pscustomobject]@{ Volume = $win[0]; Reason = 'contains \Windows\System32' } }
    $usr = @($v | Where-Object { $_.HasUsers } | Sort-Object Size -Descending)
    if ($usr.Count -gt 0) { return [pscustomobject]@{ Volume = $usr[0]; Reason = 'contains \Users' } }
    $big = @($v | Sort-Object Size -Descending)
    return [pscustomobject]@{ Volume = $big[0]; Reason = 'largest new volume' }
}

function ConvertFrom-DiskPartPartitionList {
    # Parses "list partition" output into Num, Type, Bytes.
    param([string[]]$Lines)
    $units = @{ 'B' = 1L; 'KB' = 1KB; 'MB' = 1MB; 'GB' = 1GB; 'TB' = 1TB }
    foreach ($line in $Lines) {
        if ($line -match 'Partition\s+(\d+)\s+(\S+)\s+(\d+)\s*(B|KB|MB|GB|TB)\b') {
            [pscustomobject]@{
                Num   = [int]$Matches[1]
                Type  = $Matches[2]
                Bytes = [long]$Matches[3] * $units[$Matches[4].ToUpperInvariant()]
            }
        }
    }
}

function Get-IcaclsFailureCount {
    # Returns the "Failed processing N files" count, or -1 if the summary
    # line is missing (localized Windows). Callers then rely on exit code.
    param([string[]]$Lines)
    foreach ($line in $Lines) {
        if ($line -match 'Failed processing (\d+) files') { return [int]$Matches[1] }
    }
    return -1
}

function Get-IcaclsErrorLines {
    param([string[]]$Lines)
    @($Lines | Where-Object {
        $_ -and
        $_ -notmatch '^\s*$' -and
        $_ -notmatch 'Successfully processed' -and
        $_ -notmatch '^processed (file|dir):'
    })
}

function Get-IcaclsFailureCategory {
    # AccessDenied, NotFound (dead links and paths past MAX_PATH) or Other.
    # Messages are English only; localized Windows lands in Other.
    param([string]$Line)
    if ($Line -match 'Access is denied') { return 'AccessDenied' }
    if ($Line -match 'cannot find the (path|file) specified') { return 'NotFound' }
    return 'Other'
}

function Format-FailureSummary {
    # "6 access denied, 2 not found or path too long". The icacls summary
    # count is the total; lines it did not explain count as other.
    param([int]$Total, [hashtable]$Stats)
    $denied = [int]$Stats['AccessDenied']
    $notFound = [int]$Stats['NotFound']
    $other = [Math]::Max(0, $Total - $denied - $notFound)
    $parts = @()
    if ($denied) { $parts += ('{0} access denied' -f $denied) }
    if ($notFound) { $parts += ('{0} not found or path too long' -f $notFound) }
    if ($other) { $parts += ('{0} other' -f $other) }
    return ($parts -join ', ')
}

function Get-LogsToRemove {
    # Given log files, returns the ones beyond the newest Keep.
    param(
        [object[]]$Files,
        [int]$Keep = 10
    )
    @($Files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -Skip $Keep)
}

function New-Marker {
    param(
        [string]$Version,
        [long]$ParentSize,
        [datetime]$ParentLastWriteUtc
    )
    [pscustomobject]@{
        schema             = $script:MarkerSchema
        scriptVersion      = $Version
        parentSize         = $ParentSize
        parentLastWriteUtc = $ParentLastWriteUtc.ToUniversalTime().ToString('o')
        failureCount       = 0
        grants             = @()
    }
}

function Set-MarkerGrant {
    # Adds or replaces the entry for one SID. Returns the updated marker.
    param(
        [object]$Marker,
        [string]$Sid,
        [string]$Access,
        [bool]$Complete,
        [int]$Failures,
        [string]$Machine,
        [datetime]$When
    )
    $entry = [pscustomobject]@{
        sid          = $Sid
        access       = $Access
        complete     = $Complete
        failures     = $Failures
        machine      = $Machine
        timestampUtc = $When.ToUniversalTime().ToString('o')
    }
    $others = @($Marker.grants | Where-Object { $_ -and $_.sid -ne $Sid })
    $Marker.grants = @($others + $entry)
    return $Marker
}

function Test-MarkerComplete {
    param(
        [object]$Marker,
        [string[]]$Sids,
        [string]$Access
    )
    if (-not $Marker -or -not $Marker.grants) { return $false }
    foreach ($s in $Sids) {
        $hit = @($Marker.grants | Where-Object {
            $_.sid -eq $s -and $_.access -eq $Access -and $_.complete -eq $true
        })
        if ($hit.Count -eq 0) { return $false }
    }
    return $true
}

function ConvertTo-MarkerJson {
    param([object]$Marker)
    return ($Marker | ConvertTo-Json -Depth 5)
}

function ConvertFrom-MarkerJson {
    # Marker content comes from the image, so treat it as untrusted:
    # anything that does not parse to the expected shape is ignored.
    param([string]$Json)
    if (-not $Json) { return $null }
    try { $m = $Json | ConvertFrom-Json } catch { return $null }
    if (-not $m -or $m.schema -ne $script:MarkerSchema) { return $null }
    if ($null -eq $m.grants) { $m | Add-Member -NotePropertyName grants -NotePropertyValue @() -Force }
    $m.grants = @($m.grants | Where-Object { $_ -and $_.sid -and (Test-SidString ([string]$_.sid)) })
    return $m
}

function Get-GrantArguments {
    # -NoInherit for files and for \Users, where an inheritable ACE would
    # only add one more propagation.
    param(
        [string[]]$Sids,
        [string]$Access,
        [switch]$NoInherit
    )
    $flags = '(OI)(CI)'
    if ($NoInherit) { $flags = '' }
    @($Sids | ForEach-Object { '*' + $_ + ':' + $flags + $Access })
}

function Get-ReleaseVersionNumber {
    # "2.0.0-rc1" -> "2.0.0.0" for file version resources.
    param([string]$Version)
    $core = ($Version -split '[-+]')[0]
    $parts = @($core.Split('.') | Where-Object { $_ -match '^\d+$' })
    while ($parts.Count -lt 4) { $parts += '0' }
    return (($parts | Select-Object -First 4) -join '.')
}

# ------------------------------------------------------------
#  Logging
# ------------------------------------------------------------

function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('Info', 'Ok', 'Warn', 'Error', 'Detail')]
        [string]$Level = 'Info',
        [switch]$FileOnly
    )
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line  = '{0} [{1}] {2}' -f $stamp, $Level.ToUpperInvariant(), $Message
    if ($script:LogFile) {
        try { [IO.File]::AppendAllText($script:LogFile, $line + "`r`n", [Text.Encoding]::ASCII) } catch { $null = $_ }
    } else {
        $script:LogBuffer.Add($line)
    }
    if ($FileOnly) { return }
    $color = switch ($Level) {
        'Ok'     { 'Green' }
        'Warn'   { 'Yellow' }
        'Error'  { 'Red' }
        'Detail' { 'DarkGray' }
        default  { 'Cyan' }
    }
    $prefix = switch ($Level) {
        'Warn'  { ' [WARN]  ' }
        'Error' { ' [ERROR] ' }
        default { ' ' }
    }
    Write-Host ($prefix + $Message) -ForegroundColor $color
}

function Test-FolderWritable {
    param([string]$Folder)
    try {
        if (-not (Test-Path -LiteralPath $Folder)) {
            $null = New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop
        }
        $probe = Join-Path $Folder ('.write-test-' + [IO.Path]::GetRandomFileName())
        [IO.File]::WriteAllText($probe, 'x')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch {
        return $false
    }
}

function Initialize-Log {
    param([string]$ImagePath)
    $imageDir  = [IO.Path]::GetDirectoryName($ImagePath)
    $imageName = [IO.Path]::GetFileNameWithoutExtension($ImagePath)
    $folder    = Join-Path $imageDir $script:LogFolderName
    $fallback  = $false
    if (-not (Test-FolderWritable $folder)) {
        $folder   = Join-Path ([IO.Path]::GetTempPath()) $script:LogFolderName
        $fallback = $true
        if (-not (Test-FolderWritable $folder)) { return }
    }
    $name = '{0}-{1}.log' -f $imageName, (Get-Date).ToString('yyyyMMdd-HHmmss')
    $script:LogFile = Join-Path $folder $name
    try {
        [IO.File]::AppendAllText($script:LogFile, (($script:LogBuffer -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)
    } catch {
        $script:LogFile = $null
        return
    }
    $script:LogBuffer.Clear()
    if ($fallback) {
        Write-Log ('Image folder is not writable. Logging to ' + $script:LogFile) -Level Warn
    } else {
        Write-Log ('Log    : ' + $script:LogFile) -Level Detail
    }
    $old = Get-LogsToRemove -Files @(Get-ChildItem -LiteralPath $folder -Filter ($imageName + '-*.log') -File -ErrorAction SilentlyContinue) -Keep $script:LogKeep
    foreach ($f in $old) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
}

# ------------------------------------------------------------
#  Process and console helpers
# ------------------------------------------------------------

function Get-SystemTool {
    # Elevated code: run system tools from System32, never from PATH.
    param([string]$Name)
    return (Join-Path ([Environment]::SystemDirectory) $Name)
}

function Invoke-Native {
    # Runs a native tool and returns ExitCode plus output as strings.
    # EAP is relaxed locally, since PS 5.1 turns stderr lines into errors.
    param(
        [string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$InputText
    )
    $ErrorActionPreference = 'Continue'
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $out = $InputText | & $FilePath @ArgumentList 2>&1
    } else {
        $out = & $FilePath @ArgumentList 2>&1
    }
    $code = $LASTEXITCODE
    [pscustomobject]@{
        ExitCode = $code
        Output   = @($out | ForEach-Object { "$_" })
    }
}

function Get-ParentProcessChain {
    param([int]$StartPid = $PID, [int]$Depth = 4)
    $names = @()
    $current = $StartPid
    for ($i = 0; $i -lt $Depth; $i++) {
        $p = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $current) -ErrorAction SilentlyContinue
        if (-not $p -or -not $p.ParentProcessId) { break }
        $parent = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $p.ParentProcessId) -ErrorAction SilentlyContinue
        if (-not $parent) { break }
        $names += $parent.Name.ToLowerInvariant()
        $current = $parent.ProcessId
    }
    return $names
}

function Test-LaunchedFromExplorer {
    # Double-click (exe or batch) means the window closes when we exit.
    # Walk up through cmd/powershell/conhost until something else appears.
    if ($null -ne $script:FromExplorer) { return $script:FromExplorer }
    $script:FromExplorer = $false
    try {
        foreach ($n in (Get-ParentProcessChain)) {
            if ($n -eq 'explorer.exe') { $script:FromExplorer = $true; break }
            if ($n -notin @('cmd.exe', 'powershell.exe', 'conhost.exe', 'vhdoneclick.exe')) { break }
        }
    } catch { $script:FromExplorer = $false }
    return $script:FromExplorer
}

function Wait-OnError {
    if (Test-LaunchedFromExplorer) {
        Write-Host ''
        $null = Read-Host ' Press Enter to close'
    }
}

function Wait-OnSuccess {
    # Not a pause: a short hold so a double-click user can read the result.
    if (Test-LaunchedFromExplorer) { Start-Sleep -Seconds 4 }
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p  = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Stop-Tool {
    # Ends the run from anywhere inside Main with an exit code.
    param([int]$Code, [string]$Message)
    if ($Message) { Write-Log $Message -Level Error }
    $script:ExitCode = $Code
    throw 'VHDOneClick.Stop'
}

function Test-InteractiveInput {
    try { return (-not [Console]::IsInputRedirected) -and [Environment]::UserInteractive } catch { return $true }
}

# ------------------------------------------------------------
#  diskpart
# ------------------------------------------------------------

function Invoke-DiskPart {
    # Feeds commands on stdin. If Validate rejects the result, retries once
    # with a script file under %SystemRoot%\Temp, created with CreateNew so
    # a pre-planted file with the same name cannot be reused.
    param(
        [string[]]$Commands,
        [scriptblock]$Validate
    )
    $diskpart = Get-SystemTool 'diskpart.exe'
    $text = (@($Commands) + 'exit') -join "`r`n"
    $r = Invoke-Native -FilePath $diskpart -InputText $text
    if (-not $Validate -or (& $Validate $r)) { return $r }

    Write-Log 'diskpart over stdin did not give the expected result, retrying with a script file.' -Level Detail
    $tempDir = Join-Path $env:SystemRoot 'Temp'
    $file = Join-Path $tempDir ('vhdoneclick-' + [IO.Path]::GetRandomFileName() + '.txt')
    try {
        $fs = New-Object IO.FileStream($file, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $bytes = [Text.Encoding]::ASCII.GetBytes($text + "`r`n")
            $fs.Write($bytes, 0, $bytes.Length)
        } finally { $fs.Dispose() }
        $r = Invoke-Native -FilePath $diskpart -ArgumentList @('/s', $file)
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    return $r
}

# ------------------------------------------------------------
#  Image and disk handling
# ------------------------------------------------------------

function Resolve-ImagePath {
    param([string]$ImageArg, [string]$BaseFolder)
    if ($ImageArg) {
        if (-not (Test-Path -LiteralPath $ImageArg -PathType Leaf)) {
            Stop-Tool 1 ('Image not found: ' + $ImageArg)
        }
        $full = (Get-Item -LiteralPath $ImageArg -Force).FullName
        if (Test-IsDiffName ([IO.Path]::GetFileName($full))) {
            Stop-Tool 1 'That is a differencing disk. Point -Image at the parent .vhd/.vhdx instead.'
        }
        if (-not (Test-IsImageName ([IO.Path]::GetFileName($full)))) {
            Stop-Tool 1 ('Not a .vhd or .vhdx file: ' + $full)
        }
        return $full
    }

    $candidates = @(Get-ImageCandidates $BaseFolder)
    if ($candidates.Count -eq 0) {
        Stop-Tool 1 ('No VHD/VHDX file found in ' + $BaseFolder + '. Put VHDOneClick in the same folder as the image, or pass -Image.')
    }
    if ($candidates.Count -eq 1) { return $candidates[0].FullName }

    if (-not (Test-InteractiveInput)) {
        Stop-Tool 1 'More than one image in this folder and no console to ask. Pass -Image.'
    }
    Write-Host ''
    Write-Host ' More than one image found:' -ForegroundColor Cyan
    for ($i = 0; $i -lt $candidates.Count; $i++) {
        $gb = [math]::Round($candidates[$i].Length / 1GB, 1)
        Write-Host ('   {0}) {1}  ({2} GB)' -f ($i + 1), $candidates[$i].Name, $gb)
    }
    while ($true) {
        $answer = Read-Host ' Pick a number (or Q to quit)'
        if ($answer -match '^[Qq]') { Stop-Tool 1 'Cancelled.' }
        $n = 0
        if ([int]::TryParse($answer, [ref]$n) -and $n -ge 1 -and $n -le $candidates.Count) {
            return $candidates[$n - 1].FullName
        }
    }
}

function Get-DiffAttached {
    param([string]$DiffPath)
    if (-not (Test-Path -LiteralPath $DiffPath)) { return $false }
    $di = Get-DiskImage -ImagePath $DiffPath -ErrorAction SilentlyContinue
    return [bool]($di -and $di.Attached)
}

function Dismount-Diff {
    # -ForReset: the diff is about to be deleted, so do not say it is kept.
    param([string]$DiffPath, [switch]$ForReset)
    try {
        Dismount-DiskImage -ImagePath $DiffPath -ErrorAction Stop | Out-Null
        if ($ForReset) {
            Write-Log 'Reset  : unmounted.' -Level Info
        } else {
            Write-Log 'Status : Unmounted. Diff kept for faster next access.' -Level Ok
        }
    } catch {
        Stop-Tool 1 ('Could not unmount: ' + $_.Exception.Message)
    }
}

function Protect-ParentImage {
    param([string]$ImagePath)
    try {
        $item = Get-Item -LiteralPath $ImagePath -Force -ErrorAction Stop
        if ($item.IsReadOnly) {
            Write-Log 'Parent : already read-only.' -Level Detail
            return
        }
        Set-ItemProperty -LiteralPath $ImagePath -Name IsReadOnly -Value $true -ErrorAction Stop
        Write-Log 'Parent : set read-only so it cannot be modified by accident. Use -ClearReadOnly to undo.' -Level Info
    } catch {
        Write-Log ('Parent : could not set read-only (' + $_.Exception.Message + '). Continuing.') -Level Warn
    }
}

function New-DiffDisk {
    param([string]$ImagePath, [string]$DiffPath)
    if (Get-Command New-VHD -ErrorAction SilentlyContinue) {
        try {
            New-VHD -Path $DiffPath -ParentPath $ImagePath -Differencing -ErrorAction Stop | Out-Null
            Write-Log 'Diff   : created with New-VHD.' -Level Detail
            return $true
        } catch {
            Write-Log ('New-VHD failed (' + $_.Exception.Message + '), trying diskpart.') -Level Warn
            Remove-Item -LiteralPath $DiffPath -Force -ErrorAction SilentlyContinue
        }
    }
    $cmd = 'create vdisk file="{0}" parent="{1}"' -f $DiffPath, $ImagePath
    $r = Invoke-DiskPart -Commands @($cmd) -Validate { param($res) $null = $res; Test-Path -LiteralPath $DiffPath }
    foreach ($l in $r.Output) { if ($l.Trim()) { Write-Log ('diskpart: ' + $l.Trim()) -Level Detail -FileOnly } }
    if (Test-Path -LiteralPath $DiffPath) {
        Write-Log 'Diff   : created with diskpart.' -Level Detail
        return $true
    }
    return $false
}

function Get-FixedDriveSnapshot {
    @([IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' } | ForEach-Object {
        $ready = $false
        try { $ready = $_.IsReady } catch { $ready = $false }
        [pscustomobject]@{ Letter = $_.Name.Substring(0, 1).ToUpperInvariant(); Ready = $ready }
    })
}

function Wait-DiskAttach {
    param([string]$DiffPath)
    $deadline = [DateTime]::UtcNow.AddSeconds($script:AttachTimeoutSec)
    while ($true) {
        $di = Get-DiskImage -ImagePath $DiffPath -ErrorAction SilentlyContinue
        if ($di -and $di.Attached -and $null -ne $di.Number) { return [int]$di.Number }
        if ([DateTime]::UtcNow -ge $deadline) { return $null }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Repair-DiskOnline {
    # Brings the attached diff online. A signature collision means the image
    # came from this machine (its disk is still here), so give the diff a new
    # disk identifier. The change lands in the diff only.
    param([int]$DiskNumber)
    $disk = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    if (-not $disk) {
        Write-Log ('Disk {0} not visible to the Storage cmdlets, skipping online checks.' -f $DiskNumber) -Level Detail
        return
    }
    if ($disk.IsOffline) {
        $reason = [string]$disk.OfflineReason
        Write-Log ('Disk {0} is offline (reason: {1}).' -f $DiskNumber, $reason) -Level Warn
        if ($reason -match 'Collision' -or $reason -eq '4') {
            try {
                if ([string]$disk.PartitionStyle -eq 'GPT') {
                    $guid = '{' + [guid]::NewGuid().ToString() + '}'
                    Set-Disk -Number $DiskNumber -Guid $guid -ErrorAction Stop
                    Write-Log ('Signature collision: gave the diff a new GPT disk GUID ' + $guid) -Level Info
                } else {
                    $sig = [uint32](Get-Random -Minimum 1 -Maximum ([int]::MaxValue))
                    Set-Disk -Number $DiskNumber -Signature $sig -ErrorAction Stop
                    Write-Log ('Signature collision: gave the diff a new MBR signature 0x{0:X8}' -f $sig) -Level Info
                }
            } catch {
                Stop-Tool 1 ('Signature collision and the disk ID could not be changed: ' + $_.Exception.Message + '. This happens when mounting an image on the machine it came from.')
            }
        }
        try {
            Set-Disk -Number $DiskNumber -IsOffline $false -ErrorAction Stop
            Write-Log ('Disk {0} brought online.' -f $DiskNumber) -Level Ok
        } catch {
            Stop-Tool 1 ('Disk is offline and could not be brought online: ' + $_.Exception.Message)
        }
    }
    $disk = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    if ($disk -and $disk.IsReadOnly) {
        try {
            Set-Disk -Number $DiskNumber -IsReadOnly $false -ErrorAction Stop
            Write-Log 'Disk was read-only, cleared (writes go to the diff).' -Level Detail
        } catch {
            Write-Log ('Disk is read-only and could not be changed: ' + $_.Exception.Message) -Level Warn
        }
    }
}

function Wait-NewDrives {
    # Polls every PollMs, checking before sleeping. Once something appears,
    # keeps polling until the set stops changing for LetterSettleMs, since
    # multi-partition images get their letters one at a time.
    param([string[]]$Before)
    $deadline = [DateTime]::UtcNow.AddSeconds($script:LetterTimeoutSec)
    $lastSig = ''
    $stableSince = $null
    while ($true) {
        $new = @(Get-FixedDriveSnapshot | Where-Object { $Before -notcontains $_.Letter })
        $sig = (@($new | ForEach-Object { $_.Letter + [int]$_.Ready }) -join ',')
        if ($new.Count -gt 0) {
            if ($sig -ne $lastSig) { $lastSig = $sig; $stableSince = [DateTime]::UtcNow }
            elseif (([DateTime]::UtcNow - $stableSince).TotalMilliseconds -ge $script:LetterSettleMs) { return $new }
        }
        if ([DateTime]::UtcNow -ge $deadline) { return $new }
        Start-Sleep -Milliseconds $script:PollMs
    }
}

function Add-LetterWithDiskPart {
    # Fallback for hosts with automount disabled.
    param([int]$DiskNumber)
    $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1).ToUpperInvariant() })
    $free = @([char[]]([int][char]'D'..[int][char]'Z') | ForEach-Object { [string]$_ } | Where-Object { $used -notcontains $_ }) | Select-Object -First 1
    if (-not $free) { Stop-Tool 1 'No free drive letters (D-Z all in use). Disconnect a drive or network share and try again.' }

    $r = Invoke-DiskPart -Commands @(('select disk {0}' -f $DiskNumber), 'list partition') -Validate { param($res) ($res.Output -join "`n") -match 'Partition\s+\d+' }
    $parts = @(ConvertFrom-DiskPartPartitionList $r.Output | Where-Object { $_.Type -eq 'Primary' } | Sort-Object Bytes -Descending)
    if ($parts.Count -eq 0) {
        foreach ($l in $r.Output) { if ($l.Trim()) { Write-Log ('diskpart: ' + $l.Trim()) -Level Detail -FileOnly } }
        Stop-Tool 1 ('No Primary partition found on disk {0}.' -f $DiskNumber)
    }
    $best = $parts[0]
    $null = Invoke-DiskPart -Commands @(('select disk {0}' -f $DiskNumber), ('select partition {0}' -f $best.Num), ('assign letter={0}' -f $free)) -Validate {
        param($res) $null = $res; Test-Path -LiteralPath ($free + ':\')
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(5)
    while ([DateTime]::UtcNow -lt $deadline) {
        $snap = @(Get-FixedDriveSnapshot | Where-Object { $_.Letter -eq $free })
        if ($snap.Count -gt 0) {
            Write-Log ('Assigned drive letter {0}: manually.' -f $free) -Level Ok
            return $snap
        }
        Start-Sleep -Milliseconds $script:PollMs
    }
    Stop-Tool 1 ('Letter {0}: assigned but the drive is not accessible.' -f $free)
}

function Get-AttachedDiskLetters {
    # Letters of an already-attached diff, via the Storage cmdlets.
    param([string]$DiffPath)
    $di = Get-DiskImage -ImagePath $DiffPath -ErrorAction SilentlyContinue
    if (-not $di -or $null -eq $di.Number) { return @() }
    @(Get-Partition -DiskNumber $di.Number -ErrorAction SilentlyContinue |
        ForEach-Object { [string]$_.DriveLetter } |
        Where-Object { $_ -match '^[A-Za-z]$' } |
        ForEach-Object { $_.ToUpperInvariant() })
}

function Test-BitLockerLocked {
    param([string]$Letter)
    $r = Invoke-Native -FilePath (Get-SystemTool 'manage-bde.exe') -ArgumentList @('-status', ($Letter + ':'))
    foreach ($l in $r.Output) { if ($l.Trim()) { Write-Log ('manage-bde: ' + $l.Trim()) -Level Detail -FileOnly } }
    return (($r.Output -join "`n") -match 'Lock Status:\s+Locked')
}

function Get-VolumeInfo {
    param([string[]]$Letters)
    foreach ($l in $Letters) {
        $root = $l + ':\'
        $size = 0L
        try { $size = ([IO.DriveInfo]$root).TotalSize } catch { $size = 0L }
        [pscustomobject]@{
            Letter      = $l
            Size        = $size
            HasSystem32 = Test-Path -LiteralPath ($root + 'Windows\System32')
            HasUsers    = Test-Path -LiteralPath ($root + 'Users')
        }
    }
}

# ------------------------------------------------------------
#  Permissions
# ------------------------------------------------------------

function Get-ExplorerOwnerSids {
    $session = (Get-Process -Id $PID).SessionId
    $procs = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.SessionId -eq $session })
    foreach ($p in $procs) {
        try {
            $r = Invoke-CimMethod -InputObject $p -MethodName GetOwnerSid -ErrorAction Stop
            if ($r.ReturnValue -eq 0 -and $r.Sid) { $r.Sid }
        } catch { $null = $_ }
    }
}

function Get-TargetSid {
    param([string]$OverrideSid)
    $explorer = @()
    if (-not $OverrideSid) { $explorer = @(Get-ExplorerOwnerSids) }
    $current = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    return (Select-TargetSid -OverrideSid $OverrideSid -ExplorerSids $explorer -CurrentSid $current)
}

function Get-SidDisplayName {
    param([string]$Value)
    try {
        $s = New-Object Security.Principal.SecurityIdentifier($Value)
        return $s.Translate([Security.Principal.NTAccount]).Value
    } catch {
        return '(unresolved)'
    }
}

function Assert-OnDrive {
    param([string]$Path, [string]$DriveLetter)
    if (-not (Test-PathOnDrive -Path $Path -DriveLetter $DriveLetter)) {
        throw ('Refusing to touch a path outside the mounted volume: ' + $Path)
    }
}

function Test-IsReparsePoint {
    param([string]$Path)
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return [bool]($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    } catch {
        return $true
    }
}

function Invoke-Icacls {
    # One icacls call with /L (act on a link itself, never its target) and
    # /C. -Recurse adds /T, and /T DOES walk into junctions and symlinks
    # despite /L. So only Invoke-SafeTreeGrant passes -Recurse, and only for
    # a subtree it has just listed and found free of links.
    # Returns Failures (-1 means unknown), ExitCode, ErrorLines.
    param(
        [string]$Path,
        [string[]]$Grants,
        [switch]$Recurse,
        [string]$DriveLetter
    )
    Assert-OnDrive -Path $Path -DriveLetter $DriveLetter
    $argList = @((ConvertTo-LongPath $Path), '/grant') + $Grants
    if ($Recurse) { $argList += '/T' }
    $argList += @('/C', '/L', '/Q')
    $r = Invoke-Native -FilePath (Get-SystemTool 'icacls.exe') -ArgumentList $argList
    $failed = Get-IcaclsFailureCount $r.Output
    if ($failed -lt 0) { if ($r.ExitCode -eq 0) { $failed = 0 } else { $failed = 1 } }
    [pscustomobject]@{
        Path       = $Path
        ExitCode   = $r.ExitCode
        Failures   = $failed
        ErrorLines = @(Get-IcaclsErrorLines $r.Output)
        Denied     = (($r.Output -join "`n") -match 'Access is denied') -or ($r.ExitCode -eq 5)
    }
}

function Get-IcaclsDeniedPaths {
    # Paths icacls reported as access denied, from lines like
    # "G:\Users\x\file.dat: Access is denied." NTFS names cannot hold a
    # colon, so the path is everything up to the first ": " after the drive.
    param([string[]]$Lines)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($l in @($Lines)) {
        if ($l -match '^(?<p>(\\\\\?\\)?[A-Za-z]:\\[^:]*): Access is denied') {
            $p = ConvertFrom-LongPath $Matches['p']
            if ($seen.Add($p)) { $p }
        }
    }
}

function Get-FileGrants {
    # The same grants without inheritance flags, for a single file.
    param([string[]]$Grants)
    @($Grants | ForEach-Object { $_ -replace '\(OI\)\(CI\)', '' })
}

function Repair-DeniedEntries {
    # icacls /T skips an entry that shuts out Administrators and reports it as
    # access denied. Taking ownership of the subtree root does nothing for it,
    # so take ownership of each entry icacls named, on its own, and grant it on
    # its own: folders with the inheritable grant, files without. Returns the
    # result with the entries that now work taken out of the error lines and
    # the failure count.
    param([object]$Result, [string]$Root, [string[]]$Grants, [string]$DriveLetter)
    $denied = @(Get-IcaclsDeniedPaths $Result.ErrorLines | Where-Object { $_ -ne $Root })
    if ($denied.Count -eq 0) { return $Result }
    if ($denied.Count -gt $script:MaxTargetedRetries) {
        Write-Log ('{0} entries denied under {1}; retrying the first {2} one by one.' -f $denied.Count, $Root, $script:MaxTargetedRetries) -Level Detail -FileOnly
        $denied = @($denied | Select-Object -First $script:MaxTargetedRetries)
    }
    $fixed = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $denied) {
        if (-not (Test-PathOnDrive -Path $p -DriveLetter $DriveLetter)) { continue }
        # The scan found no links in this subtree, but check again before
        # touching anything: never take ownership of or grant through a link.
        $item = Get-Item -LiteralPath (ConvertTo-LongPath $p) -Force -ErrorAction SilentlyContinue
        if ($item -and (Test-IsLinkEntry $item)) { continue }
        $isDir = $false
        if ($item) { $isDir = [bool]$item.PSIsContainer }
        elseif (Test-Path -LiteralPath (ConvertTo-LongPath $p) -PathType Container) { $isDir = $true }
        $g = $Grants
        if (-not $isDir) { $g = Get-FileGrants $Grants }
        $t = Invoke-Native -FilePath (Get-SystemTool 'takeown.exe') -ArgumentList @('/a', '/f', (ConvertTo-LongPath $p))
        $r = Invoke-Icacls -Path $p -Grants $g -DriveLetter $DriveLetter
        $ok = ($r.Failures -eq 0)
        if ($ok) { $null = $fixed.Add($p) }
        Write-Log ('takeown /a on {0} exit {1}, grant {2}' -f $p, $t.ExitCode, $(if ($ok) { 'ok' } else { 'still denied' })) -Level Detail -FileOnly
    }
    if ($fixed.Count -eq 0) { return $Result }
    $lines = @($Result.ErrorLines | Where-Object {
        $dp = @(Get-IcaclsDeniedPaths @($_))
        -not ($dp.Count -and $fixed.Contains($dp[0]))
    })
    [pscustomobject]@{
        Path       = $Result.Path
        ExitCode   = $Result.ExitCode
        Failures   = [Math]::Max(0, $Result.Failures - $fixed.Count)
        ErrorLines = $lines
        Denied     = [bool](@($lines | Where-Object { $_ -match 'Access is denied' }).Count)
    }
}

function Invoke-GrantWithRetry {
    # Grant. On access denied for the path itself, take ownership for
    # Administrators on that one path (never /r) and retry once. For a /T
    # grant, entries deeper in the subtree that were denied get the same
    # treatment one by one. Error lines left after that go to the log and
    # into the failure counts.
    param(
        [string]$Path,
        [string[]]$Grants,
        [switch]$Recurse,
        [string]$DriveLetter
    )
    $res = Invoke-Icacls -Path $Path -Grants $Grants -Recurse:$Recurse -DriveLetter $DriveLetter
    if ($res.Failures -gt 0 -and $res.Denied) {
        $denied = @(Get-IcaclsDeniedPaths $res.ErrorLines)
        if ((-not $Recurse) -or $denied.Count -eq 0 -or ($denied -contains $Path)) {
            Assert-OnDrive -Path $Path -DriveLetter $DriveLetter
            $t = Invoke-Native -FilePath (Get-SystemTool 'takeown.exe') -ArgumentList @('/a', '/f', (ConvertTo-LongPath $Path))
            Write-Log ('takeown /a on {0} exit {1}' -f $Path, $t.ExitCode) -Level Detail -FileOnly
            $res = Invoke-Icacls -Path $Path -Grants $Grants -Recurse:$Recurse -DriveLetter $DriveLetter
        }
        if ($Recurse -and $res.Failures -gt 0 -and $res.Denied) {
            $res = Repair-DeniedEntries -Result $res -Root $Path -Grants $Grants -DriveLetter $DriveLetter
        }
    }
    foreach ($l in $res.ErrorLines) {
        Write-Log ('icacls: ' + $l) -Level Detail -FileOnly
        $script:FailureStats[(Get-IcaclsFailureCategory $l)]++
    }
    if ($res.Failures -gt 0 -and -not $script:FirstFailure) {
        # The first failure goes on the console too, so a run with no log at
        # hand (CI, a remote session) still shows what icacls said. icacls
        # with /C exits 0 even when entries fail, so the exit code only
        # appears when there is no message to show.
        $first = @($res.ErrorLines | Select-Object -First 1)
        if ($first.Count) {
            $script:FirstFailure = $first[0]
        } else {
            $script:FirstFailure = 'icacls exit {0} on {1}, no error text' -f $res.ExitCode, $Path
        }
    }
    return $res
}

function Get-AccessRightsMask {
    param([string]$Access)
    switch ($Access) {
        'F'  { return [int][Security.AccessControl.FileSystemRights]::FullControl }
        'M'  { return [int][Security.AccessControl.FileSystemRights]::Modify }
        'RX' { return [int][Security.AccessControl.FileSystemRights]::ReadAndExecute }
        default { return 0 }
    }
}

function Test-HasAllSids {
    # True when every SID has an Allow ACE here that covers Access. Without
    # Access, any Allow ACE counts. An unreadable ACL counts as missing, so
    # the caller grants.
    param([string]$Path, [string[]]$Sids, [string]$Access)
    try {
        $acl = Get-Acl -LiteralPath (ConvertTo-LongPath $Path) -ErrorAction Stop
        $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    } catch {
        return $false
    }
    $need = Get-AccessRightsMask $Access
    foreach ($s in $Sids) {
        $hit = $false
        foreach ($r in $rules) {
            if ($r.AccessControlType -ne 'Allow' -or $r.IdentityReference.Value -ne $s) { continue }
            $have = [int]$r.FileSystemRights
            # 0x10000000 is GENERIC_ALL, which can show up unmapped.
            if ((($have -band $need) -eq $need) -or (($have -band 0x10000000) -ne 0)) { $hit = $true; break }
        }
        if (-not $hit) { return $false }
    }
    return $true
}

function Test-RulesAllowList {
    # True when the rules let one of Sids list this folder itself: an Allow
    # ACE with List folder and Traverse that is not inherit-only, and no Deny
    # ACE for any of DenySids that touches either right. Rules may carry the
    # SID as an IdentityReference or as a plain string.
    param([object[]]$Rules, [string[]]$Sids, [string[]]$DenySids)
    $need = 0x21
    $allowed = $false
    foreach ($r in @($Rules)) {
        if (-not $r) { continue }
        $id = $r.IdentityReference
        if ($id -isnot [string]) { $id = [string]$id.Value }
        if (([int]$r.PropagationFlags -band 2) -ne 0) { continue }
        $rights = [int]$r.FileSystemRights
        if ([string]$r.AccessControlType -eq 'Deny') {
            if (($DenySids -contains $id) -and (($rights -band $need) -ne 0)) { return $false }
            continue
        }
        if (($Sids -contains $id) -and (($rights -band $need) -eq $need)) { $allowed = $true }
    }
    return $allowed
}

function Test-ListableByEveryUser {
    # True when \Users already lets every interactive user list it. Then no
    # grant is needed, and none is made: any ACL change on \Users makes
    # Windows re-check inheritance under every profile, which took about 400
    # s on a real 445 GB image.
    param([string]$Path, [string[]]$TargetSids)
    try {
        $rules = (Get-Acl -LiteralPath $Path -ErrorAction Stop).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    } catch {
        return $false
    }
    return (Test-RulesAllowList -Rules @($rules) -Sids $script:EveryUserSids -DenySids (@($script:EveryUserSids) + @($TargetSids)))
}

function Get-DirectoryEntries {
    # Direct children of a folder. Listing a folder reads only its own
    # entries, so this never follows a link. $null when it cannot be listed.
    # Windows PowerShell 5.1 rejects \\?\ paths here ("Illegal characters in
    # path"), so a folder past LongPathAt usually cannot be listed. The caller
    # then grants that folder alone, and its contents inherit.
    param([string]$Path)
    $plain = ConvertFrom-LongPath $Path
    $form = $plain
    if ($plain.Length -ge $script:LongPathAt) { $form = '\\?\' + $plain }
    try {
        return , @(Get-ChildItem -LiteralPath $form -Force -ErrorAction Stop)
    } catch {
        $why = $_.Exception.Message
        if ($form -ne $plain) { $why = 'path too long to list here; the folder is granted and its contents inherit (' + $why + ')' }
        Write-Log ('Cannot list {0}: {1}' -f $plain, $why) -Level Detail -FileOnly
        return $null
    }
}

function Get-ReparseTag {
    # The reparse tag of a link itself (fsutil opens the reparse point, not
    # its target). $null when fsutil fails or prints no tag.
    param([string]$Path)
    $r = Invoke-Native -FilePath (Get-SystemTool 'fsutil.exe') -ArgumentList @('reparsepoint', 'query', (ConvertTo-LongPath $Path))
    if ($r.ExitCode -ne 0) { return $null }
    return (ConvertFrom-FsutilReparseOutput $r.Output)
}

function Test-IsLinkEntry {
    # True for a folder entry a walk must not enter or grant through. A
    # reparse point whose tag cannot be read counts as a link: unknown means
    # unsafe. Files are never treated as links here: nothing can walk into a
    # file, and every icacls call passes /L, so a file symlink gets its own
    # ACL changed, never its target's. That also keeps fsutil off the
    # thousands of OneDrive placeholder files a profile can hold.
    param([object]$Item)
    if (-not $Item.PSIsContainer) { return $false }
    if (-not ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    $tag = Get-ReparseTag (ConvertFrom-LongPath $Item.FullName)
    if ($null -eq $tag) { return $true }
    return (Test-NameSurrogateTag $tag)
}

function Write-LinkSkip {
    param([object]$Item)
    $target = ''
    try { $target = (@($Item.Target) | Where-Object { $_ }) -join ', ' } catch { $target = '' }
    if (-not $target) { $target = '(target unknown)' }
    Write-Log ('Link   : skipped {0} -> {1}' -f (ConvertFrom-LongPath $Item.FullName), $target) -Level Detail -FileOnly
}

function Get-ChildDirectories {
    # Direct child folders as paths, minus links. Cloud-file placeholders
    # (OneDrive) are reparse points but real folders, so they stay.
    param([string]$Path)
    $entries = Get-DirectoryEntries $Path
    if ($null -eq $entries) { return }
    foreach ($e in $entries) {
        if (-not $e.PSIsContainer) { continue }
        if (Test-IsLinkEntry $e) { Write-LinkSkip $e; continue }
        ConvertFrom-LongPath $e.FullName
    }
}

function Add-SpecialPath {
    # Marks a folder and each ancestor up to the scan root as special.
    param([object]$Set, [object]$ParentOf, [string]$Path)
    $p = $Path
    while ($p -and $Set.Add($p)) {
        if (-not $ParentOf.ContainsKey($p)) { break }
        $p = $ParentOf[$p]
    }
}

function Get-TreeScan {
    # Lists a subtree once, without reading ACLs and without following links.
    # A folder is special when it, or anything below it, holds a link, a path
    # at or over LongPathAt, or a folder that cannot be listed. Everything
    # that is not special is free of links and safe to hand to icacls /T.
    param([string]$Root, [string]$DriveLetter)
    $cmp = [StringComparer]::OrdinalIgnoreCase
    $special = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList $cmp
    $unlisted = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList $cmp
    $parentOf = New-Object 'System.Collections.Generic.Dictionary[string,string]' -ArgumentList $cmp
    $stack = New-Object System.Collections.Generic.Stack[string]
    $folders = 0
    $links = 0
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        Assert-OnDrive -Path $dir -DriveLetter $DriveLetter
        $folders++
        $entries = Get-DirectoryEntries $dir
        if ($null -eq $entries) {
            $null = $unlisted.Add($dir)
            Add-SpecialPath -Set $special -ParentOf $parentOf -Path $dir
            continue
        }
        foreach ($e in $entries) {
            $p = ConvertFrom-LongPath $e.FullName
            if (Test-IsLinkEntry $e) {
                $links++
                Write-LinkSkip $e
                Add-SpecialPath -Set $special -ParentOf $parentOf -Path $dir
                continue
            }
            if ($p.Length -ge $script:LongPathAt) {
                Add-SpecialPath -Set $special -ParentOf $parentOf -Path $dir
            }
            if ($e.PSIsContainer) {
                $parentOf[$p] = $dir
                $stack.Push($p)
            }
        }
    }
    [pscustomobject]@{ Special = $special; Unlisted = $unlisted; Folders = $folders; Links = $links }
}

function Invoke-SafeTreeGrant {
    # Recursive grant that never leaves the mounted volume. Each clean
    # subtree goes to icacls /T in one call. A special folder gets a grant on
    # itself and on each of its files, and the walk goes on below it. Links
    # are never entered or granted through. Returns the failure count.
    param([string]$Root, [string[]]$Grants, [string[]]$FileGrants, [string]$DriveLetter)
    $scan = Get-TreeScan -Root $Root -DriveLetter $DriveLetter
    Write-Log ('Scan   : {0}: {1} folder(s), {2} link(s) skipped, {3} folder(s) walked one by one' -f $Root, $scan.Folders, $scan.Links, $scan.Special.Count) -Level Detail -FileOnly
    $failures = 0
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        if (-not $scan.Special.Contains($dir)) {
            $failures += (Invoke-GrantWithRetry -Path $dir -Grants $Grants -Recurse -DriveLetter $DriveLetter).Failures
            continue
        }
        $failures += (Invoke-GrantWithRetry -Path $dir -Grants $Grants -DriveLetter $DriveLetter).Failures
        if ($scan.Unlisted.Contains($dir)) { continue }
        $entries = Get-DirectoryEntries $dir
        if ($null -eq $entries) { continue }
        foreach ($e in $entries) {
            if (Test-IsLinkEntry $e) { continue }
            $p = ConvertFrom-LongPath $e.FullName
            if ($e.PSIsContainer) {
                $stack.Push($p)
            } else {
                $failures += (Invoke-GrantWithRetry -Path $p -Grants $FileGrants -DriveLetter $DriveLetter).Failures
            }
        }
    }
    return $failures
}

function Invoke-VerifyAndRepair {
    # Walks the first VerifyDepth levels below a profile root. Any folder
    # missing the ACE gets Invoke-SafeTreeGrant on that subtree, and the walk
    # does not descend into it.
    param([string]$ProfilePath, [string[]]$Sids, [string]$Access, [string[]]$Grants, [string[]]$FileGrants, [string]$DriveLetter)
    $failures = 0
    $repaired = 0
    $checked = 0
    $queue = New-Object System.Collections.Generic.Queue[object]
    $queue.Enqueue([pscustomobject]@{ Path = $ProfilePath; Depth = 0 })
    while ($queue.Count -gt 0) {
        $node = $queue.Dequeue()
        $checked++
        if (-not (Test-PathOnDrive -Path $node.Path -DriveLetter $DriveLetter)) {
            Write-Log ('Skipped path outside the mounted volume: ' + $node.Path) -Level Warn
            continue
        }
        if (-not (Test-HasAllSids -Path $node.Path -Sids $Sids -Access $Access)) {
            $f = Invoke-SafeTreeGrant -Root $node.Path -Grants $Grants -FileGrants $FileGrants -DriveLetter $DriveLetter
            $repaired++
            if ($f -gt 0) {
                $failures += $f
                Write-Log ('Repair left {0} failure(s) under {1}' -f $f, $node.Path) -Level Warn -FileOnly
            }
            continue
        }
        if ($node.Depth -lt $script:VerifyDepth) {
            foreach ($c in @(Get-ChildDirectories $node.Path)) {
                $queue.Enqueue([pscustomobject]@{ Path = $c; Depth = $node.Depth + 1 })
            }
        }
    }
    [pscustomobject]@{ Failures = $failures; Repaired = $repaired; Checked = $checked }
}

function Read-Marker {
    param([string]$Root)
    $path = Join-Path $Root $script:MarkerName
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { $json = [IO.File]::ReadAllText($path) } catch { return $null }
    return (ConvertFrom-MarkerJson $json)
}

function Write-Marker {
    param([string]$Root, [object]$Marker)
    $path = Join-Path $Root $script:MarkerName
    try {
        if (Test-Path -LiteralPath $path) {
            # .NET refuses to overwrite a Hidden file, so clear it first.
            [IO.File]::SetAttributes($path, [IO.FileAttributes]::Normal)
        }
        [IO.File]::WriteAllText($path, (ConvertTo-MarkerJson $Marker), [Text.Encoding]::ASCII)
        [IO.File]::SetAttributes($path, [IO.FileAttributes]::Hidden)
        return $true
    } catch {
        Write-Log ('Could not write the state marker: ' + $_.Exception.Message) -Level Warn
        return $false
    }
}

function Invoke-PermissionPass {
    param(
        [string]$DriveLetter,
        [string]$TargetSid,
        [string]$ImagePath,
        [string]$AccessLevel,
        [bool]$AllUsers,
        [bool]$DeepMode,
        [bool]$AccessGiven
    )
    $sids = @($TargetSid)
    if ($AllUsers) { $sids += $script:AllUsersSid }

    $marker = Read-Marker -Root ($DriveLetter + ':\')
    if (-not $AccessGiven) {
        $recorded = Get-RecordedAccess -Marker $marker -Sids $sids
        if ($recorded -and $recorded -ne $AccessLevel) {
            Write-Log ('Access : keeping {0} from the last pass on this diff.' -f $recorded) -Level Detail
            $AccessLevel = $recorded
        }
    }

    $grants = Get-GrantArguments -Sids $sids -Access $AccessLevel
    $fileGrants = Get-GrantArguments -Sids $sids -Access $AccessLevel -NoInherit
    # \Users only needs to be listable. Each profile root gets its own grant.
    $listGrants = Get-GrantArguments -Sids $sids -Access 'RX' -NoInherit

    $higher = Get-HigherGrantedAccess -Marker $marker -Sids $sids -Access $AccessLevel
    if ($higher) {
        Stop-Tool 1 ('This diff already grants {0}. Run with -Reset to apply {1}.' -f $higher, $AccessLevel)
    }
    if (-not $DeepMode -and (Test-MarkerComplete -Marker $marker -Sids $sids -Access $AccessLevel)) {
        Write-Log 'Perms  : already granted for this user on this diff, skipping.' -Level Detail
        return 0
    }

    $usersPath = $DriveLetter + ':\Users'
    $totalFailures = 0
    $script:FailureStats = @{ AccessDenied = 0; NotFound = 0; Other = 0 }
    $script:FirstFailure = ''
    $sw = [Diagnostics.Stopwatch]::StartNew()

    if (-not (Test-Path -LiteralPath $usersPath)) {
        Write-Log ('No \Users folder on ' + $DriveLetter + ':, nothing to unlock.') -Level Warn
    } elseif (Test-IsReparsePoint $usersPath) {
        Write-Log ($usersPath + ' is a link, refusing to change it.') -Level Warn
        $totalFailures++
    } else {
        Write-Log 'Perms  : unlocking profile folders (first mount for this user may take a moment)...' -Level Info
        if (Test-HasAllSids -Path $usersPath -Sids $sids -Access 'RX') {
            Write-Log 'Perms  : \Users already lists for this user.' -Level Detail
        } elseif (Test-ListableByEveryUser -Path $usersPath -TargetSids $sids) {
            Write-Log 'Perms  : \Users already lists for every user, no grant needed.' -Level Detail
        } else {
            $res = Invoke-GrantWithRetry -Path $usersPath -Grants $listGrants -DriveLetter $DriveLetter
            $totalFailures += $res.Failures
        }
        $profiles = @(Get-ChildDirectories $usersPath)
        if ($DeepMode) {
            Write-Log ('Deep   : full walk of {0} profile(s).' -f $profiles.Count) -Level Info
        }

        foreach ($p in $profiles) {
            $name = [IO.Path]::GetFileName($p)
            if ($DeepMode) {
                $f = Invoke-SafeTreeGrant -Root $p -Grants $grants -FileGrants $fileGrants -DriveLetter $DriveLetter
                $totalFailures += $f
                if ($f -gt 0) {
                    Write-Log ('  {0}: {1} failure(s)' -f $name, $f) -Level Warn
                } else {
                    Write-Log ('  {0}: ok' -f $name) -Level Ok
                }
                continue
            }
            # The root grant propagates to everything that inherits. Skip it
            # when the ACE is already there, so a retry costs a walk, not a
            # full propagation.
            $f = 0
            if (-not (Test-HasAllSids -Path $p -Sids $sids -Access $AccessLevel)) {
                $f += (Invoke-GrantWithRetry -Path $p -Grants $grants -DriveLetter $DriveLetter).Failures
            }
            $v = Invoke-VerifyAndRepair -ProfilePath $p -Sids $sids -Access $AccessLevel -Grants $grants -FileGrants $fileGrants -DriveLetter $DriveLetter
            $f += $v.Failures
            $totalFailures += $f
            if ($f -gt 0) {
                Write-Log ('  {0}: {1} failure(s), {2} subtree(s) repaired' -f $name, $f, $v.Repaired) -Level Warn
            } else {
                Write-Log ('  {0}: ok ({1} folders checked, {2} subtree(s) repaired)' -f $name, $v.Checked, $v.Repaired) -Level Ok
            }
        }
    }

    $summary = ''
    if ($totalFailures -gt 0) { $summary = ' (' + (Format-FailureSummary -Total $totalFailures -Stats $script:FailureStats) + ')' }
    Write-Log ('Perms  : finished in {0:N1} s, {1} failure(s){2}.' -f $sw.Elapsed.TotalSeconds, $totalFailures, $summary) -Level Detail

    $parent = Get-Item -LiteralPath $ImagePath -Force
    if (-not $marker) { $marker = New-Marker -Version $ScriptVersion -ParentSize $parent.Length -ParentLastWriteUtc $parent.LastWriteTimeUtc }
    $marker.scriptVersion = $ScriptVersion
    $marker.parentSize = $parent.Length
    $marker.parentLastWriteUtc = $parent.LastWriteTimeUtc.ToString('o')
    $marker.failureCount = $totalFailures
    $now = Get-Date
    foreach ($s in $sids) {
        $marker = Set-MarkerGrant -Marker $marker -Sid $s -Access $AccessLevel -Complete ($totalFailures -eq 0) -Failures $totalFailures -Machine $env:COMPUTERNAME -When $now
    }
    $null = Write-Marker -Root ($DriveLetter + ':\') -Marker $marker
    return $totalFailures
}

# ------------------------------------------------------------
#  Main
# ------------------------------------------------------------

function Invoke-ClearReadOnly {
    param([string]$ImagePath, [string]$DiffPath)
    try {
        Set-ItemProperty -LiteralPath $ImagePath -Name IsReadOnly -Value $false -ErrorAction Stop
        Write-Log 'Parent : read-only flag cleared.' -Level Ok
        if (Test-Path -LiteralPath $DiffPath) {
            Write-Log 'Any write to the parent breaks the existing diff. Run with -Reset afterwards if you change it.' -Level Warn
        }
    } catch {
        Stop-Tool 1 ('Could not clear read-only: ' + $_.Exception.Message)
    }
}

function Mount-Image {
    param([string]$ImagePath, [string]$DiffPath)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $before = @(Get-FixedDriveSnapshot | ForEach-Object { $_.Letter })
    $created = $false

    Protect-ParentImage $ImagePath

    if (-not (Test-Path -LiteralPath $DiffPath)) {
        Write-Log 'Status : First run, creating differencing disk...' -Level Info
        if (-not (New-DiffDisk -ImagePath $ImagePath -DiffPath $DiffPath)) {
            Stop-Tool 1 'Could not create a differencing disk. Enabling Hyper-V Management Tools in Windows Features gives a second method.'
        }
        $created = $true
    } else {
        Write-Log 'Diff   : existing diff found.' -Level Detail
    }

    Write-Log 'Status : Mounting...' -Level Info
    try {
        Mount-DiskImage -ImagePath $DiffPath -ErrorAction Stop | Out-Null
    } catch {
        $msg = $_.Exception.Message
        if ($created) {
            Remove-Item -LiteralPath $DiffPath -Force -ErrorAction SilentlyContinue
            Stop-Tool 1 ('Failed to mount: ' + $msg)
        }
        if ($msg -match 'parent|mismatch|chain') {
            Write-Log ('Mount error: ' + $msg) -Level Detail -FileOnly
            Stop-Tool 1 'The image changed since this diff was created. Run with -Reset.'
        }
        Stop-Tool 1 ('Failed to mount: ' + $msg + ' If the image was modified, run with -Reset.')
    }

    $diskNumber = Wait-DiskAttach $DiffPath
    if ($null -eq $diskNumber) {
        Dismount-DiskImage -ImagePath $DiffPath -ErrorAction SilentlyContinue | Out-Null
        Stop-Tool 1 'Disk did not attach within the expected time.'
    }
    Write-Log ('Disk   : attached as disk {0}.' -f $diskNumber) -Level Detail

    Repair-DiskOnline $diskNumber

    $new = @(Wait-NewDrives -Before $before)
    if ($new.Count -eq 0) {
        Write-Log 'No letter auto-assigned, assigning one with diskpart...' -Level Warn
        $new = @(Add-LetterWithDiskPart $diskNumber)
    }
    Write-Log ('Mount  : {0:N1} s' -f $sw.Elapsed.TotalSeconds) -Level Detail -FileOnly
    return $new
}

function Resolve-TargetLetter {
    param([object[]]$NewDrives)
    $notReady = @($NewDrives | Where-Object { -not $_.Ready })
    foreach ($d in $notReady) {
        if (Test-BitLockerLocked $d.Letter) {
            Write-Log ('Volume {0}: is BitLocker-locked.' -f $d.Letter) -Level Error
            Write-Host ''
            Write-Host (' Unlock it first: double-click {0}: in Explorer and enter the password or recovery key,' -f $d.Letter) -ForegroundColor Yellow
            Write-Host ('   or run: manage-bde -unlock {0}: -RecoveryPassword <48-digit key>' -f $d.Letter) -ForegroundColor Yellow
            Write-Host ' Then run VHDOneClick again with -Mount to finish setup.' -ForegroundColor Yellow
            Stop-Tool 3
        }
        Write-Log ('Volume {0}: appeared but is not ready.' -f $d.Letter) -Level Warn
    }
    $ready = @($NewDrives | Where-Object { $_.Ready } | ForEach-Object { $_.Letter })
    if ($ready.Count -eq 0) { Stop-Tool 1 'No readable volume appeared on the mounted image.' }

    $info = @(Get-VolumeInfo $ready)
    foreach ($v in $info) {
        Write-Log ('Volume {0}: {1:N1} GB{2}{3}' -f $v.Letter, ($v.Size / 1GB), ($(if ($v.HasSystem32) { ', Windows' } else { '' })), ($(if ($v.HasUsers) { ', Users' } else { '' }))) -Level Detail
    }
    $pick = Select-TargetVolume $info
    Write-Log ('Target : {0}: ({1})' -f $pick.Volume.Letter, $pick.Reason) -Level Info
    return $pick.Volume
}

function Invoke-Main {
    $ErrorActionPreference = 'Stop'

    if ($ShowVersion) {
        Write-Host ('VHDOneClick ' + $ScriptVersion)
        return
    }

    if ($Mount -and $Unmount) { Stop-Tool 1 '-Mount and -Unmount cannot be used together.' }
    if ($Reset -and $Unmount) { Stop-Tool 1 '-Reset and -Unmount cannot be used together.' }
    if ($ClearReadOnly -and ($Mount -or $Reset)) { Stop-Tool 1 '-ClearReadOnly runs on its own. Do not combine it with -Mount or -Reset.' }
    if ($Sid -and -not (Test-SidString $Sid)) { Stop-Tool 1 ('Not a valid SID: ' + $Sid) }
    # icacls refuses to grant a SID it cannot resolve ("No mapping between
    # account names and security IDs was done"), so fail here, before mounting.
    if ($Sid -and (Get-SidDisplayName $Sid) -eq '(unresolved)') {
        Stop-Tool 1 ('This machine cannot resolve {0} to an account, and icacls will not grant a SID it cannot resolve. Pass the SID of an account this machine knows.' -f $Sid)
    }

    if (-not (Test-IsAdmin)) {
        Stop-Tool 1 'Administrator rights are required to mount disk images. Run as administrator.'
    }

    Write-Host ''
    Write-Log ('VHDOneClick ' + $ScriptVersion) -Level Detail
    $base = Get-BaseFolder -ScriptRoot $script:LoadScriptRoot
    $imagePath = Resolve-ImagePath -ImageArg $Image -BaseFolder $base
    $diffPath = Get-DiffPath $imagePath
    Initialize-Log $imagePath
    Write-Log ('Image  : ' + $imagePath) -Level Info
    Write-Log ('Diff   : ' + $diffPath) -Level Detail

    $legacySentinel = $diffPath + '.perms_done'
    $legacyDiff = [IO.Path]::Combine([IO.Path]::GetDirectoryName($imagePath), [IO.Path]::GetFileNameWithoutExtension($imagePath) + '.diff.vhdx')
    if (Test-Path -LiteralPath $legacySentinel) {
        Write-Log ('Found an old v1 sentinel ({0}). It is no longer used and can be deleted.' -f [IO.Path]::GetFileName($legacySentinel)) -Level Detail
    }

    if ($ClearReadOnly) {
        Invoke-ClearReadOnly -ImagePath $imagePath -DiffPath $diffPath
        return
    }

    $attached = Get-DiffAttached $diffPath
    $permissionFlags = [bool]($Deep -or $GrantAllUsers -or $Sid -or $script:AccessGiven)
    $action = Resolve-Action -Mount ([bool]$Mount) -Unmount ([bool]$Unmount) -Reset ([bool]$Reset) -PermissionFlags $permissionFlags -Attached $attached

    if ($action -eq 'unmount') {
        if (-not $attached) {
            Write-Log 'Status : not mounted, nothing to do.' -Level Ok
            return
        }
        Write-Log 'Status : Mounted -> Unmounting...' -Level Info
        Dismount-Diff $diffPath
        return
    }

    if ($action -eq 'reset') {
        if ($attached) {
            Write-Log 'Reset  : unmounting...' -Level Info
            Dismount-Diff $diffPath -ForReset
            $attached = $false
        }
        if (Test-Path -LiteralPath $diffPath) {
            try {
                Remove-Item -LiteralPath $diffPath -Force -ErrorAction Stop
                Write-Log 'Reset  : diff deleted, a fresh one will be created.' -Level Info
            } catch {
                Stop-Tool 1 ('Could not delete the diff: ' + $_.Exception.Message)
            }
        }
    }

    if ($diffPath -ne $legacyDiff -and (Test-Path -LiteralPath $legacyDiff)) {
        Write-Log ('An old {0} from v1 sits next to this .vhd. v2 uses {1}. Delete the old one when you no longer need it.' -f [IO.Path]::GetFileName($legacyDiff), [IO.Path]::GetFileName($diffPath)) -Level Warn
    }

    if ($attached) {
        Write-Log 'Status : already mounted, checking permissions.' -Level Info
        $letters = @(Get-AttachedDiskLetters $diffPath)
        if ($letters.Count -eq 0) {
            Stop-Tool 1 'The diff is mounted but its drive letters could not be read. Unmount it and run again.'
        }
        $newDrives = @(Get-FixedDriveSnapshot | Where-Object { $letters -contains $_.Letter })
    } else {
        $newDrives = @(Mount-Image -ImagePath $imagePath -DiffPath $diffPath)
    }

    $target = Resolve-TargetLetter $newDrives
    $letter = $target.Letter

    $sidPick = Get-TargetSid -OverrideSid $Sid
    Write-Log ('User   : {0} {1} (from {2})' -f $sidPick.Sid, (Get-SidDisplayName $sidPick.Sid), $sidPick.Source) -Level Detail

    $failures = Invoke-PermissionPass -DriveLetter $letter -TargetSid $sidPick.Sid -ImagePath $imagePath -AccessLevel $Access -AllUsers ([bool]$GrantAllUsers) -DeepMode ([bool]$Deep) -AccessGiven $script:AccessGiven

    $root = $letter + ':\'
    try {
        Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList $root
    } catch {
        Write-Log ('Could not open Explorer: ' + $_.Exception.Message) -Level Warn
    }

    Write-Host ''
    Write-Log ('Opened : {0} ({1:N1} GB)' -f $root, ($target.Size / 1GB)) -Level Ok
    if ($failures -gt 0) {
        Write-Log ('{0} permission failure(s): {1}. Run VHDOneClick with -Mount to retry. Details in the log.' -f $failures, (Format-FailureSummary -Total $failures -Stats $script:FailureStats)) -Level Warn
        if ($script:FirstFailure) { Write-Log ('First  : ' + $script:FirstFailure) -Level Warn }
        $script:ExitCode = 2
        Wait-OnError
        return
    }
    Write-Log 'Done. Run VHDOneClick again to unmount.' -Level Detail
}

function Main {
    try {
        Invoke-Main | Out-Null
        if ($script:ExitCode -eq 0) { Wait-OnSuccess }
    } catch {
        if ("$_" -ne 'VHDOneClick.Stop') {
            Write-Log ('Unexpected error: ' + $_.Exception.Message) -Level Error
            Write-Log ('Type   : ' + $_.Exception.GetType().FullName) -Level Detail -FileOnly
            Write-Log ('Where  : ' + $_.InvocationInfo.PositionMessage) -Level Detail -FileOnly
            Write-Log ('Detail : ' + $_.Exception.ToString()) -Level Detail -FileOnly
            Write-Log ($_.ScriptStackTrace) -Level Detail -FileOnly
            $script:ExitCode = 1
        }
        if ($script:ExitCode -ne 0) { Wait-OnError }
    }
    if ($script:LogFile -and $script:ExitCode -ne 0) {
        Write-Host (' Log    : ' + $script:LogFile) -ForegroundColor DarkGray
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    Main
    exit $script:ExitCode
}
