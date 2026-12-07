# Changes

2026.12.07 - Release packaging

* Releases carry three files: VHDOneClick.exe, VHDOneClick-scripts.zip and SHA256SUMS.txt, plus GitHub's own source code zips. The loose .bat and .ps1 are gone; the scripts zip holds the stamped .ps1, the .bat, README and LICENSE
* The release run unpacks the zip and checks what ships: all four files present, the .ps1 prints the tag's version, the .bat matches the tagged one, and the second integration run uses the .ps1 from the zip
* README: unblock the zip before extracting, so the scripts run without a security prompt

Reasons for changes: almost everyone takes the exe, browsers warn on a downloaded .bat but not on a zip, and two loose script files next to the exe made the release page harder to read.

2026.12.06 - Performance / Bug fixes / Release workflow

* \Users is left alone when a group every user is in (Everyone, Authenticated Users, INTERACTIVE, BUILTIN\Users) can already list it. Any ACL change on \Users makes Windows re-check inheritance under every profile, which cost about 400 s on a 445 GB image
* An access-denied entry deep inside a recursive grant gets takeown and a grant on that entry alone, up to 500 per subtree. Before, the tool took ownership of the subtree root and reran the whole grant, which never reached the entry, so those failures came back on every retry
* Folders are listed with plain paths, and only folders past 240 characters try the `\\?\` form. Windows PowerShell 5.1 rejects `\\?\` in Get-ChildItem, so every folder used to throw once before the plain retry; a long folder now logs why it was granted without being listed
* The "First" failure line shows icacls' own message without "exit 0", which icacls returns with /C even when entries fail
* Releases are made on GitHub: create and publish the release with its tag on the Releases page, then run the Release workflow by hand on that tag. It builds from the tag, attaches the exe, the stamped .ps1, the .bat, the zip and SHA256SUMS.txt with --clobber, and merges generated notes between markers into the release body, keeping hand-written text. Reruns replace the files and the generated block
* Release notes quote every changes.md entry added since the previous tag. Any version suffix counts as a pre-release in the notes too
* Integration test: \Users check accepts an existing every-user ACE, and a SYSTEM-only file deep in a /T subtree must get its ACE after -Deep

Reasons for changes: a CI-built exe against a real image showed 400 s spent re-propagating \Users, 5 failures that retries could never fix, and a listing error on every folder. Releases now follow the same run-by-hand flow as my other projects.

2026.12.06 - Bug fixes

* -Sid with a SID this machine cannot resolve now stops before mounting with a plain message. icacls refuses such SIDs ("No mapping between account names and security IDs was done"), which used to fail every grant after the image was already mounted
* Integration test grants to a temporary local user it creates and deletes, instead of a made-up SID, and checks that an unresolvable -Sid is refused up front
* Integration test: native commands whose stderr is captured run with ErrorActionPreference relaxed, since Windows PowerShell 5.1 turns that stderr into a terminating error

Reasons for changes: the preflight added earlier today showed icacls rejecting the test's made-up SID, which explained every failed grant in the first CI run.

2026.12.06 - Diagnostics

* When a permission pass has failures, the console also prints the first one: the icacls exit code, the path and icacls' own message
* Integration test: an icacls preflight grants the test SID on a plain folder before anything else, and the tool's logs are printed when any check fails, before the work folder is deleted

Reasons for changes: the first CI run of the integration test showed every grant failing, but the only record of why was the tool's log, which the test deletes during cleanup.

2026.12.02 - Security patches / Backend overhaul / UX fixes

* Recursive grants no longer give icacls /T a folder the tool has not listed first. /T walked into junctions despite /L and changed ACLs on the host drive. Clean subtrees still go to /T in one call; folders holding a link, a path near 260 characters or an unlistable folder get walked one entry at a time
* A folder entry counts as a link when its reparse tag is a name surrogate (junctions, directory symlinks, volume mount points, WSL links), read with fsutil. Unreadable tags count as links. OneDrive placeholder folders get walked. File symlinks are granted with /L, which changes the link and never its target
* -Deep uses the same safe walk, one profile at a time, and gets the takeown fallback on access denied. The four parallel icacls processes, their temp files and the "Argument types do not match" crash (a Windows PowerShell 5.1 bug with @() on a generic List) are gone
* Paths at 240 characters or more go through the `\\?\` prefix for listing, Get-Acl, icacls, takeown and fsutil. The path guard is now a string check that works past MAX_PATH and refuses . and .. segments
* \Users gets a non-inheritable RX grant instead of an inheritable one
* Profile roots, \Users and repaired folders are only granted when the ACE (at the requested level) is missing, so a retry after failures costs a walk instead of a full propagation
* Failure summary split by cause: access denied, not found or path too long, other
* -Deep, -Access, -GrantAllUsers and -Sid no longer unmount a mounted image; they re-run the pass like -Mount
* Lowering -Access on an existing diff stops with "This diff already grants F. Run with -Reset to apply RX." instead of silently keeping the higher level
* Unexpected errors log the exception type, position and full .NET stack
* No "Diff kept" message during -Reset; the failure warning says to run with -Mount
* Comment-based help, so -? documents every parameter
* Releases include VHDOneClick-Main.ps1 (stamped) and VHDOneClick-Entrypoint.bat built from the release tag, with hashes and provenance. The release checks HEAD is the tag commit, smoke-tests the .ps1, and checks the .bat matches the tagged file
* CI: hygiene check filters by extension, exits 0 on success, matches its build/out/.git exclusion below the repo root and fails on zero files. The integration test runs on every push, and on release against both the exe and the stamped .ps1
* Integration test adds a directory symlink, a file symlink and a volume mount point aimed at the host, a SYSTEM-only folder, a protected folder past MAX_PATH, the -Deep path, flags on a mounted image, and the access downgrade guard
* Release workflow: any version suffix marks a pre-release; the SignPath token is read by one config step instead of sitting in the job environment

Reasons for changes: a -Deep run against a real backup crashed. Once fixed, its log showed icacls following the image's junctions into the host's C:\Users\Default, so the junction claim in the 2026.11.11 entry was wrong for recursive grants. The rest came out of the same review.

2026.11.11 - Backend overhaul / Security patches

* Permission pass now grants the interactive user's SID (owner of explorer.exe in the session) on each profile root, instead of re-granting BUILTIN\Administrators, which Explorer cannot use while non-elevated
* Verify-and-repair walk over the first three levels of each profile, with a recursive grant only on subtrees that have protected ACLs; takeown /a on one folder and one retry on access denied
* -Deep runs the full recursive grant, four profiles at a time
* Every icacls call passes /L, enumeration skips reparse points, takeown never recurses, and any path outside the mounted drive is refused, so junctions can no longer redirect ACL changes onto the host
* icacls output and exit codes are captured and parsed; failures leave the user marked incomplete so the next mount retries
* Completion state moved from a sidecar .perms_done file into a hidden X:\.vhdoneclick.json inside the diff, tracked per SID, so a new diff or a new machine reruns the pass
* Parent image is set read-only before the diff is created or attached; -ClearReadOnly undoes it
* Logs written to VHDOneClick-logs next to the image, 10 newest kept, %TEMP% fallback
* Image selection prompts when a folder has more than one image instead of silently picking the largest; -Image picks directly
* .vhd parents get a .diff.vhd diff
* Target volume is the one with \Windows\System32, then \Users, then the largest
* Signature collisions (mounting on the source machine) get a new disk GUID or signature on the diff; offline and read-only disks are brought online
* Locked BitLocker volumes print an unlock hint
* Polling every 200 ms instead of 1 s sleeps; fixed the drive-letter fallback ($_[0] on DriveInfo) and added TB to the diskpart size parser
* diskpart commands go over stdin, with a create-new file under %SystemRoot%\Temp as fallback
* System tools run from System32 by full path
* New parameters: -Image, -Mount, -Unmount, -Reset, -GrantAllUsers, -Access, -Deep, -ClearReadOnly, -Sid, -ShowVersion
* Batch launcher uses fltmc for the admin check and passes arguments through
* Script restructured into functions with a guarded Main so Pester can test it
* Release exe is now a PS2EXE build that embeds the script, replacing the WinRAR SFX
* GitHub Actions: ci.yml (hygiene, PSScriptAnalyzer, Pester, test build) and release.yml (tag build, integration test, optional SignPath signing, SHA256SUMS, provenance attestation, release notes from git log since the previous tag)
* Added tests, tools, .gitattributes, maintenance.md, changes.md; README rewritten

Reasons for changes: the permission step did not work, since Explorer runs non-elevated and the Administrators grant was a no-op. The old recursive takeown and icacls could follow junctions onto the host's own C:\Users. The sidecar sentinel skipped the fix after a diff was deleted or carried to another machine. Releases were hand-built.

2026.04.27 - Initial release (v1.0.0 to v1.2.0)

* Mount toggle with a differencing disk, largest-volume selection, diskpart drive-letter fallback
* takeown and icacls over X:\Users with a .perms_done sentinel
* WinRAR SFX exe
* README, GPL-3.0 license, .gitignore

Reasons for changes: first version, for handing Macrium backups to people who need files off them.
