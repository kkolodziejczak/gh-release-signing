# Signs release files with an installed code-signing certificate, all within one SimplySign
# session (sign.yml runs it right after the login):
#
#   1. Authenticode-signs every file under -Root whose name matches one of -Files, and every
#      such file inside a NuGet package under -Root whose name matches one of -Packages;
#   2. writes the signed files back into their packages;
#   3. NuGet-signs each of those packages;
#   4. verifies every signature against -Thumbprint, and that each has a timestamp.
#
# -Files and -Packages take one or more name patterns separated by ';', ',' or new lines.
# Each pattern must match at least one file, so a typo fails before an unsigned file ships.
# Packages must not be signed already: NuGet signs a package once, after its content is final.
param(
    [Parameter(Mandatory = $true)] [string]$Root,
    [Parameter(Mandatory = $true)] [string]$Files,
    [string]$Packages = '',
    [Parameter(Mandatory = $true)] [string]$Thumbprint,
    [string]$Timestamper = 'http://time.certum.pl'
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

function Split-Patterns([string]$Text) {
    @($Text -split '[;,\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Test-NameMatch([string]$Name, [string[]]$Patterns) {
    foreach ($pattern in $Patterns) { if ($Name -like $pattern) { return $true } }
    return $false
}

# Retries because the timestamp server occasionally fails a request; the session stays open meanwhile.
function Invoke-WithRetry([string]$What, [scriptblock]$Command) {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        & $Command
        if ($LASTEXITCODE -eq 0) { return }
        if ($attempt -eq 3) { throw "$What failed three times; last exit code $LASTEXITCODE." }
        Start-Sleep -Seconds (10 * $attempt)
    }
}

$filePatterns = Split-Patterns $Files
$packagePatterns = Split-Patterns $Packages
if ($filePatterns.Count -eq 0) { throw 'Give at least one file name pattern to sign.' }
$rootPath = (Resolve-Path -LiteralPath $Root).Path
$certificate = Get-Item -LiteralPath "Cert:\CurrentUser\My\$Thumbprint"
$fingerprint = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($certificate.RawData)) -replace '-', ''

$allFiles = @(Get-ChildItem -LiteralPath $rootPath -Recurse -File)
$looseFiles = @($allFiles | Where-Object { Test-NameMatch $_.Name $filePatterns } | ForEach-Object FullName)
$packageFiles = @()
if ($packagePatterns.Count -gt 0) {
    $packageFiles = @($allFiles | Where-Object { Test-NameMatch $_.Name $packagePatterns } | ForEach-Object FullName)
}

# Files inside packages are signed as copies outside -Root, then written back over their entries.
$workPath = Join-Path ([IO.Path]::GetTempPath()) "release-signing-$([guid]::NewGuid().ToString('N'))"
$packedFiles = @()
try {
    for ($p = 0; $p -lt $packageFiles.Count; $p++) {
        $archive = [IO.Compression.ZipFile]::OpenRead($packageFiles[$p])
        try {
            if ($archive.GetEntry('.signature.p7s')) { throw "'$($packageFiles[$p])' is already signed." }
            $entries = @($archive.Entries | Where-Object { $_.Name -and (Test-NameMatch $_.Name $filePatterns) })
            for ($e = 0; $e -lt $entries.Count; $e++) {
                # Numbered folders keep entry names out of the path, so no entry can point outside it.
                $folder = Join-Path $workPath "$p\$e"
                New-Item -ItemType Directory -Force -Path $folder | Out-Null
                $copy = Join-Path $folder $entries[$e].Name
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entries[$e], $copy)
                $packedFiles += [pscustomobject]@{ Package = $packageFiles[$p]; Entry = $entries[$e].FullName; Path = $copy }
            }
        }
        finally { $archive.Dispose() }
    }

    $signedNames = @($looseFiles | Split-Path -Leaf) + @($packedFiles | ForEach-Object { Split-Path -Leaf $_.Path })
    foreach ($pattern in $filePatterns) {
        if (-not ($signedNames | Where-Object { $_ -like $pattern })) { throw "No file in the artifact or its packages matches '$pattern'." }
    }
    foreach ($pattern in $packagePatterns) {
        if (-not ($packageFiles | Where-Object { (Split-Path -Leaf $_) -like $pattern })) { throw "No package in the artifact matches '$pattern'." }
    }

    $toSign = @($looseFiles) + @($packedFiles | ForEach-Object Path)
    $signtool = Get-ChildItem "C:\Program Files (x86)\Windows Kits\10\bin\*\x64\signtool.exe" |
        Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1 -ExpandProperty FullName
    Invoke-WithRetry 'signtool sign' { & $signtool sign /sha1 $Thumbprint /fd sha256 /tr $Timestamper /td sha256 $toSign }

    foreach ($packed in $packedFiles) {
        $archive = [IO.Compression.ZipFile]::Open($packed.Package, [IO.Compression.ZipArchiveMode]::Update)
        try {
            $original = $archive.GetEntry($packed.Entry)
            $lastWrite = $original.LastWriteTime
            $original.Delete()
            $replacement = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $packed.Path, $packed.Entry, [IO.Compression.CompressionLevel]::Optimal)
            $replacement.LastWriteTime = $lastWrite
        }
        finally { $archive.Dispose() }
    }

    foreach ($package in $packageFiles) {
        Invoke-WithRetry "dotnet nuget sign $(Split-Path -Leaf $package)" {
            dotnet nuget sign $package --certificate-fingerprint $fingerprint --certificate-store-location CurrentUser --certificate-store-name My --timestamper $Timestamper
        }
    }

    # Verified last, after the packages were rewritten, so the check covers what gets uploaded.
    & $signtool verify /pa $toSign
    if ($LASTEXITCODE -ne 0) { throw "signtool verify failed with exit code $LASTEXITCODE." }
    foreach ($file in $toSign) {
        $signature = Get-AuthenticodeSignature -LiteralPath $file
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne $Thumbprint) {
            throw "'$file' signature is '$($signature.Status)' from '$($signature.SignerCertificate.Subject)'; expected certificate $Thumbprint."
        }
        # Without a timestamp the signature would stop validating when the certificate expires.
        if ($null -eq $signature.TimeStamperCertificate) { throw "'$file' signature has no timestamp." }
    }
    foreach ($package in $packageFiles) {
        dotnet nuget verify $package --all --certificate-fingerprint $fingerprint
        if ($LASTEXITCODE -ne 0) { throw "dotnet nuget verify failed for '$package' with exit code $LASTEXITCODE." }
    }
    Write-Host "Signed and verified $($looseFiles.Count) file(s), $($packedFiles.Count) file(s) inside packages and $($packageFiles.Count) package(s)."
}
finally {
    if (Test-Path -LiteralPath $workPath) { Remove-Item -LiteralPath $workPath -Recurse -Force }
}
