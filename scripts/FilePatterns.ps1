# File name patterns shared by the signer (Sign-ReleaseFiles.ps1) and the approval preview
# (Approve-ReleaseSigning.ps1), so both pick the same files. Patterns are separated by ';', ','
# or new lines; '*' and '?' are wildcards.

# '[' and ']' are literal: -like would otherwise treat them as a character class.
function Split-Patterns([string]$Text) {
    @($Text -split '[;,\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ } | ForEach-Object { $_ -replace '([\[\]])', '`$1' })
}

function Test-NameMatch([string]$Name, [string[]]$Patterns) {
    foreach ($pattern in $Patterns) { if ($Name -like $pattern) { return $true } }
    return $false
}
