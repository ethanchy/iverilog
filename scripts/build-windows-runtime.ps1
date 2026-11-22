# Build the current checkout with Cygwin build tools and x64 MinGW-w64.
# Optional toolchain overrides are -CygwinBin and -MinGWBin.
# Each build keeps its source snapshot, objects and logs in local-build.
# A successful rebuild preserves the former local-runtime as local-runtime-prev.
#Requires -Version 7.0

[CmdletBinding()]
param(
    [string]$CygwinBin,
    [string]$MinGWBin,
    [ValidateRange(1, 256)]
    [int]$Jobs = [Math]::Min(8, [Environment]::ProcessorCount)
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if (-not $IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw 'This script requires Windows x64.'
}

$repo = Split-Path -Parent $PSScriptRoot
$build = Join-Path $repo 'local-build'
$runtime = Join-Path $repo 'local-runtime'
$previous = Join-Path $repo 'local-runtime-prev'
$git = (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source
$target = 'x86_64-w64-mingw32'
$dllNames = @('libgcc_s_seh-1.dll', 'libstdc++-6.dll', 'libwinpthread-1.dll', 'libbz2-1.dll', 'zlib1.dll')

function Invoke-Checked([string]$Program, [string[]]$Arguments) {
    $output = & $Program @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "$Program $($Arguments -join ' ') exited with $LASTEXITCODE.`n$($output -join "`n")"
    }
    $output
}

# Preserve Git's NUL separators for path names and keep stderr out of the data.
function Read-Git([string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new($git)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    foreach ($arg in (@('-c', "safe.directory=$($repo.Replace('\', '/'))",
                         '--no-optional-locks', '-C', $repo) + $Arguments)) {
        $start.ArgumentList.Add($arg)
    }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $stderr = $process.StandardError.ReadToEndAsync()
        $stdout = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            throw "git $($Arguments -join ' ') exited with $($process.ExitCode).`n$($stderr.Result)"
        }
        $stdout
    } finally {
        $process.Dispose()
    }
}

function Find-ToolDirectory([string]$Override, [string[]]$Candidates, [string]$Tool, [string]$Parameter) {
    if ($Override) {
        $Candidates = @($Override)
    }
    foreach ($path in $Candidates) {
        if ($path -and (Test-Path -LiteralPath (Join-Path $path $Tool) -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $path).ProviderPath
        }
    }
    throw "Cannot locate $Tool. Specify -$Parameter with the toolchain's bin directory."
}

function Test-DirectorySlot([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))) {
        throw "Expected an ordinary directory at $Path."
    }
    return ($null -ne $item)
}

