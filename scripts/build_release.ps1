<#
.SYNOPSIS
  Guarded production Android release build script for Quick Notes.

.DESCRIPTION
  Validates PREMIUM_ISSUER_URL against the exact approved production HTTPS
  issuer before invoking `flutter build appbundle --release`.
  Never silently falls back to staging or a default URL.

.PARAMETER IssuerUrl
  Optional explicit issuer URL. Falls back to $env:PREMIUM_ISSUER_URL if omitted.

.PARAMETER ValidateOnly
  Validates the issuer URL and exits without invoking Flutter build.

.PARAMETER BuildArgs
  Optional extra arguments forwarded to `flutter build appbundle --release`.
#>
[CmdletBinding()]
param(
    [string]$IssuerUrl = $env:PREMIUM_ISSUER_URL,
    [switch]$ValidateOnly,
    [string[]]$BuildArgs = @()
)

$ErrorActionPreference = 'Stop'

$approvedProductionIssuer = 'https://quicknotes-entitlements.hemanth1-adapala.workers.dev'

function Fail-Guard {
    param([string]$Message)
    Write-Error "RELEASE BUILD GUARD REJECTED: $Message"
    exit 1
}

if ([string]::IsNullOrWhiteSpace($IssuerUrl)) {
    Fail-Guard 'PREMIUM_ISSUER_URL is missing or empty.'
}

$trimmedUrl = $IssuerUrl.Trim().TrimEnd('/')

if ($trimmedUrl -match '(?i)placeholder') {
    Fail-Guard 'Placeholder issuer URLs are not allowed for production release builds.'
}
if ($trimmedUrl -match '(?i)staging') {
    Fail-Guard 'Staging issuer URLs are not allowed for production release builds.'
}
if ($trimmedUrl -match '(?i)localhost|127\.0\.0\.1|\[::1\]') {
    Fail-Guard 'Localhost issuer URLs are not allowed for production release builds.'
}
if (-not $trimmedUrl.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) {
    Fail-Guard 'Only HTTPS issuer URLs are allowed for production release builds.'
}

$parsedUri = $null
if (-not [System.Uri]::TryCreate($trimmedUrl, [System.UriKind]::Absolute, [ref]$parsedUri)) {
    Fail-Guard 'PREMIUM_ISSUER_URL is not a valid absolute URI.'
}
if ($parsedUri.Scheme -ne 'https') {
    Fail-Guard 'PREMIUM_ISSUER_URL must use the https scheme.'
}
if (-not [string]::Equals($trimmedUrl, $approvedProductionIssuer, [System.StringComparison]::OrdinalIgnoreCase)) {
    Fail-Guard "PREMIUM_ISSUER_URL must match the exact approved production issuer: $approvedProductionIssuer"
}

Write-Output "RELEASE BUILD GUARD PASSED: $approvedProductionIssuer"

if ($ValidateOnly) {
    exit 0
}

$flutterArgs = @(
    'build',
    'appbundle',
    '--release',
    "--dart-define=PREMIUM_ISSUER_URL=$approvedProductionIssuer"
) + $BuildArgs

Write-Output "Invoking: flutter $($flutterArgs -join ' ')"
& flutter @flutterArgs
exit $LASTEXITCODE
