<#
.SYNOPSIS
Build the independent Rust worker; no Node/npm is used.
.DESCRIPTION
Owns reproducible host compilation and staging only. Does not build Flutter or
install devices. Native libraries use Android API 24 and 16 KiB ELF alignment.
Rust is resolved from the repository toolchain.lock; this script never depends
on a cargo executable supplied by PATH.
Windows hosts build on Windows; Android libraries cross-compile on Windows or
Linux using that host's pinned NDK. Android prerequisites are checked first.
#>
[CmdletBinding()]
param(
    [ValidateSet('windows','android','all')][string]$Platform='all',
    [string]$NdkRoot='',
    [ValidateSet('armeabi-v7a','arm64-v8a','x86_64')][string[]]$AndroidAbi=@('x86_64','arm64-v8a','armeabi-v7a')
)
$ErrorActionPreference='Stop'
$nativeRepo=Split-Path -Parent $PSScriptRoot
$nativePackage=Join-Path $nativeRepo 'packages/mg_read_native_runtime'
$nativeLogs=Join-Path $nativeRepo 'artifacts/native-runtime'
$toolchainLockPath=Join-Path $nativeRepo 'toolchain.lock'

function Get-LockedToolchainValue([string]$Section,[string]$Name) {
    if(-not(Test-Path -LiteralPath $toolchainLockPath -PathType Leaf)){throw "Toolchain lock is missing: $toolchainLockPath"}
    $lockText=Get-Content -LiteralPath $toolchainLockPath -Raw
    $sectionMatch=[regex]::Match($lockText,"(?ms)^\[$([regex]::Escape($Section))\]\s*(?<body>.*?)(?=^\[|\z)")
    if(-not $sectionMatch.Success){throw "Toolchain section [$Section] is missing."}
    $valuePattern='(?m)^\s*'+[regex]::Escape($Name)+'\s*=\s*"([^"]+)"\s*$'
    $valueMatch=[regex]::Match($sectionMatch.Groups['body'].Value,$valuePattern)
    if(-not $valueMatch.Success){throw "Toolchain value $Name is missing from [$Section]."}
    return $valueMatch.Groups[1].Value
}