function Test-Runtime([string]$Root) {
    $bin = Join-Path $Root 'bin'
    $lib = Join-Path $Root 'lib/ivl'
    foreach ($file in @('bin/iverilog.exe', 'bin/vvp.exe', 'bin/iverilog-vpi.exe',
                        'lib/ivl/ivl.exe', 'lib/ivl/ivlpp.exe', 'lib/ivl/vvp.tgt',
                        'lib/ivl/system.vpi')) {
        if (-not (Test-Path -LiteralPath (Join-Path $Root $file) -PathType Leaf)) {
            throw "Missing runtime file $file in $Root."
        }
    }
    foreach ($dir in @($bin, $lib)) {
        foreach ($dll in $dllNames) {
            if ((Get-FileHash -LiteralPath (Join-Path $dir $dll)).Hash -ne $dllHashes[$dll]) {
                throw "Unexpected runtime DLL $dir/$dll."
            }
        }
    }

    $savedPath = $env:PATH
    $savedTmp = $env:TMP
    $savedTemp = $env:TEMP
    Push-Location -LiteralPath $smoke
    try {
        # Exclude the build toolchains and any other Icarus installation.
        $env:PATH = "$bin;$lib;$env:SystemRoot\System32;$env:SystemRoot"
        $env:TMP = $smoke
        $env:TEMP = $smoke
        Write-Output "Runtime: $Root"
        foreach ($exe in @('iverilog.exe', 'vvp.exe', 'iverilog-vpi.exe', 'ivl.exe', 'ivlpp.exe')) {
            $resolved = @(Invoke-Checked "$env:SystemRoot\System32\where.exe" @($exe))
            $dir = if ($exe -in @('ivl.exe', 'ivlpp.exe')) { $lib } else { $bin }
            $expected = Join-Path $dir $exe
            if ($resolved.Count -ne 1 -or $resolved[0] -ne $expected) {
                throw "$exe resolved to $($resolved -join ', '), expected $expected."
            }
            Write-Output "$exe -> $expected"
        }
        $version = @(Invoke-Checked (Join-Path $bin 'iverilog.exe') @('-V'))
        $vvpVersion = @(Invoke-Checked (Join-Path $bin 'vvp.exe') @('-V'))
        if (@($version | Where-Object { "$_" -like "*($versionTag)*" }).Count -eq 0 -or
            @($vvpVersion | Where-Object { "$_" -like "*($versionTag)*" }).Count -eq 0) {
            throw "Expected Icarus and VVP version tag $versionTag."
        }
        Write-Output ($version | Select-Object -First 1)
        Write-Output ($vvpVersion | Select-Object -First 1)
        $output = Join-Path $smoke "smoke-$([IO.Path]::GetFileName($Root)).vvp"
        Invoke-Checked (Join-Path $bin 'iverilog.exe') @('-g2012', '-s', 'smoke', '-o', $output, 'smoke.v')
        $result = @(Invoke-Checked (Join-Path $bin 'vvp.exe') @($output))
        Write-Output $result
        if ('PASS Windows runtime smoke' -notin $result) {
            throw 'The vvp smoke test did not print the expected output.'
        }
    } finally {
        Pop-Location
        $env:PATH = $savedPath
        $env:TMP = $savedTmp
        $env:TEMP = $savedTemp
    }
}

$onPath = Get-Command "$target-g++.exe" -CommandType Application -ErrorAction SilentlyContinue |
    Select-Object -First 1
$mingwCandidates = @(
    if ($env:CONDA_PREFIX) { Join-Path $env:CONDA_PREFIX 'Library/mingw-w64/bin' }
    if ($env:CONDA_EXE) { Join-Path (Split-Path -Parent (Split-Path -Parent $env:CONDA_EXE)) 'Library/mingw-w64/bin' }
    if ($onPath) { Split-Path -Parent $onPath.Source }
    Join-Path $env:USERPROFILE 'miniconda3/Library/mingw-w64/bin'
)
$cygwinCandidates = @(
    if ($env:CYGWIN_ROOT) { Join-Path $env:CYGWIN_ROOT 'bin' }
    'D:\tools\cygwin\bin'
    'C:\cygwin64\bin'
)
$MinGWBin = Find-ToolDirectory $MinGWBin $mingwCandidates "$target-g++.exe" 'MinGWBin'
$CygwinBin = Find-ToolDirectory $CygwinBin $cygwinCandidates 'cygcheck.exe' 'CygwinBin'
$bash = Join-Path $CygwinBin 'bash.exe'
$cygpath = Join-Path $CygwinBin 'cygpath.exe'
$cc = Join-Path $MinGWBin "$target-gcc.exe"
$cxx = Join-Path $MinGWBin "$target-g++.exe"
$objdump = Join-Path $MinGWBin 'objdump.exe'
foreach ($compiler in @($cc, $cxx)) {
    if ((Invoke-Checked $compiler @('-dumpmachine')) -ne $target) {
        throw "Expected an x64 MinGW compiler at $compiler."
    }
}
$dllHashes = @{}
foreach ($dll in $dllNames) {
    # Resolve only beside the selected compiler, never from PATH.
    $file = Join-Path $MinGWBin $dll
    if (-not (Test-Path -LiteralPath $file -PathType Leaf) -or
        (Invoke-Checked $objdump @('-f', $file) | Out-String) -notmatch 'file format pei-x86-64') {
        throw "Expected a 64-bit Windows DLL from the selected MinGW toolchain at $file."
    }
    $dllHashes[$dll] = (Get-FileHash -LiteralPath $file).Hash
}

