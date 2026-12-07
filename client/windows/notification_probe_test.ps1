param([Parameter(Mandatory)][string]$Zip)

$ErrorActionPreference = 'Stop'
$link = Join-Path ([Environment]::GetFolderPath('Programs')) 'BB Notification Probe.lnk'
$protocol = 'HKCU:\Software\Classes\bb-dea670-toast'
$productionLink = Join-Path ([Environment]::GetFolderPath('Programs')) 'BB.lnk'
$productionProtocol = 'HKCU:\Software\Classes\bb-notification'
if ((Test-Path -LiteralPath $link) -or (Test-Path -LiteralPath $protocol) -or
    (Test-Path -LiteralPath $productionLink) -or (Test-Path -LiteralPath $productionProtocol)) {
    throw 'Use a clean Windows profile for the toast probe.'
}
$folder = Join-Path ([IO.Path]::GetTempPath()) "BB Toast $([guid]::NewGuid())"
$initial = Join-Path $folder 'portable BB'
$moved = Join-Path $folder '迁移 BB'

function Test-Exit([string]$Executable, [int]$Expected, [string[]]$Arguments) {
    $process = Start-Process -FilePath $Executable -WorkingDirectory $folder `
        -ArgumentList $Arguments -Wait -PassThru
    if ($process.ExitCode -ne $Expected) {
        throw "Exit $($process.ExitCode), expected $Expected for $($Arguments -join ' ')"
    }
}

try {
    Expand-Archive -LiteralPath $Zip -DestinationPath $initial
    $exe = (Get-ChildItem -LiteralPath $initial -Filter bb_client.exe -Recurse -File).FullName
    if (-not $exe) { throw 'ZIP does not contain bb_client.exe' }
    $relativeExe = [IO.Path]::GetRelativePath($initial, $exe)
    Test-Exit $exe 1 @('--bb-toast-probe-verify')
    Test-Exit $exe 0 @('--bb-toast-probe-register')
    Test-Exit $exe 0 @('--bb-toast-probe-verify')
    Test-Exit $exe 1 @('--bb-os-toast-verify')
    Test-Exit $exe 0 @('--bb-os-toast-register')
    Test-Exit $exe 0 @('--bb-os-toast-verify')
    $productionWrite = (Get-Item -LiteralPath $productionLink).LastWriteTimeUtc
    Test-Exit $exe 0 @('--bb-os-toast-register')
    if ((Get-Item -LiteralPath $productionLink).LastWriteTimeUtc -ne $productionWrite) {
        throw 'Unchanged production shortcut was rewritten'
    }
    $firstWrite = (Get-Item -LiteralPath $link).LastWriteTimeUtc
    Test-Exit $exe 0 @('--bb-toast-probe-register')
    if ((Get-Item -LiteralPath $link).LastWriteTimeUtc -ne $firstWrite) {
        throw 'Unchanged shortcut was rewritten'
    }

    # Same-path replacement by the updater and an actual Unicode directory move.
    Expand-Archive -LiteralPath $Zip -DestinationPath $initial -Force
    Test-Exit $exe 0 @('--bb-toast-probe-verify')
    Move-Item -LiteralPath $initial -Destination $moved
    $exe = Join-Path $moved $relativeExe
    Test-Exit $exe 1 @('--bb-toast-probe-verify')
    Test-Exit $exe 0 @('--bb-toast-probe-register')
    Test-Exit $exe 0 @('--bb-toast-probe-verify')
    Test-Exit $exe 1 @('--bb-os-toast-verify')
    Test-Exit $exe 0 @('--bb-os-toast-register')
    Test-Exit $exe 0 @('--bb-os-toast-verify')
    Test-Exit $exe 0 @('--bb-os-toast-decode', '--bb-notification', 'bb-notification:g-0123456789abcdef0123456789abcdef-1')
    Test-Exit $exe 1 @('--bb-os-toast-decode', '--bb-notification', 'bb-notification:g-0123456789abcdef0123456789abcdef-1%22')
    Test-Exit $exe 0 @('--bb-toast-probe-decode', '--bb-toast-probe-activated', 'bb-dea670-toast:open')
    foreach ($uri in @('bb-dea670-toast:elsewhere', 'bb-dea670-toast:open%22', 'https://example.invalid/')) {
        Test-Exit $exe 1 @('--bb-toast-probe-decode', '--bb-toast-probe-activated', $uri)
    }
    Test-Exit $exe 1 @('--bb-toast-probe-decode', '--bb-toast-probe-activated', 'bb-dea670-toast:open', 'extra')
    Write-Output 'PASS ZIP user shortcut, AUMID, idempotency, replacement, relocation, and activation payload'
} finally {
    if (Test-Path -LiteralPath $link) { Remove-Item -LiteralPath $link }
    if (Test-Path -LiteralPath $protocol) { Remove-Item -LiteralPath $protocol -Recurse }
    if (Test-Path -LiteralPath $productionLink) { Remove-Item -LiteralPath $productionLink }
    if (Test-Path -LiteralPath $productionProtocol) { Remove-Item -LiteralPath $productionProtocol -Recurse }
    if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse }
}
