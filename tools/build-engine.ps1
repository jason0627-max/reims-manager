#Requires -Version 7.2
[CmdletBinding()]
param([Parameter(Mandatory)][string]$MsysRoot)
$ErrorActionPreference='Stop'
$repo=[IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
. "$repo/backend/engine-package.ps1"
$pin=Get-ReimsEngineLock
$work=Join-Path $repo '.work/engine-build'
if (Test-Path -LiteralPath $work) {
    $workItem = Get-Item -LiteralPath $work -Force
    if ($workItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Refusing to remove a reparse-point engine build directory.' }
    $repoPrefix = $repo.TrimEnd([char[]]@('\','/')) + [IO.Path]::DirectorySeparatorChar
    $workFull = [IO.Path]::GetFullPath($work)
    if (!$workFull.StartsWith($repoPrefix,[StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($workFull) -ne 'engine-build') { throw 'Engine build directory is outside the expected workspace.' }
    Remove-Item -LiteralPath $workFull -Recurse -Force
}
New-Item -ItemType Directory -Path $work | Out-Null
$cacheRoot=Join-Path $repo '.work/engine-cache'
New-Item -ItemType Directory -Force -Path $cacheRoot | Out-Null
function New-EngineCacheJunction([string]$Path,[string]$Target) {
    New-Item -ItemType Directory -Force -Path $Target | Out-Null
    if (Test-Path -LiteralPath $Path) { throw "Cache junction destination already exists: $Path" }
    New-Item -ItemType Junction -Path $Path -Target $Target | Out-Null
}
$downloads=Join-Path $cacheRoot 'downloads'
New-Item -ItemType Directory -Force -Path $downloads | Out-Null
function Copy-QemuBuildCache([string]$SourcePath,[string]$DestinationPath) {
    New-Item -ItemType Directory -Force -Path $DestinationPath | Out-Null
    & robocopy.exe $SourcePath $DestinationPath /E /COPY:DAT /DCOPY:DAT /R:1 /W:1 /XJ /NFL /NDL /NJH /NJS
    $code=$LASTEXITCODE
    if ($code -ge 8) { throw "QEMU build cache copy failed (robocopy exit $code)." }
}
function Invoke-EngineGit([string[]]$Arguments) {
    & git.exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw 'Pinned source checkout failed.' }
}
function Checkout($Source, [string]$Destination) {
    Invoke-EngineGit -Arguments @('init',$Destination)
    Invoke-EngineGit -Arguments @('-C',$Destination,'config','core.autocrlf','false')
    Invoke-EngineGit -Arguments @('-C',$Destination,'remote','add','origin',$Source.repository)
    Invoke-EngineGit -Arguments @('-C',$Destination,'fetch','--depth=1','origin',$Source.commit)
    Invoke-EngineGit -Arguments @('-C',$Destination,'checkout','--detach','FETCH_HEAD')
    $actual=(& git -C $Destination rev-parse HEAD) -join ''
    if ($LASTEXITCODE -ne 0 -or $actual -ne $Source.commit) { throw 'Source revision mismatch.' }
}
$source=Join-Path $work 'reims'
New-Item -ItemType Directory -Force -Path $source,(Join-Path $source '.work'),(Join-Path $source 'build') | Out-Null
foreach ($name in @('target','cargo','rustup','cache')) {
    New-EngineCacheJunction (Join-Path $source ".work/$name") (Join-Path $cacheRoot $name)
}
New-Item -ItemType Directory -Force -Path (Join-Path $source 'build/qemu') | Out-Null
Checkout $pin.sources.reims $source
Checkout $pin.sources.qemu (Join-Path $source 'vendor/qemu')
$qemuConfigure=Join-Path $source 'vendor/qemu/configure'
if (!(Test-Path -LiteralPath $qemuConfigure -PathType Leaf)) { throw "Pinned QEMU checkout is missing configure: $qemuConfigure" }
$qemuBuild=Join-Path $source 'build/qemu'
$qemuBuildCache=Join-Path $cacheRoot 'qemu-build'
New-Item -ItemType Directory -Force -Path $qemuBuild,$qemuBuildCache | Out-Null
if (Test-Path -LiteralPath $qemuBuildCache) {
    Copy-QemuBuildCache $qemuBuildCache $qemuBuild
}
$cargo=Get-Content -Raw (Join-Path $source 'Cargo.toml')
if (!$cargo.Contains($pin.sources.metal2vulkan.commit)) { throw 'Reims no longer pins the expected graphics runtime.' }
foreach ($item in @($pin.opencore, $pin.seven_zip)) { Get-ReimsPinnedDownload $item.url $item.sha256 (Join-Path $downloads $item.file) }
foreach ($name in $pin.firmware.files.Keys) {
    Get-ReimsPinnedDownload "https://raw.githubusercontent.com/qemu/qemu/$($pin.firmware.commit)/pc-bios/$name" $pin.firmware.files[$name] (Join-Path $downloads $name)
}
# Only the build runner needs 7-Zip. The downloaded installer is extracted, not installed.
$host7zip=Join-Path $env:ProgramFiles '7-Zip/7z.exe'
if (!(Test-Path -LiteralPath $host7zip)) { $host7zip=(Get-Command 7z.exe -ErrorAction Stop).Source }
$seven=Join-Path $cacheRoot '7zip'
New-Item -ItemType Directory -Force -Path $seven | Out-Null
& $host7zip e '-y' "-o$seven" (Join-Path $downloads $pin.seven_zip.file) '7z.exe' '7z.dll' 'License.txt' 'readme.txt'
if ($LASTEXITCODE -ne 0) { throw '7-Zip extraction failed.' }
$rustup=(Get-Command rustup.exe -ErrorAction Stop).Source
$env:REIMS_PROJECT_ROOT_OVERRIDE=$source
$env:REIMS_MSYS2_ROOT=[IO.Path]::GetFullPath($MsysRoot)
. "$source/scripts/windows/environment.ps1"
$libusbSource=$null; $libusbPrefix=$null; $driverPackage=$null
if ($pin.sources.Contains('libusb')) {
    $libusbSource=Join-Path $work 'libusb-source'
    Checkout $pin.sources.libusb $libusbSource
    $libusbWork=Join-Path $work 'libusb-build'
    New-Item -ItemType Directory -Force -Path $libusbWork | Out-Null
    $libusbPrefix=Join-Path $libusbWork 'install'
    New-Item -ItemType Directory -Path "$libusbWork/source","$libusbWork/build" -Force | Out-Null
    $snapshot=Join-Path $libusbWork 'source.tar'
    Invoke-EngineGit -Arguments @('-C',$libusbSource,'archive','--format=tar',"--output=$snapshot",$pin.sources.libusb.commit)
    $env:REIMS_LIBUSB_WORK=$libusbWork
    $env:REIMS_LIBUSB_PREFIX=$libusbPrefix
    $env:RC = 'llvm-windres'
    Invoke-ReimsMsys 'set -e; work="$(cygpath -u "$REIMS_LIBUSB_WORK")"; tar -xf "$work/source.tar" -C "$work/source"; cd "$work/source"; ./bootstrap.sh; cd "$work/build"; export MSYS2_ARG_CONV_EXCL="-ffile-prefix-map="; CC=clang CFLAGS="-O2 -g0 -ffile-prefix-map=\"$(cygpath -m "$work/source")=/src/libusb\" -ffile-prefix-map=../../source=/src/libusb" ../source/configure --host=x86_64-w64-mingw32 --prefix="$(cygpath -m "$REIMS_LIBUSB_PREFIX")" --enable-shared --disable-static --disable-tests-build --disable-examples-build; make -j1; make -j1 install; strip --strip-unneeded "$(cygpath -u "$REIMS_LIBUSB_PREFIX")/bin/libusb-1.0.dll"'
    $dll=Join-Path $libusbPrefix 'bin/libusb-1.0.dll'
    @{schema=1;source=$pin.sources.libusb;sha256=(Get-FileHash -LiteralPath $dll).Hash.ToLowerInvariant()} |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $libusbPrefix 'reims-libusb-build.json') -Encoding utf8NoBOM
    # Root replaces PKG_CONFIG_PATH with its dist. Keep the pinned libusb
    # ahead of MSYS stock even after that replacement.
    $pkg=Join-Path $libusbPrefix 'lib/pkgconfig'
    $env:PKG_CONFIG_PATH=$pkg
    $env:PKG_CONFIG_LIBDIR=($pkg,(Join-Path $MsysRoot 'ucrt64/lib/pkgconfig'),(Join-Path $MsysRoot 'ucrt64/share/pkgconfig')) -join ';'
    Invoke-ReimsMsys 'set -e; pkg="$(cygpath -u "$REIMS_LIBUSB_PREFIX")/lib/pkgconfig"; export PKG_CONFIG_PATH="$pkg"; export PKG_CONFIG_LIBDIR="$pkg:/ucrt64/lib/pkgconfig:/ucrt64/share/pkgconfig"; actual="$(pkg-config --variable=prefix libusb-1.0)"; actual_win="$(cygpath -m "$actual")"; expected="$(cygpath -m "$REIMS_LIBUSB_PREFIX")"; printf "pkg-config prefix: <%s>\\nnormalized prefix: <%s>\\nexpected prefix: <%s>\\n" "$actual" "$actual_win" "$expected"; test "$actual_win" = "$expected"'
    & "$PSScriptRoot/fetch-iphone-usb-driver.ps1" -ArchiveDirectory $downloads
    $driverPackage=Join-Path $work 'iphone-usb-driver'
    & "$PSScriptRoot/bundle-iphone-usb-driver.ps1" -ArchiveDirectory $downloads -OutputDirectory $driverPackage -SevenZip (Join-Path $seven '7z.exe') | Out-Null
}
& $rustup toolchain install $env:RUSTUP_TOOLCHAIN --profile minimal
if ($LASTEXITCODE -ne 0) { throw 'Rust toolchain installation failed.' }
Invoke-ReimsMsys 'pacman -Q > "$TEMP/../diagnostics/msys2-packages-current.txt"'
# The pinned xtask dist copies the committed C header; only header/check needs external cbindgen.
try {
    & "$source/scripts/windows/build.ps1" -Profile release
    if ($LASTEXITCODE -ne 0) { throw 'Native engine build failed.' }
} finally {
    Copy-QemuBuildCache $qemuBuild $qemuBuildCache
}
$trees=@(@($source,$pin.sources.reims.commit),@((Join-Path $source 'vendor/qemu'),$pin.sources.qemu.commit))
if ($libusbSource) { $trees+=,@($libusbSource,$pin.sources.libusb.commit) }
foreach ($tree in $trees) {
    $head=(& git -C $tree[0] rev-parse HEAD) -join ''
    if ($LASTEXITCODE -ne 0 -or $head -ne $tree[1]) { throw 'Source revision changed during the build.' }
    $status=@('-C',$tree[0],'status','--porcelain','--untracked-files=normal')
    if ($tree[0] -eq $source) { $status+=@('--','.',':(exclude)vendor/qemu') }
    $changes=(& git @status) -join ''
    if ($LASTEXITCODE -ne 0 -or $changes) { throw 'Build source changed; refusing to publish mismatched binaries.' }
}
$package=Join-Path $work 'package'
$python=Join-Path $MsysRoot 'ucrt64/bin/python.exe'
$extra=@()
if ($libusbSource) { $extra=@('--libusb-source',$libusbSource,'--libusb-build',$libusbPrefix,'--iphone-driver-package',$driverPackage) }
& $python -X utf8 "$PSScriptRoot/package_engine.py" --source $source --msys $MsysRoot --downloads $downloads --sevenzip $seven --output $package @extra
if ($LASTEXITCODE -ne 0) { throw 'Engine packaging failed.' }
[void](Read-ReimsEngine $package -VerifyFiles)
Test-ReimsNativeEngine $package
$artifacts=Join-Path $repo 'artifacts/engine'; New-Item -ItemType Directory -Force -Path $artifacts | Out-Null
$archive=Join-Path $artifacts $pin.asset
[IO.Compression.ZipFile]::CreateFromDirectory($package,$archive,[IO.Compression.CompressionLevel]::Optimal,$false)
(Get-FileHash -LiteralPath $archive).Hash.ToLower()+'  '+$pin.asset | Set-Content -LiteralPath "$archive.sha256" -Encoding ascii
Copy-Item -LiteralPath "$package/reims-engine.json" -Destination $artifacts
Write-Output "Engine package ready: $archive"