if (-not (Test-DirectorySlot $build)) {
    [void][IO.Directory]::CreateDirectory($build)
}
$lockPath = Join-Path $build 'build.lock'
try {
    $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
} catch {
    throw "Cannot acquire $lockPath. Another build may be running. $_"
}

try {
    $hasRuntime = Test-DirectorySlot $runtime
    $hasPrevious = Test-DirectorySlot $previous
    $started = [DateTimeOffset]::UtcNow
    $run = Join-Path $build "$($started.ToString('yyyyMMdd-HHmmss'))-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $source = Join-Path $run 'source'
    $native = Join-Path $run 'native'
    $smoke = Join-Path $run 'smoke'
    $stage = Join-Path $run 'stage'
    foreach ($dir in @($source, $native, $smoke, $stage)) {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    Write-Host "Build directory: $run"

    $branch = (Read-Git @('rev-parse', '--abbrev-ref', 'HEAD')).Trim()
    $head = (Read-Git @('rev-parse', 'HEAD')).Trim()
    $state = Read-Git @('status', '--porcelain=v1', '--untracked-files=all')
    $unstaged = Read-Git @('diff', '--no-ext-diff', '--stat')
    $staged = Read-Git @('diff', '--cached', '--no-ext-diff', '--stat')
    $versionTag = (Read-Git @('describe', '--tags', '--always', $head)).Trim()
    if ($state) { $versionTag += '-dirty' }
    if ($versionTag -match '[^A-Za-z0-9_.+/-]') {
        throw "Cannot use Git describe output as a C version string: $versionTag"
    }
    $metadata = @(
        "Branch: $branch"
        "HEAD: $head"
        "Version tag: $versionTag"
        "Build started (UTC): $($started.ToString('o'))"
        "MinGW bin: $MinGWBin"
        "Cygwin bin: $CygwinBin"
        "Target: $target"
        (Invoke-Checked $cxx @('--version') | Select-Object -First 1)
        (Invoke-Checked $bash @('--version') | Select-Object -First 1)
        ''
        'Git status (porcelain):'
        $(if ($state) { $state.TrimEnd() } else { '(clean)' })
        'Unstaged diff summary:'
        $(if ($unstaged) { $unstaged.TrimEnd() } else { '(empty)' })
        'Staged diff summary:'
        $(if ($staged) { $staged.TrimEnd() } else { '(empty)' })
        ''
        'MinGW DLL source hashes (SHA-256):'
        $(foreach ($dll in $dllNames) { "$($dllHashes[$dll].ToLowerInvariant())  $(Join-Path $MinGWBin $dll)" })
    )

    # Copy tracked and unignored new files from disk, including unstaged edits.
    # Git reports which copies require CRLF conversion and which are binary.
    $convert = [Collections.Generic.List[string]]::new()
    $files = Read-Git @('ls-files', '--cached', '--others', '--exclude-standard', '--eol', '-z')
    foreach ($entry in $files.Split([char]0, [StringSplitOptions]::RemoveEmptyEntries)) {
        $details, $relative = $entry.Split("`t", 2)
        $inputFile = Join-Path $repo $relative
        if (-not [IO.File]::Exists($inputFile)) { continue }
        $outputFile = Join-Path $source $relative
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($outputFile))
        [IO.File]::Copy($inputFile, $outputFile, $true)
        if ($details -match '\bw/(crlf|mixed)\s') { $convert.Add($relative) }
    }
    [IO.File]::WriteAllText((Join-Path $run 'convert-paths'), ($convert -join [char]0))
    [IO.File]::WriteAllText((Join-Path $source 'version_tag.h'), "#define VERSION_TAG `"$versionTag`"`n")

    $script = @'
set -euo pipefail
run=$1
mingw=$2
prefix=$3
jobs=$4
shift 4
export PATH="/usr/bin:$mingw:/cygdrive/c/Windows/System32"
export CC=x86_64-w64-mingw32-gcc CXX=x86_64-w64-mingw32-g++
# The two build-time helpers are C programs that also run as native Windows exes.
export CC_FOR_BUILD="$CC"
export TMPDIR="$run" TMP="$run" TEMP="$run"
test "$(command -v "$CC")" = "$mingw/$CC"
test "$(command -v "$CXX")" = "$mingw/$CXX"

# Some Windows sessions only load the GCC helpers' DLLs from beside the
# helper executable. Keep a working fallback entirely in this build.
mkdir "$run/toolchain-probe"
cd "$run/toolchain-probe"
printf 'int main(void) { return 0; }\n' > probe.c
printf '1 RCDATA { 12 }\n' > probe.rc
probe_toolchain() {
    "$CC" probe.c -o probe-c.exe &&
    "$CXX" -x c++ probe.c -o probe-cxx.exe &&
    windres -i probe.rc -o probe-res.o
}
if probe_toolchain > "$run/toolchain-probe.log" 2>&1; then
    printf 'Selected MinGW toolchain (direct)\n' > "$run/toolchain-mode.txt"
else
    printf 'Selected MinGW toolchain (workspace-local compiler helpers)\n' |
        tee "$run/toolchain-mode.txt" >> "$run/toolchain-probe.log"
    helpers="$run/mingw-helpers"
    wrappers="$run/mingw-wrappers"
    mkdir "$helpers" "$wrappers"
    toolchain_root="$(realpath "$mingw/..")"
    for tool in cc1 cc1plus as ld collect2 lto1 lto-wrapper; do
        program="$("$CC" -print-prog-name="$tool")"
        program="$(realpath -e "$(cygpath -u "${program%$'\r'}")")"
        case "$program" in
            "$toolchain_root"/*) cp "$program" "$helpers/$tool.exe" ;;
            *) echo "MinGW helper outside selected toolchain: $program" >&2; exit 1 ;;
        esac
    done
    cp "$mingw/libgmp-10.dll" "$mingw/zlib1.dll" "$mingw/libwinpthread-1.dll" "$helpers"
    sha256sum "$helpers"/* >> "$run/toolchain-probe.log"
    export IVL_MINGW_BIN="$mingw"
    export IVL_MINGW_CC="$(cygpath -am "$mingw/$CC.exe")"
    export IVL_MINGW_HELPERS="$(cygpath -am "$helpers")/"
    cat > "$wrappers/$CC" <<'WRAPPER'
#!/bin/sh
case "${0##*/}" in
    windres|*-windres)
        exec "$IVL_MINGW_BIN/windres.exe" "--preprocessor=$IVL_MINGW_CC" \
            "--preprocessor-arg=-B$IVL_MINGW_HELPERS" --preprocessor-arg=-E \
            --preprocessor-arg=-xc --preprocessor-arg=-DRC_INVOKED "$@"
        ;;
    *) exec "$IVL_MINGW_BIN/${0##*/}.exe" "-B$IVL_MINGW_HELPERS" "$@" ;;
