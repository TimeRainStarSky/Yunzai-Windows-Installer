param([Parameter(Mandatory)][string]$Package)
$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $Package).Path
$toolDir = Join-Path $env:RUNNER_TEMP 'sfx-repack'
$null = New-Item -ItemType Directory -Path $toolDir
$sevenBundle = Join-Path $toolDir '7zip.exe'
$url = 'https://github.com/mcmilk/7-Zip-zstd/releases/download/v26.05-v1.5.7-R1/7z26.05-zstd-x64.exe'
curl.exe --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 120 --output $sevenBundle $url
if ($LASTEXITCODE) { throw "7-Zip download failed: $LASTEXITCODE" }
if ((Get-FileHash -Algorithm SHA256 $sevenBundle).Hash -ne '430e398037520a52a35dedf45472eb3ea62073b7bf53bfdd37d2b663f50f5530') {
  throw '7-Zip bundle SHA256 mismatch'
}
& 7z.exe e "-o$toolDir" $sevenBundle '7z.exe' '7z.dll' -y | Out-Host
if ($LASTEXITCODE) { throw 'Cannot extract 7-Zip Zstd tools' }
$seven = Join-Path $toolDir '7z.exe'
$outer = Join-Path $toolDir 'weekly.7z'
$rebuilt = Join-Path $toolDir 'patched.7z'
$fixed = Join-Path $toolDir 'Yunzai-weekly-patched.sfx.exe'
$contents = Join-Path $toolDir 'contents'
$bytes = [IO.File]::ReadAllBytes($source)
$magic = [byte[]](0x37,0x7A,0xBC,0xAF,0x27,0x1C)
$end = ';!@InstallEnd@!'
$offset = -1
for ($index = 64; $index -lt [Math]::Min($bytes.Length - $magic.Length, 1MB); $index++) {
  if ($bytes[$index] -ne $magic[0]) { continue }
  if ([BitConverter]::ToString($bytes,$index,$magic.Length) -ne [BitConverter]::ToString($magic)) { continue }
  if ([Text.Encoding]::ASCII.GetString($bytes,$index-64,64).TrimEnd([char[]](13,10)).EndsWith($end)) {
    $offset = $index
    break
  }
}
if ($offset -le 0) { throw 'Cannot locate embedded 7-Zip archive after SFX configuration' }
$stream = [IO.File]::Create($outer)
try { $stream.Write($bytes,$offset,$bytes.Length-$offset) } finally { $stream.Dispose() }
& $seven x "-o$contents" $outer -y | Out-Host
if ($LASTEXITCODE) { throw 'Cannot extract weekly SFX outer archive' }
$inner = Join-Path $contents 'pkg.7z'
$before = (Get-FileHash -Algorithm SHA256 $inner).Hash
Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..\..\install.ps1') -Destination (Join-Path $contents 'install.ps1') -Force
Push-Location -LiteralPath $contents
try {
  & $seven a $rebuilt 'install.ps1' '7z.exe' '7z.dll' '-m0=zstd' '-mmax' | Out-Host
  if ($LASTEXITCODE) { throw 'Cannot repack installer script' }
  & $seven a $rebuilt 'pkg.7z' '-mx0' | Out-Host
  if ($LASTEXITCODE) { throw 'Cannot reattach unchanged MSYS2 archive' }
} finally { Pop-Location }
$verified = Join-Path $toolDir 'repacked'
& $seven e "-o$verified" $rebuilt 'pkg.7z' -y | Out-Host
if ($LASTEXITCODE -or (Get-FileHash -Algorithm SHA256 (Join-Path $verified 'pkg.7z')).Hash -ne $before) {
  throw 'The inner MSYS2 archive is not byte-for-byte identical'
}
$stream = [IO.File]::Create($fixed)
try {
  $stream.Write($bytes,0,$offset)
  $archive = [IO.File]::OpenRead($rebuilt)
  try { $archive.CopyTo($stream) } finally { $archive.Dispose() }
} finally { $stream.Dispose() }
Write-Host "Patched only the SFX installer script; inner MSYS2 archive SHA256 $before"
"INSTALLER_PATH=$fixed" | Out-File -LiteralPath $env:GITHUB_ENV -Encoding utf8 -Append
