<#
.SYNOPSIS
Approves the signing job of a release run and sends it your SimplySign code.

.DESCRIPTION
Run it from the folder of the repository whose release you are signing; it
follows that repository's release run on GitHub. When the run waits for the
code-signing approval it shows what you would sign (repository, version,
branch, commit, the commits since the previous release tag, and the exact files,
read from the run's unsigned artifact) and asks you to approve (no rejects the
run); when the signing job waits for the phone code it asks for the code (shown
large, grouped 3 + 3 like the phone app) and puts it in that run attempt's own
SIMPLYSIGN_CODE_<run id>_<attempt> mailbox, then confirms the runner picked it
up (see README.md). Requires an authenticated GitHub CLI. A fine-grained token
needs, on that repository: Actions read, Contents read, Deployments read and
write (to approve), and Environments read and write (to send the code).

.EXAMPLE
gh release-signing approve -Tag v0.4.0

.EXAMPLE
gh release-signing approve -RunId 43454305882

.EXAMPLE
gh release-signing approve -Workflow self-test.yml
#>
[CmdletBinding()]
param(
    [ValidatePattern('^v\d+\.\d+\.\d+$')]
    [string]$Tag = "",

    [long]$RunId = 0,

    # The calling workflow that runs sign.yml.
    [string]$Workflow = 'release.yml',

    [ValidateRange(5, 180)]
    [int]$TimeoutMinutes = 60
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts\FilePatterns.ps1')
$environmentName = 'code-signing'
# The signing job's waiting step in sign.yml ends with this text. It is
# matched as text because the step name's leading emoji is easy to garble.
$waitingStepName = 'Waiting for your SimplySign code'

# Runs gh and returns its output, or $null for "HTTP 404" when -AllowNotFound.
function Invoke-Gh {
    param([Parameter(Mandatory = $true)][string[]]$Arguments, [string]$InputText = '', [switch]$AllowNotFound)
    # gh writes UTF-8; Windows PowerShell would otherwise decode it with the console's code page.
    $consoleEncoding = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    # Windows PowerShell turns redirected native stderr into errors, so collect it without stopping.
    $ErrorActionPreference = 'Continue'
    try {
        $output = if ($InputText) { $InputText | gh @Arguments 2>&1 } else { gh @Arguments 2>&1 }
    }
    finally {
        [Console]::OutputEncoding = $consoleEncoding
    }
    # Keep stderr (notices, errors) out of the returned stdout, which callers parse as JSON.
    $stdout = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $stderr = ($output | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
    if ($LASTEXITCODE -eq 0) { return $stdout }
    if ($AllowNotFound -and $stderr -match 'HTTP 404') { return $null }
    throw "gh $($Arguments[0..1] -join ' ') failed: $stderr"
}

# Output: grey lines are progress, green lines are good news, and a yellow box
# with a beep is the only time the owner has to do something. The window title
# says the same, so the window can be found from the taskbar.
function Set-Title([string]$Text) {
    try { $Host.UI.RawUI.WindowTitle = "Release signing - $Text" } catch { }
}

function Write-Activity([string]$Text) {
    Write-Host "$(Get-Date -Format 'HH:mm:ss')  $Text" -ForegroundColor DarkGray
}

function Write-Good([string]$Text) {
    Write-Host $Text -ForegroundColor Green
}

# -Body writes the box's own content between the title and the closing bar.
function Show-Banner {
    param([ValidateSet('Action', 'Success', 'Failure')][string]$Kind, [string]$Title, [string[]]$Lines = @(), [scriptblock]$Body)
    $colour = @{ Action = 'Yellow'; Success = 'Green'; Failure = 'Red' }[$Kind]
    $label = @{ Action = 'ACTION NEEDED'; Success = 'DONE'; Failure = 'FAILED' }[$Kind]
    $bar = '=' * 76
    Set-Title "$label - $Title"
    Write-Host ''
    Write-Host $bar -ForegroundColor $colour
    Write-Host "  >>> $label`: $Title".PadRight(76) -ForegroundColor Black -BackgroundColor $colour
    foreach ($line in $Lines) { Write-Host "  $line" -ForegroundColor $colour }
    if ($Body) { & $Body }
    Write-Host $bar -ForegroundColor $colour
    if ($Kind -eq 'Action') {
        try { [Console]::Beep(880, 200); [Console]::Beep(1175, 300) } catch { }
    }
}

function Get-GhJson {
    param([Parameter(Mandatory = $true)][string]$Path)
    return Invoke-Gh -Arguments @('api', $Path) | ConvertFrom-Json
}

function Find-ReleaseRun {
    $deadline = (Get-Date).AddMinutes(3)
    while ((Get-Date) -lt $deadline) {
        $runs = Invoke-Gh -Arguments @('run', 'list', '--workflow', $Workflow, '--limit', '10', '--json', 'databaseId,status,headBranch,event') | ConvertFrom-Json
        $run = @($runs) | Where-Object { $_.status -ne 'completed' -and (-not $Tag -or ($_.event -eq 'push' -and $_.headBranch -eq $Tag)) } | Select-Object -First 1
        if ($run) { return [long]$run.databaseId }
        Write-Host 'No running release found yet; checking again in 10 seconds...'
        Start-Sleep -Seconds 10
    }
    throw "No running $Workflow run found. Pass -RunId for a run started another way."
}

# With -Tag, refuse a run that is not the push of exactly that tag at its commit.
function Assert-RunBuildsTag($run) {
    if (-not $Tag) { return }
    $ref = Get-GhJson "repos/$repository/git/ref/tags/$Tag"
    $tagCommit = if ($ref.object.type -eq 'tag') { (Get-GhJson "repos/$repository/git/tags/$($ref.object.sha)").object.sha } else { $ref.object.sha }
    if ($run.event -ne 'push' -or $run.head_branch -ne $Tag -or $run.head_sha -ne $tagCommit) {
        throw "Run $RunId ($($run.event) of '$($run.head_branch)' at $($run.head_sha)) is not the push of tag $Tag at $tagCommit. Nothing was approved or sent."
    }
}

# --- The approval screen: what this run would sign. ---
# Every section reads GitHub on its own and reports its own failure, so a detail that cannot be
# read never blocks the approval.
function Write-ReleaseDetails($run) {
    $tagName = if ($run.event -eq 'push' -and $run.head_branch -match '^v\d+\.\d+\.\d+$') { $run.head_branch } else { '' }
    Write-Host ''
    Write-Field 'Repository' $repository
    if ($tagName) { Write-Field 'Version' $tagName 'Cyan' } else { Write-Field 'Version' 'none' 'Yellow' "(not a tag build: $($run.event))" 'Yellow' }
    Invoke-DetailSection 'Branch' { Write-BranchField $run $tagName }
    $subject = ($run.head_commit.message -split "`n")[0]
    Write-Field 'Commit' $run.head_sha.Substring(0, 7) 'Cyan' "$subject  ($($run.head_commit.author.name))" 'White'
    Write-Field 'Started by' $run.triggering_actor.login 'White' "($($run.event), $(([datetime]$run.run_started_at).ToLocalTime().ToString('HH:mm')))"
    Write-Field 'Run' $runUrl 'Gray'
    Invoke-DetailSection 'Changes' { Write-Changes $run $tagName }
    Invoke-DetailSection 'Files to sign' { Write-SignedFiles $run }
    Write-Host ''
}

function Invoke-DetailSection([string]$Name, [scriptblock]$Section) {
    try { & $Section }
    catch { Write-Host "  $Name could not be read: $(ConvertTo-SafeText $_.Exception.Message)" -ForegroundColor Red }
}

# Text from commits, file names and the workflow comes from the repository: control and format
# characters (escape sequences, bidi overrides) are dropped so it cannot move the cursor,
# recolour the console or reorder what you read.
function ConvertTo-SafeText([string]$Text) {
    return $Text -replace '[\p{Cc}\p{Cf}]', ' '
}

function Write-Field([string]$Label, [string]$Value, [string]$Colour = 'White', [string]$Note = '', [string]$NoteColour = 'DarkGray') {
    Write-Host ('  {0,-12} ' -f $Label) -ForegroundColor DarkGray -NoNewline
    Write-Host (ConvertTo-SafeText $Value) -ForegroundColor $Colour -NoNewline
    if ($Note) { Write-Host "   $(ConvertTo-SafeText $Note)" -ForegroundColor $NoteColour -NoNewline }
    Write-Host ''
}

function Write-Section([string]$Title) {
    Write-Host ''
    Write-Host "  $(ConvertTo-SafeText $Title)" -ForegroundColor Yellow
}

# A tag build names no branch, so show whether the tag's commit is on the default branch.
function Write-BranchField($run, [string]$TagName) {
    if (-not $TagName) {
        Write-Field 'Branch' $run.head_branch 'Cyan'
        return
    }
    $defaultBranch = (Get-GhJson "repos/$repository").default_branch
    $comparison = Get-GhJson "repos/$repository/compare/$($run.head_sha)...$defaultBranch"
    if ($comparison.status -in @('ahead', 'identical')) {
        Write-Field 'Branch' $defaultBranch 'Cyan' "(tag commit is on $defaultBranch)" 'Green'
    }
    else {
        Write-Field 'Branch' $defaultBranch 'Red' "WARNING: the tag commit is NOT on $defaultBranch" 'Red'
    }
}

function Write-Changes($run, [string]$TagName) {
    $tags = @((Invoke-Gh -Arguments @('api', '--paginate', "repos/$repository/tags", '--jq', '.[].name')) -split "`n")
    $previous = Select-PreviousTag $tags $TagName
    if (-not $previous) {
        Write-Section 'CHANGES - no earlier vX.Y.Z tag, so this is the first release'
        return
    }
    $comparison = Get-GhJson "repos/$repository/compare/$previous...$($run.head_sha)"
    Write-Section "CHANGES since $previous - $($comparison.total_commits) commit(s)"
    $commits = @($comparison.commits)
    [array]::Reverse($commits)
    foreach ($commit in ($commits | Select-Object -First 10)) {
        Write-Host "    $($commit.sha.Substring(0, 7))" -ForegroundColor Cyan -NoNewline
        Write-Host "  $(ConvertTo-SafeText ($commit.commit.message -split "`n")[0])"
    }
    $more = $comparison.total_commits - [Math]::Min(10, $commits.Count)
    if ($more -gt 0) { Write-Host "    ... and $more more" -ForegroundColor DarkGray }
    if ($comparison.total_commits -gt $commits.Count) { Write-Host '    (GitHub lists only the oldest 250 commits; see the run page for the newest)' -ForegroundColor DarkGray }
}

# The highest vX.Y.Z tag below $Current (by version, so v1.10.0 follows v1.9.0), or the highest
# of all when this build has no tag. '' when there is none.
function Select-PreviousTag([string[]]$Names, [string]$Current) {
    $currentVersion = if ($Current) { [version]$Current.Substring(1) } else { $null }
    $candidates = @($Names | Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } |
            Where-Object { -not $currentVersion -or [version]$_.Substring(1) -lt $currentVersion } |
            Sort-Object { [version]$_.Substring(1) } -Descending)
    if ($candidates.Count -eq 0) { return '' }
    return $candidates[0]
}

# Reads which artifact and patterns the calling workflow passes to sign.yml, downloads that
# artifact and lists exactly the files Sign-ReleaseFiles.ps1 would sign.
function Write-SignedFiles($run) {
    $content = (Get-GhJson "repos/$repository/contents/$($run.path)?ref=$($run.head_sha)").content
    $signJobs = @(Get-SignInputs ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($content))))
    if ($signJobs.Count -eq 0) { throw "no job in $($run.path) uses sign.yml" }
    $artifacts = @((Get-GhJson "repos/$repository/actions/runs/$RunId/artifacts").artifacts)
    foreach ($signJob in $signJobs) {
        $files = $signJob.files
        $packages = $signJob.packages
        $artifact = $artifacts | Where-Object { $_.name -eq $signJob.artifact } | Select-Object -First 1
        # A name set by an expression cannot be read here; the run's only artifact must be it.
        if (-not $artifact -and $signJob.artifact -match '\$\{\{' -and $artifacts.Count -eq 1) { $artifact = $artifacts[0] }
        if (-not $artifact) { throw "the run has no artifact named '$($signJob.artifact)'" }
        Write-Section "WILL SIGN - artifact $($artifact.name) ($(Format-Size $artifact.size_in_bytes))"
        if ("$files $packages" -match '\$\{\{') {
            Write-Host '    The patterns are set by a ${{ }} expression, so every file of the artifact is listed:' -ForegroundColor Yellow
            Write-Host "    files: $(ConvertTo-SafeText $files)    packages: $(ConvertTo-SafeText $packages)" -ForegroundColor DarkGray
            $files = '*'
            $packages = ''
        }
        $folder = Join-Path ([IO.Path]::GetTempPath()) "release-signing-preview-$([guid]::NewGuid().ToString('N'))"
        try {
            Invoke-Gh -Arguments @('run', 'download', "$RunId", '--repo', $repository, '--name', $artifact.name, '--dir', $folder) | Out-Null
            Write-SigningList @(Get-SigningList $folder $files $packages)
        }
        finally {
            if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force }
        }
    }
}

# The sign.yml inputs (artifact, files, packages) of each job in a workflow that uses sign.yml.
# Reads the YAML by indentation: plain, quoted and block (| or >) values.
function Get-SignInputs([string]$WorkflowText) {
    $lines = @($WorkflowText -split '\r?\n')
    $indentOf = { param($line) $line.Length - $line.TrimStart().Length }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^(\s*)uses:\s*["'']?[^"''\s]*/sign\.yml(@[^"''\s]*)?["'']?\s*(#.*)?$') { continue }
        $bodyIndent = $Matches[1].Length
        $start = $i
        while ($start -gt 0 -and ($lines[$start - 1].Trim() -eq '' -or (& $indentOf $lines[$start - 1]) -ge $bodyIndent)) { $start-- }
        $end = $i
        while ($end + 1 -lt $lines.Count -and ($lines[$end + 1].Trim() -eq '' -or (& $indentOf $lines[$end + 1]) -ge $bodyIndent)) { $end++ }
        $inputs = @{ artifact = ''; files = '*.exe'; packages = '' }
        $with = @($start..$end | Where-Object { $lines[$_] -match '^\s*with:\s*$' -and (& $indentOf $lines[$_]) -eq $bodyIndent })
        if ($with.Count -gt 0) {
            $j = $with[0] + 1
            while ($j -le $end -and ($lines[$j].Trim() -eq '' -or (& $indentOf $lines[$j]) -gt $bodyIndent)) {
                $keyIndent = & $indentOf $lines[$j]
                if ($lines[$j] -match '^\s*([\w-]+):\s*(.*)$') {
                    $key = $Matches[1]
                    $value = $Matches[2]
                    if ($value -match '^[|>]') {
                        $block = @()
                        while ($j + 1 -le $end -and ($lines[$j + 1].Trim() -eq '' -or (& $indentOf $lines[$j + 1]) -gt $keyIndent)) {
                            $j++
                            $block += $lines[$j].Trim()
                        }
                        $value = ($block | Where-Object { $_ }) -join "`n"
                    }
                    elseif ($value -match '^"([^"]*)"' -or $value -match "^'([^']*)'") { $value = $Matches[1] }
                    else { $value = ($value -replace '\s+#.*$', '').Trim() }
                    if ($inputs.ContainsKey($key)) { $inputs[$key] = $value }
                }
                $j++
            }
        }
        [pscustomobject]$inputs
        $i = $end
    }
}