$rustRoot=Get-LockedToolchainValue 'rust' 'root'
$rustToolchain=Get-LockedToolchainValue 'rust' 'toolchain'
$cargoExecutable=Join-Path $rustRoot 'cargo\bin\cargo.exe'
$rustupExecutable=Join-Path $rustRoot 'cargo\bin\rustup.exe'
foreach($path in @($cargoExecutable,$rustupExecutable)){
    if(-not(Test-Path -LiteralPath $path -PathType Leaf)){throw "Pinned Rust executable is missing: $path"}
}
$env:CARGO_HOME=Join-Path $rustRoot 'cargo'
$env:RUSTUP_HOME=Join-Path $rustRoot 'rustup'
$rustcVersion=(& $rustupExecutable run $rustToolchain rustc --version).Trim()
$expectedRustVersion=[regex]::Match($rustToolchain,'^\d+\.\d+\.\d+').Value
if($rustcVersion -notmatch "^rustc $([regex]::Escape($expectedRustVersion))(?:\s|$)"){
    throw "Pinned Rust toolchain mismatch: expected $expectedRustVersion, got $rustcVersion"
}
New-Item -ItemType Directory -Force -Path $nativeLogs | Out-Null
function Get-AndroidNativeToolchain([string]$Root,[string]$HostTag) {
    if($HostTag -notin @('windows-x86_64','linux-x86_64')){
        throw "Unsupported Android NDK host: $HostTag"
    }
    $nativeBin=Join-Path $Root "toolchains/llvm/prebuilt/$HostTag/bin"
    $nativeExeSuffix=if($HostTag -eq 'windows-x86_64'){'.exe'}else{''}
    $nativeDriverSuffix=if($HostTag -eq 'windows-x86_64'){'.cmd'}else{''}
    $nativeCompiler=Join-Path $nativeBin "clang$nativeExeSuffix"
    if(-not(Test-Path -LiteralPath $nativeCompiler -PathType Leaf)){
        throw "Android NDK compiler is unavailable: $nativeCompiler. Install ndk;28.2.13676358 or pass -NdkRoot."
    }
    return @{
        ArmV7Linker=Join-Path $nativeBin "armv7a-linux-androideabi24-clang$nativeDriverSuffix"
        Arm64Linker=Join-Path $nativeBin "aarch64-linux-android24-clang$nativeDriverSuffix"
        X64Linker=Join-Path $nativeBin "x86_64-linux-android24-clang$nativeDriverSuffix"
        Archiver=Join-Path $nativeBin "llvm-ar$nativeExeSuffix"
    }
}
$nativeToolchain=$null
if($Platform -in @('android','all')){
    if([string]::IsNullOrWhiteSpace($NdkRoot)){
        $nativeSdkRoot=$env:ANDROID_HOME
        if([string]::IsNullOrWhiteSpace($nativeSdkRoot)){$nativeSdkRoot=$env:ANDROID_SDK_ROOT}
        if([string]::IsNullOrWhiteSpace($nativeSdkRoot) -and $IsWindows){$nativeSdkRoot=Join-Path $env:LOCALAPPDATA 'Android/Sdk'}
        if([string]::IsNullOrWhiteSpace($nativeSdkRoot)){throw 'Pass -NdkRoot or set ANDROID_HOME for Android compilation.'}
        $NdkRoot=Join-Path $nativeSdkRoot 'ndk/28.2.13676358'
    }
    $nativeHostTag=if($IsWindows){'windows-x86_64'}elseif($IsLinux){'linux-x86_64'}else{'unsupported'}
    $nativeToolchain=Get-AndroidNativeToolchain $NdkRoot $nativeHostTag
}
function Build-NativeTarget([string]$Target,[string]$Abi) {
    $nativeLog=Join-Path $nativeLogs "build-host-$Target.log"
    $nativeArgs=@('build','--manifest-path',"$nativePackage/Cargo.toml",'--locked','--release','--target',$Target)
    if($Target -like '*android*'){$nativeArgs+='--lib'}else{$nativeArgs+=@('--bin','mgread-native-host')}
    & $cargoExecutable "+$rustToolchain" @nativeArgs *> $nativeLog
    if($LASTEXITCODE -ne 0){Get-Content -LiteralPath $nativeLog -Tail 35;throw "Native build failed: $Target"}
    if($Target -like '*android*'){
        $nativeOut=Join-Path $nativeRepo "packages/mgread_plugin_runtime/android/src/native/jniLibs/$Abi"
        New-Item -ItemType Directory -Force -Path $nativeOut | Out-Null
        Copy-Item -LiteralPath "$nativePackage/target/$Target/release/libmgread_native_runtime.so" -Destination "$nativeOut/libmgread_native_runtime.so"
    }else{
        $nativeOut=Join-Path $nativePackage 'dist/windows-x86_64'
        New-Item -ItemType Directory -Force -Path $nativeOut | Out-Null
        Copy-Item -LiteralPath "$nativePackage/target/$Target/release/mgread-native-host.exe" -Destination "$nativeOut/mgread-native-host.exe"
    }
    Write-Host "PASS native host $Target"
}
if($Platform -in @('windows','all')){Build-NativeTarget 'x86_64-pc-windows-msvc' ''}
if($Platform -in @('android','all')){
    $nativeEnvNames=@('CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_LINKER','CC_armv7_linux_androideabi','AR_armv7_linux_androideabi','CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER','CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER','CC_aarch64_linux_android','CC_x86_64_linux_android','AR_aarch64_linux_android','AR_x86_64_linux_android','RUSTFLAGS')
    $nativeSaved=@{}
    foreach($name in $nativeEnvNames){$nativeSaved[$name]=[Environment]::GetEnvironmentVariable($name,'Process')}
    try {
        $env:CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_LINKER=$nativeToolchain.ArmV7Linker
        $env:CC_armv7_linux_androideabi=$nativeToolchain.ArmV7Linker
        $env:AR_armv7_linux_androideabi=$nativeToolchain.Archiver
        $env:CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=$nativeToolchain.Arm64Linker
        $env:CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER=$nativeToolchain.X64Linker
        $env:CC_aarch64_linux_android=$env:CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER
        $env:CC_x86_64_linux_android=$env:CARGO_TARGET_X86_64_LINUX_ANDROID_LINKER
        $env:AR_aarch64_linux_android=$nativeToolchain.Archiver
        $env:AR_x86_64_linux_android=$nativeToolchain.Archiver
        $env:RUSTFLAGS='-C link-arg=-Wl,-z,max-page-size=16384'
        if('x86_64' -in $AndroidAbi){Build-NativeTarget 'x86_64-linux-android' 'x86_64'}
        if('arm64-v8a' -in $AndroidAbi){Build-NativeTarget 'aarch64-linux-android' 'arm64-v8a'}
        if('armeabi-v7a' -in $AndroidAbi){Build-NativeTarget 'armv7-linux-androideabi' 'armeabi-v7a'}
    }finally{foreach($name in $nativeEnvNames){[Environment]::SetEnvironmentVariable($name,$nativeSaved[$name],'Process')}}
}
