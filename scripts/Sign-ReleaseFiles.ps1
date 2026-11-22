# Signs release files with an installed code-signing certificate, all within one SimplySign
# session (sign.yml runs it right after the login):
#
#   1. Authenticode-signs every file under -Root whose name matches one of -Files, and every
#      such file inside a NuGet package under -Root whose name matches one of -Packages;
#   2. writes the signed files back into their packages;
#   3. NuGet-signs each of those packages;
#   4. verifies every signature against -Thumbprint, and that each has a timestamp, reading the
#      files inside packages back out of the rewritten packages.
#
# -Files and -Packages take one or more file names separated by ';', ',' or new lines; '*' and
# '?' are wildcards. Each pattern must match at least one file, so a typo fails before an
# unsigned file ships. Packages must not be signed already: NuGet signs a package once, after its
# content is final. Package signing needs the .NET 9 SDK or later (SHA-256 fingerprints).
param(
    [Parameter(Mandatory = $true)] [string]$Root,
    [Parameter(Mandatory = $true)] [string]$Files,
    [string]$Packages = '',
    [Parameter(Mandatory = $true)] [string]$Thumbprint,
    [string]$Timestamper = 'http://time.certum.pl'
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
# SignedCms ships with PowerShell 7 as System.Security.Cryptography.Pkcs, and with .NET Framework
# (Windows PowerShell 5.1) inside System.Security.
try { Add-Type -AssemblyName System.Security.Cryptography.Pkcs } catch { Add-Type -AssemblyName System.Security }

# '[' and ']' are literal: -like would otherwise treat them as a character class.
function Split-Patterns([string]$Text) {
    @($Text -split '[;,\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | ForEach-Object { $_ -replace '([\[\]])', '`$1' })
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

# Copies a package entry to a path built only from numbers and a checked extension: an entry
# name is untrusted and, in a zip made on Unix, may hold '\' or '..' that would leave $workPath.
function Export-PackageEntry([IO.Compression.ZipArchiveEntry]$Entry, [string]$Folder) {
    $extension = [IO.Path]::GetExtension($Entry.Name)
    if ($extension -notmatch '^\.[A-Za-z0-9]{1,8}$') { $extension = '.bin' }
    New-Item -ItemType Directory -Force -Path $Folder | Out-Null
    $path = Join-Path $Folder "entry$extension"
    [IO.Compression.ZipFileExtensions]::ExtractToFile($Entry, $path)
    return $path
}

function Assert-Signed([string]$Path, [string]$Label) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -ne $Thumbprint) {
        throw "'$Label' signature is '$($signature.Status)' from '$($signature.SignerCertificate.Subject)'; expected certificate $Thumbprint."
    }
    # Without a timestamp the signature would stop validating when the certificate expires.
    if ($null -eq $signature.TimeStamperCertificate) { throw "'$Label' signature has no timestamp." }
}

# dotnet nuget verify only warns (NU3027) when the package signature has no timestamp.
function Assert-PackageTimestamped([string]$Package) {
    $archive = [IO.Compression.ZipFile]::OpenRead($Package)
    try {
        $entry = $archive.GetEntry('.signature.p7s')
        if (-not $entry) { throw "'$Package' has no package signature." }
        $buffer = New-Object IO.MemoryStream
        $stream = $entry.Open()
        try { $stream.CopyTo($buffer) } finally { $stream.Dispose() }
    }
    finally { $archive.Dispose() }
    $cms = New-Object Security.Cryptography.Pkcs.SignedCms
    $cms.Decode($buffer.ToArray())
    $timestamps = @($cms.SignerInfos[0].UnsignedAttributes | Where-Object { $_.Oid.Value -eq '1.2.840.113549.1.9.16.2.14' })
    if ($timestamps.Count -eq 0) { throw "'$Package' package signature has no timestamp." }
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
                $copy = Export-PackageEntry $entries[$e] (Join-Path $workPath "unsigned\$p\$e")
                $packedFiles += [pscustomobject]@{ Package = $packageFiles[$p]; Entry = $entries[$e].FullName; Name = $entries[$e].Name; Path = $copy }
            }
        }
        finally { $archive.Dispose() }
    }

    $signedNames = @($looseFiles | Split-Path -Leaf) + @($packedFiles | ForEach-Object Name)
    foreach ($pattern in $filePatterns) {
        if (-not ($signedNames | Where-Object { $_ -like $pattern })) { throw "No file in the artifact or its packages matches '$($pattern -replace '`', '')'." }
    }
    foreach ($pattern in $packagePatterns) {
        if (-not ($packageFiles | Where-Object { (Split-Path -Leaf $_) -like $pattern })) { throw "No package in the artifact matches '$($pattern -replace '`', '')'." }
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

    # Verified last, from what gets uploaded: loose files in place, packed files read back out of
    # their rewritten packages.
    foreach ($file in $looseFiles) { Assert-Signed $file $file }
    for ($i = 0; $i -lt $packedFiles.Count; $i++) {
        $packed = $packedFiles[$i]
        $archive = [IO.Compression.ZipFile]::OpenRead($packed.Package)
        try { $copy = Export-PackageEntry $archive.GetEntry($packed.Entry) (Join-Path $workPath "signed\$i") }
        finally { $archive.Dispose() }
        Assert-Signed $copy "$($packed.Package) > $($packed.Entry)"
    }
    foreach ($package in $packageFiles) {
        Assert-PackageTimestamped $package
        dotnet nuget verify $package --all --certificate-fingerprint $fingerprint
        if ($LASTEXITCODE -ne 0) { throw "dotnet nuget verify failed for '$package' with exit code $LASTEXITCODE." }
    }
    Write-Host "Signed and verified $($looseFiles.Count) file(s), $($packedFiles.Count) file(s) inside packages and $($packageFiles.Count) package(s)."
}
finally {
    if (Test-Path -LiteralPath $workPath) { Remove-Item -LiteralPath $workPath -Recurse -Force }
}