# What Sign-ReleaseFiles.ps1 would sign in $Folder: loose files, files inside packages, the
# packages themselves, and a problem line for each pattern that matches nothing.
function Get-SigningList([string]$Folder, [string]$Files, [string]$Packages) {
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $root = (Resolve-Path -LiteralPath $Folder).Path.TrimEnd('\')
    $filePatterns = Split-Patterns $Files
    $packagePatterns = Split-Patterns $Packages
    $allFiles = @(Get-ChildItem -LiteralPath $root -Recurse -File | Sort-Object FullName)
    $signedNames = @()
    $relative = { param($file) $file.FullName.Substring($root.Length + 1).Replace('\', '/') }
    foreach ($file in $allFiles | Where-Object { Test-NameMatch $_.Name $filePatterns }) {
        $signedNames += $file.Name
        [pscustomobject]@{ Text = & $relative $file; Size = $file.Length; Note = ''; Problem = '' }
    }
    if ($packagePatterns.Count -gt 0) {
        foreach ($package in $allFiles | Where-Object { Test-NameMatch $_.Name $packagePatterns }) {
            $archive = [IO.Compression.ZipFile]::OpenRead($package.FullName)
            try {
                foreach ($entry in $archive.Entries | Where-Object { $_.Name -and (Test-NameMatch $_.Name $filePatterns) }) {
                    $signedNames += $entry.Name
                    [pscustomobject]@{ Text = "$(& $relative $package) > $($entry.FullName.Replace('\', '/'))"; Size = $entry.Length; Note = ''; Problem = '' }
                }
            }
            finally { $archive.Dispose() }
            [pscustomobject]@{ Text = & $relative $package; Size = $null; Note = 'NuGet package signature'; Problem = '' }
        }
    }
    foreach ($pattern in $filePatterns) {
        if (-not ($signedNames | Where-Object { $_ -like $pattern })) {
            [pscustomobject]@{ Text = ''; Size = $null; Note = ''; Problem = "No file matches '$($pattern -replace '`', '')'; signing will fail" }
        }
    }
    foreach ($pattern in $packagePatterns) {
        if (-not ($allFiles | Where-Object { $_.Name -like $pattern })) {
            [pscustomobject]@{ Text = ''; Size = $null; Note = ''; Problem = "No package matches '$($pattern -replace '`', '')'; signing will fail" }
        }
    }
}

function Write-SigningList($items) {
    $shown = 15
    foreach ($item in ($items | Select-Object -First $shown)) {
        if ($item.Problem) { Write-Host "    $($item.Problem)" -ForegroundColor Red; continue }
        Write-Host ("    {0,-52}" -f (ConvertTo-SafeText $item.Text)) -NoNewline
        if ($null -ne $item.Size) { Write-Host ('{0,9}' -f (Format-Size $item.Size)) -ForegroundColor Gray }
        else { Write-Host "  ($($item.Note))" -ForegroundColor DarkGray }
    }
    if ($items.Count -gt $shown) { Write-Host "    ... and $($items.Count - $shown) more" -ForegroundColor DarkGray }
    if ($items.Count -eq 0) { Write-Host '    Nothing matches; signing will fail.' -ForegroundColor Red }
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1MB) { return '{0:0.0} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:0} KB' -f ($Bytes / 1KB) }
    return "$Bytes B"
}

# --- The code screen: the code shown large, grouped 3 + 3 like the SimplySign app. ---
function Read-SigningCode {
    Show-Banner -Kind Action -Title 'Step 2 of 2: type the SimplySign code' -Lines @(
        'Type the 6 digits from the SimplySign app; the space is added for you.',
        'Use a code with plenty of time left; it works once, for about 30 seconds.')
    $codeWidth = 2 + ((Get-BigCodeRows '')[0] | ForEach-Object { $_.Text.Length } | Measure-Object -Sum).Sum
    if ([Console]::IsInputRedirected -or [Console]::WindowWidth -lt $codeWidth) { return Read-SigningCodeLine }
    return Read-SigningCodeKeys
}

# Plain fallback when there is no real console to draw in.
function Read-SigningCodeLine {
    while ($true) {
        $code = (Read-Host 'Code') -replace '\s', ''
        if ($code -match '^\d{6}$') { return $code }
        Write-Host 'That is not a 6-digit code. Try again with a fresh one.' -ForegroundColor Yellow
    }
}

# Reads digit keys and redraws the big code after each one; Enter sends once 6 are typed.
function Read-SigningCodeKeys {
    $height = 7
    Write-Host ("`n" * ($height - 1))
    $top = [Console]::CursorTop - $height
    $digits = ''
    while ($true) {
        Show-CodeEntry $digits $top
        $key = [Console]::ReadKey($true)
        if ($key.KeyChar -match '^\d$' -and $digits.Length -lt 6) { $digits += $key.KeyChar }
        elseif ($key.Key -eq 'Backspace' -and $digits.Length -gt 0) { $digits = $digits.Substring(0, $digits.Length - 1) }
        elseif ($key.Key -eq 'Escape') { $digits = '' }
        elseif ($key.Key -eq 'Enter' -and $digits.Length -eq 6) { break }
    }
    [Console]::SetCursorPosition(0, $top + $height)
    return $digits
}

function Show-CodeEntry([string]$Digits, [int]$Top) {
    $block = [string][char]0x2588
    $rows = Get-BigCodeRows $Digits
    for ($r = 0; $r -lt $rows.Count; $r++) {
        [Console]::SetCursorPosition(0, $Top + $r)
        Write-Host '  ' -NoNewline
        foreach ($segment in $rows[$r]) {
            $colour = if ($segment.Dim) { 'DarkGray' } else { 'Yellow' }
            Write-Host ($segment.Text -replace '#', $block) -ForegroundColor $colour -NoNewline
        }
    }
    [Console]::SetCursorPosition(0, $Top + $rows.Count + 1)
    $hint = if ($Digits.Length -eq 6) { 'Enter sends  |  Backspace fixes  |  Esc clears' } else { 'Backspace fixes  |  Esc clears' }
    Write-Host '  Code: ' -ForegroundColor DarkGray -NoNewline
    Write-Host (Format-SigningCode $Digits) -ForegroundColor Yellow -NoNewline
    Write-Host "    $hint".PadRight(60) -ForegroundColor DarkGray -NoNewline
}

function Format-SigningCode([string]$Digits) {
    $padded = $Digits.PadRight(6, '_')
    return "$($padded.Substring(0, 3)) $($padded.Substring(3))"
}

# Five rows of segments: { Text = '#' and ' ' cells, two characters each; Dim = an untyped slot }.
function Get-BigCodeRows([string]$Digits) {
    $rows = @(0..4 | ForEach-Object { , (New-Object System.Collections.ArrayList) })
    for ($position = 0; $position -lt 6; $position++) {
        $typed = $position -lt $Digits.Length
        $glyph = if ($typed) { Get-BigGlyph $Digits[$position] } else { Get-BigGlyph '_' }
        $gap = if ($position -eq 2) { '      ' } elseif ($position -lt 5) { '  ' } else { '' }
        for ($r = 0; $r -lt 5; $r++) {
            [void]$rows[$r].Add([pscustomobject]@{ Text = $glyph[$r]; Dim = -not $typed })
            if ($gap) { [void]$rows[$r].Add([pscustomobject]@{ Text = $gap; Dim = $false }) }
        }
    }
    return , $rows
}

function Get-BigGlyph([string]$Character) {
    $font = @{
        '0' = '###', '# #', '# #', '# #', '###'
        '1' = ' # ', '## ', ' # ', ' # ', '###'
        '2' = '###', '  #', '###', '#  ', '###'
        '3' = '###', '  #', '###', '  #', '###'
        '4' = '# #', '# #', '###', '  #', '  #'
        '5' = '###', '#  ', '###', '  #', '###'
        '6' = '###', '#  ', '###', '# #', '###'
        '7' = '###', '  #', '  #', '  #', '  #'
        '8' = '###', '# #', '###', '# #', '###'
        '9' = '###', '# #', '###', '  #', '###'
        '_' = '   ', '   ', '   ', '   ', '###'
    }
    return @($font[$Character] | ForEach-Object { ($_.ToCharArray() | ForEach-Object { "$_$_" }) -join '' })
}

function Test-StillWaiting([long]$jobId) {
    $job = Get-GhJson "repos/$repository/actions/jobs/$jobId"
    return [bool]($job.steps | Where-Object { $_.name -like "*$waitingStepName" -and $_.status -eq 'in_progress' })
}

# Sends one code to the job attempt's own mailbox (see SimplySign-Ci.ps1). Returns
# $true once the runner took it, $false if the job should be asked again.
function Send-SigningCode($job) {
    $code = Read-SigningCode
    if (-not (Test-StillWaiting $job.id)) {
        Write-Host 'The signing job stopped waiting before the code was sent; nothing was sent.' -ForegroundColor Yellow
        return $true
    }

    $mailbox = "SIMPLYSIGN_CODE_$($RunId)_$($job.run_attempt)"
    Invoke-Gh -Arguments @('variable', 'set', $mailbox, '--env', $environmentName, '--repo', $repository) -InputText $code | Out-Null
    $code = $null
    $pickedUpBy = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $pickedUpBy) {
        Start-Sleep -Seconds 2
        if ($null -eq (Invoke-Gh -Arguments @('api', "repos/$repository/environments/$environmentName/variables/$mailbox") -AllowNotFound)) {
            Write-Good 'Code picked up; the runner is logging in and signing.'
            Write-Good 'Nothing more is needed from you. Smoke tests and the draft take about 3 minutes.'
            Set-Title 'signing and testing (nothing to do)'
            return $true
        }
    }

    # The code has expired by now; take it back so it can never be used late.
    Invoke-Gh -Arguments @('api', '-X', 'DELETE', "repos/$repository/environments/$environmentName/variables/$mailbox") -AllowNotFound | Out-Null
    Write-Host 'The runner did not pick up the code within 30 seconds, so it was withdrawn. You will be asked for a fresh code.' -ForegroundColor Yellow
    return $false
}

$repository = Invoke-Gh -Arguments @('repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner')
if ($RunId -eq 0) { $RunId = Find-ReleaseRun }
$runUrl = "https://github.com/$repository/actions/runs/$RunId"
Assert-RunBuildsTag (Get-GhJson "repos/$repository/actions/runs/$RunId")
Write-Host "Following $runUrl"
Write-Host 'You need to act twice: approve signing, then type the phone code. Each time this window' -ForegroundColor Cyan
Write-Host 'beeps and shows a yellow ACTION NEEDED box. Grey lines are progress only.' -ForegroundColor Cyan
Set-Title 'waiting for the build (nothing to do)'

$approved = $false
$answeredJobIds = @()
$lastActivity = ''
$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while ((Get-Date) -lt $deadline) {
    $run = Get-GhJson "repos/$repository/actions/runs/$RunId"
    if ($run.status -eq 'completed') { break }

    if (-not $approved) {
        # Windows PowerShell passes a JSON array down the pipeline as one object, so unwrap it first.
        $deployments = Get-GhJson "repos/$repository/actions/runs/$RunId/pending_deployments"
        $pending = @(@($deployments) | Where-Object { $_.environment.name -eq $environmentName })
        if ($pending.Count -gt 0) {
            Write-Activity 'Signing waits for your approval; reading what this release contains...'
            Show-Banner -Kind Action -Title 'Step 1 of 2: approve signing' -Body { Write-ReleaseDetails $run }
            $answer = Read-Host 'Approve signing this build? [y/N]'
            if ($answer -notmatch '^(y|yes)$') {
                # No means stop: reject the deployment so the run ends and frees the signing queue.
                $body = @{ environment_ids = @($pending[0].environment.id); state = 'rejected'; comment = 'Rejected with gh release-signing' } | ConvertTo-Json -Compress
                try {
                    Invoke-Gh -Arguments @('api', '-X', 'POST', "repos/$repository/actions/runs/$RunId/pending_deployments", '--input', '-') -InputText $body | Out-Null
                    Show-Banner -Kind Failure -Title 'signing rejected' -Lines @('The run stops without signing anything.', "Run: $runUrl")
                }
                catch {
                    Show-Banner -Kind Failure -Title 'rejection failed' -Lines @(
                        "GitHub refused the rejection: $($_.Exception.Message)",
                        'A fine-grained gh token needs Deployments: Read and write for this.',
                        "The run is still waiting. Reject it on $runUrl")
                }
                return
            }

            $body = @{ environment_ids = @($pending[0].environment.id); state = 'approved'; comment = 'Approved with gh release-signing' } | ConvertTo-Json -Compress
            $approved = $true
            try {
                Invoke-Gh -Arguments @('api', '-X', 'POST', "repos/$repository/actions/runs/$RunId/pending_deployments", '--input', '-') -InputText $body | Out-Null
                Write-Good 'Approved. Nothing to do until the next yellow box, in about a minute.'
            }
            catch {
                $deployments = Get-GhJson "repos/$repository/actions/runs/$RunId/pending_deployments"
                $stillPending = @(@($deployments) | Where-Object { $_.environment.name -eq $environmentName })
                if ($stillPending.Count -eq 0) {
                    Write-Good 'Signing was already approved elsewhere. Nothing to do until the next yellow box.'
                }
                else {
                    Show-Banner -Kind Action -Title 'approve on the run page' -Lines @(
                        "GitHub refused the approval: $($_.Exception.Message)",
                        'A fine-grained gh token needs Deployments: Read and write for this.',
                        "Open $runUrl",
                        'and choose Review deployments > code-signing > Approve and deploy.',
                        'This window keeps waiting and asks for the code once signing starts.')
                }
            }
            Set-Title 'preparing the signer (nothing to do)'
        }
    }

    $jobs = (Get-GhJson "repos/$repository/actions/runs/$RunId/jobs").jobs
    $activity = @($jobs | Where-Object { $_.status -ne 'completed' } | ForEach-Object {
            $step = $_.steps | Where-Object { $_.status -eq 'in_progress' } | Select-Object -First 1
            if ($step) { "$($_.name) > $($step.name)" } else { "$($_.name) ($($_.status))" }
        }) -join '; '
    if ($activity -and $activity -ne $lastActivity) {
        Write-Activity $activity
        $lastActivity = $activity
    }

    foreach ($job in $jobs) {
        $waiting = $job.steps | Where-Object { $_.name -like "*$waitingStepName" -and $_.status -eq 'in_progress' }
        if ($waiting -and $job.id -notin $answeredJobIds -and (Send-SigningCode $job)) {
            $answeredJobIds += $job.id
        }
    }

    Start-Sleep -Seconds 3
}

$run = Get-GhJson "repos/$repository/actions/runs/$RunId"
if ($run.status -ne 'completed') { throw "The run did not finish within $TimeoutMinutes minutes: $runUrl" }
if ($run.conclusion -ne 'success') {
    $failedJobs = @((Get-GhJson "repos/$repository/actions/runs/$RunId/jobs").jobs | Where-Object { $_.conclusion -eq 'failure' })
    $lines = @($failedJobs | ForEach-Object {
            $job = $_
            $failedSteps = @($job.steps | Where-Object { $_.conclusion -eq 'failure' } | ForEach-Object { $_.name })
            "Failed: $($job.name) > $($failedSteps -join ', ')"
        })
    $lines += "Run: $runUrl"
    if ($failedJobs | Where-Object { $_.steps | Where-Object { $_.name -like "*$waitingStepName" } }) {
        $again = if ($Tag) { "-RunId $RunId -Tag $Tag" } else { "-RunId $RunId" }
        $lines += "Signing failed (for example an expired code). Retry: gh run rerun $RunId --failed"
        $lines += "then: gh release-signing approve $again"
    }
    Show-Banner -Kind Failure -Title "the release run ended with '$($run.conclusion)'" -Lines $lines
    exit 1
}

Show-Banner -Kind Success -Title 'the release run succeeded' -Lines @(
    "Run: $runUrl",
    "Check the draft at https://github.com/$repository/releases, then publish it.")