esac
WRAPPER
    cp "$wrappers/$CC" "$wrappers/$CXX"
    cp "$wrappers/$CC" "$wrappers/windres"
    cp "$wrappers/$CC" "$wrappers/x86_64-w64-mingw32-windres"
    chmod +x "$wrappers"/*
    export PATH="$wrappers:$PATH"
    probe_toolchain >> "$run/toolchain-probe.log" 2>&1
fi

cd "$run/source"
if test -s "$run/convert-paths"; then
    xargs -0 -r dos2unix -q -ascii -- < "$run/convert-paths"
fi
# Git's Windows worktree does not preserve POSIX execute bits.
chmod +x install-sh mkinstalldirs config.guess config.sub
sh autoconf.sh > "$run/autoconf.log" 2>&1
cd "$run/native"
../source/configure --host=x86_64-w64-mingw32 --prefix="$prefix" > "$run/configure.log" 2>&1
# make check launches the executables from the build tree before installation.
for dir in . driver driver-vpi ivlpp vhdlpp vvp; do
    for dll in "$@"; do
        cp "$mingw/$dll" "$dir/"
    done
done
make -j"$jobs" > "$run/build.log" 2>&1
make check > "$run/check.log" 2>&1
make DESTDIR="$run/stage" install > "$run/install.log" 2>&1
'@
    $bashScript = Join-Path $run 'build.sh'
    [IO.File]::WriteAllText($bashScript, $script.Replace("`r`n", "`n") + "`n")
    $prefix = Invoke-Checked $cygpath @('-u', $runtime)
    $runPosix = Invoke-Checked $cygpath @('-u', $run)
    $compilerPosix = Invoke-Checked $cygpath @('-u', $MinGWBin)
    $scriptPosix = Invoke-Checked $cygpath @('-u', $bashScript)
    & $bash --noprofile --norc $scriptPosix $runPosix $compilerPosix $prefix $Jobs @dllNames
    if ($LASTEXITCODE -ne 0) {
        throw "Cygwin build exited with $LASTEXITCODE. See the logs under $run."
    }

    # Cygwin install sets POSIX ACLs. Publish native copies that inherit the
    # Windows build directory's ACLs so a different user can rotate the runtime.
    $installed = Join-Path $stage $prefix.TrimStart('/')
    $candidate = Join-Path $run 'runtime-candidate'
    foreach ($file in (Get-ChildItem -LiteralPath $installed -File -Recurse)) {
        $output = Join-Path $candidate ([IO.Path]::GetRelativePath($installed, $file.FullName))
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($output))
        [IO.File]::Copy($file.FullName, $output)
    }
    foreach ($dir in @('bin', 'lib/ivl')) {
        $destination = Join-Path $candidate $dir
        foreach ($dll in $dllNames) {
            Copy-Item -LiteralPath (Join-Path $MinGWBin $dll) -Destination $destination
        }
    }
    @'
module smoke;
  initial begin
    if ((8'd13 + 8'd29) !== 8'd42) $fatal(1, "sum");
    $display("PASS Windows runtime smoke");
  end
endmodule
'@ | Set-Content -LiteralPath (Join-Path $smoke 'smoke.v') -Encoding ascii
    Test-Runtime $candidate | Tee-Object -FilePath (Join-Path $run 'smoke-stage.log')
    $metadata += Get-Content -LiteralPath (Join-Path $run 'toolchain-mode.txt')
    $metadata += "Build completed (UTC): $([DateTimeOffset]::UtcNow.ToString('o'))"
    $metadata += "Build logs: $run"
    $metadata | Set-Content -LiteralPath (Join-Path $candidate 'BUILD-INFO.txt') -Encoding utf8
    Get-ChildItem -LiteralPath $candidate -File -Recurse |
        Sort-Object FullName |
        ForEach-Object {
            $relative = [IO.Path]::GetRelativePath($candidate, $_.FullName).Replace('\', '/')
            $hash = (Get-FileHash -LiteralPath $_.FullName).Hash.ToLowerInvariant()
            "$hash  $relative"
        } | Set-Content -LiteralPath (Join-Path $candidate 'MANIFEST.sha256') -Encoding ascii

    $older = Join-Path $run 'older-runtime'
    $failed = Join-Path $run 'failed-runtime'
    $parkedPrevious = $false
    $parkedRuntime = $false
    $published = $false
    try {
        if ($hasRuntime) {
            if ($hasPrevious) {
                [IO.Directory]::Move($previous, $older)
                $parkedPrevious = $true
            }
            [IO.Directory]::Move($runtime, $previous)
            $parkedRuntime = $true
        }
        [IO.Directory]::Move($candidate, $runtime)
        $published = $true
        Test-Runtime $runtime | Tee-Object -FilePath (Join-Path $run 'smoke-runtime.log')
    } catch {
        if ($published) { [IO.Directory]::Move($runtime, $failed) }
        if ($parkedRuntime) { [IO.Directory]::Move($previous, $runtime) }
        if ($parkedPrevious) { [IO.Directory]::Move($older, $previous) }
        throw
    }
    Write-Host "Windows runtime ready: $runtime"
} finally {
    $lock.Dispose()
}
