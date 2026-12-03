# SPDX-License-Identifier: MPL-2.0
# Copyright © 2026 Marcelo Fortes and Inox contributors. All rights reserved.
#
# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

param(
    [string]$InoxExe
)

$ErrorActionPreference = "Stop"

# Programs print UTF-8 (CANON-14); decode their output as UTF-8, not with the
# console code page.
$utf8 = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8

# Runs `inox --run Test` with the bytes of InputPath as standard input, exactly
# as they are in the file: piping Get-Content would re-encode the text (an
# invalid UTF-8 byte would arrive as a valid U+FFFD) and rewrite line breaks.
function Invoke-InoxWithInput {
    param(
        [string]$TestPath,
        [string]$InputPath
    )
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($InoxExe)
    $startInfo.ArgumentList.Add("--run")
    $startInfo.ArgumentList.Add($TestPath)
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $utf8
    $startInfo.StandardErrorEncoding = $utf8
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $bytes = [System.IO.File]::ReadAllBytes($InputPath)
    try {
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.BaseStream.Flush()
    } catch [System.IO.IOException] {
        # The program may stop (a trap) before it reads all of its input.
    }
    $process.StandardInput.Close()
    $process.WaitForExit()
    return [pscustomobject]@{
        Stdout = $stdoutTask.Result
        Stderr = $stderrTask.Result
        ExitCode = $process.ExitCode
    }
}

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if ([string]::IsNullOrWhiteSpace($InoxExe)) {
    $candidateExecutables = @(
        (Join-Path $repoRoot "build\windows-clang-msvc\Debug\inox.exe"),
        (Join-Path $repoRoot "build\Debug\inox.exe"),
        (Join-Path $repoRoot "build\linux-clang-debug\inox"),
        (Join-Path $repoRoot "build\inox"),
        (Join-Path $repoRoot "build-linux\inox"),
        (Join-Path $repoRoot "build-clang\inox")
    )

    $InoxExe = $candidateExecutables | Where-Object {
        Test-Path -LiteralPath $_ -PathType Leaf
    } | Select-Object -First 1

    if ([string]::IsNullOrWhiteSpace($InoxExe)) {
        $InoxExe = Join-Path $repoRoot "build\windows-clang-msvc\Debug\inox.exe"
    }
} elseif (-not [System.IO.Path]::IsPathRooted($InoxExe)) {
    $InoxExe = Join-Path $repoRoot $InoxExe
}

if (-not (Test-Path -LiteralPath $InoxExe -PathType Leaf)) {
    Write-Host "Inox executable not found: $InoxExe"
    Write-Host "Run one of:"
    Write-Host "  Windows: cmake --preset windows-clang-msvc; cmake --build --preset windows-clang-msvc-debug"
    Write-Host "  Linux:   cmake --preset linux-clang-debug; cmake --build --preset linux-clang-debug"
    exit 1
}

# Programs under test create and delete files in their current directory;
# they run from a temporary one, so nothing is left in the repository. The
# build artifacts still go to build\inox-artifacts.
if ([string]::IsNullOrEmpty($env:INOX_OUTPUT_DIR)) {
    $env:INOX_OUTPUT_DIR = Join-Path $repoRoot "build\inox-artifacts"
}
# From a temporary directory the library is not found through the current
# directory, and tests\integration\stdlib would be found first.
if ([string]::IsNullOrEmpty($env:INOX_STDLIB)) {
    $env:INOX_STDLIB = Join-Path $repoRoot "stdlib"
}
$workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("inox-tests-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
Push-Location $workDir

$passed = 0
$failed = 0

function Invoke-InoxTest {
    param(
        [System.IO.FileInfo]$TestFile,
        [bool]$ExpectSuccess
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    & $InoxExe "check" $TestFile.FullName *> $null
    $exitCode = $LASTEXITCODE

    if ($ExpectSuccess) {
        $ok = $exitCode -eq 0
        $expectation = "success"
    } else {
        $ok = $exitCode -ne 0
        $expectation = "failure"
    }

    if ($ok) {
        $script:passed++
        Write-Host "[PASS] $relativePath"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath (expected $expectation, exit code $exitCode)"
    }
}

function Invoke-LlvmEmissionTest {
    param(
        [System.IO.FileInfo]$TestFile,
        [string[]]$RequiredFragments
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $output = & $InoxExe "--emit-llvm" $TestFile.FullName 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $missingFragments = @($RequiredFragments | Where-Object { -not $output.Contains($_) })
    $ok = $exitCode -eq 0 -and $missingFragments.Count -eq 0

    if ($ok) {
        $script:passed++
        Write-Host "[PASS] $relativePath --emit-llvm"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath --emit-llvm"
        Write-Host "       expected exit code 0 and all required LLVM fragments"
        Write-Host "       actual exit code: $exitCode"
        if ($missingFragments.Count -ne 0) {
            Write-Host "       missing: $($missingFragments -join ', ')"
        }
    }
}


function Invoke-LlvmDeclarationOrderTest {
    # The emitted module must contain every fragment, each after the one
    # before it: a declaration LLVM reads in order (a named type before a
    # value of it) is checked here, with no LLVM installed.
    param(
        [System.IO.FileInfo]$TestFile,
        [string[]]$OrderedFragments
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $output = & $InoxExe "--emit-llvm" $TestFile.FullName 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $misplaced = @()
    $position = 0

    foreach ($fragment in $OrderedFragments) {
        $found = $output.IndexOf($fragment, $position)
        if ($found -lt 0) {
            $misplaced += $fragment
        } else {
            $position = $found + $fragment.Length
        }
    }

    $ok = $exitCode -eq 0 -and $misplaced.Count -eq 0

    if ($ok) {
        $script:passed++
        Write-Host "[PASS] $relativePath --emit-llvm (declaration order)"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath --emit-llvm (declaration order)"
        Write-Host "       expected exit code 0 and every LLVM fragment, in order"
        Write-Host "       actual exit code: $exitCode"
        if ($misplaced.Count -ne 0) {
            Write-Host "       missing or out of order: $($misplaced -join ', ')"
        }
    }
}


function Invoke-ModeExitTest {
    param(
        [string]$Mode,
        [System.IO.FileInfo]$TestFile,
        [bool]$ExpectSuccess
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    & $InoxExe $Mode $TestFile.FullName *> $null
    $exitCode = $LASTEXITCODE

    if ($ExpectSuccess) {
        $ok = $exitCode -eq 0
        $expectation = "success"
    } else {
        $ok = $exitCode -ne 0
        $expectation = "failure"
    }

    if ($ok) {
        $script:passed++
        Write-Host "[PASS] $relativePath $Mode"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath $Mode (expected $expectation, exit code $exitCode)"
    }
}

function Invoke-ModeFragmentTest {
    param(
        [string]$Mode,
        [System.IO.FileInfo]$TestFile,
        [string[]]$RequiredFragments
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $output = & $InoxExe $Mode $TestFile.FullName 2>&1 | Out-String
    $exitCode = $LASTEXITCODE
    $missingFragments = @($RequiredFragments | Where-Object { -not $output.Contains($_) })
    $ok = $exitCode -eq 0 -and $missingFragments.Count -eq 0

    if ($ok) {
        $script:passed++
        Write-Host "[PASS] $relativePath $Mode"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath $Mode"
        Write-Host "       expected exit code 0 and all required fragments"
        Write-Host "       actual exit code: $exitCode"
        if ($missingFragments.Count -ne 0) {
            Write-Host "       missing: $($missingFragments -join ', ')"
        }
    }
}

# The runtime library next to the compiler, or INOX_RUNTIME_LIB.
function Get-InoxRuntimeLibrary {
    $runtimeLib = $env:INOX_RUNTIME_LIB
    if ([string]::IsNullOrEmpty($runtimeLib)) {
        $inoxDir = Split-Path -Parent $InoxExe
        $runtimeLib = Join-Path $inoxDir "inoxrt.lib"
        if (-not (Test-Path -LiteralPath $runtimeLib)) {
            $runtimeLib = Join-Path $inoxDir "libinoxrt.a"
        }
    }
    return $runtimeLib
}

# Links the inputs into an executable with clang++; returns its exit code.
function Invoke-InoxLink {
    param($Clang, [string[]]$Inputs, [string]$ExePath)
    $clangArgs = @($Inputs) + @("-o", $ExePath)
    if (-not $IsWindows) {
        $clangArgs += "-lm"
    }
    & $Clang.Source @clangArgs *> $null
    return $LASTEXITCODE
}

function Invoke-LinkedExecutionTest {
    param(
        [System.IO.FileInfo]$TestFile,
        [System.IO.FileInfo]$ExpectedOutputFile
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    # E1 (change console-abi-terminal): every program links libinoxrt.
    $clang = Get-Command clang++ -ErrorAction SilentlyContinue
    if ($null -eq $clang) {
        Write-Host "[SKIP] $relativePath link/run (clang++ not found)"
        return
    }
    $runtimeLib = Get-InoxRuntimeLibrary

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("inox-test-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir | Out-Null
    try {
        $llPath = Join-Path $tempDir "program.ll"
        $exePath = Join-Path $tempDir "program.exe"
        & $InoxExe "--emit-llvm" $TestFile.FullName > $llPath
        $emitExit = $LASTEXITCODE
        if ($emitExit -ne 0) {
            $script:failed++
            Write-Host "[FAIL] $relativePath link/run"
            Write-Host "       LLVM emission failed with exit code $emitExit"
            return
        }

        $clangExit = Invoke-InoxLink $clang @($llPath, $runtimeLib) $exePath
        if ($clangExit -ne 0) {
            $script:failed++
            Write-Host "[FAIL] $relativePath link/run"
            Write-Host "       clang link failed with exit code $clangExit"
            return
        }

        $actual = & $exePath 2>&1 | Out-String
        $expected = Get-Content -LiteralPath $ExpectedOutputFile.FullName -Raw
        $actual = ($actual -replace "`r`n", "`n") -replace "`n+$", ""
        $expected = ($expected -replace "`r`n", "`n") -replace "`n+$", ""

        if ($actual -eq $expected) {
            $script:passed++
            Write-Host "[PASS] $relativePath link/run"
        } else {
            $script:failed++
            Write-Host "[FAIL] $relativePath link/run"
            Write-Host "       expected output:"
            Write-Host $expected
            Write-Host "       actual output:"
            Write-Host $actual
        }
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# The run-time check of an owner given away (trap 17), executed: the
# routines of an Inox program linked with a C++ host whose main calls one of
# them across the ABI (tests/native/owner-check.inox). The program's own main
# is renamed so the host's runs.
function Invoke-NativeOwnerCheckTest {
    param(
        [System.IO.FileInfo]$TestFile,
        [System.IO.FileInfo]$HostFile,
        [string]$ExpectedMessage
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $clang = Get-Command clang++ -ErrorAction SilentlyContinue
    if ($null -eq $clang) {
        Write-Host "[SKIP] $relativePath native host (clang++ not found)"
        return
    }
    $runtimeLib = Get-InoxRuntimeLibrary

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("inox-test-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempDir | Out-Null
    try {
        $emitted = & $InoxExe "--emit-llvm" $TestFile.FullName
        $emitExit = $LASTEXITCODE
        if ($emitExit -ne 0) {
            $script:failed++
            Write-Host "[FAIL] $relativePath native host"
            Write-Host "       LLVM emission failed with exit code $emitExit"
            return
        }
        $llPath = Join-Path $tempDir "program.ll"
        $renamed = @($emitted | ForEach-Object { $_ -replace '^define i32 @main\(', 'define i32 @inox_program_main(' })
        Set-Content -LiteralPath $llPath -Value $renamed -Encoding ascii
        $exePath = Join-Path $tempDir "program.exe"

        $clangExit = Invoke-InoxLink $clang @($llPath, $HostFile.FullName, $runtimeLib) $exePath
        if ($clangExit -ne 0) {
            $script:failed++
            Write-Host "[FAIL] $relativePath native host"
            Write-Host "       clang++ link failed with exit code $clangExit"
            return
        }

        $stderrPath = Join-Path $tempDir "stderr.txt"
        & $exePath 2> $stderrPath > $null
        $runExit = $LASTEXITCODE
        $stderrText = (Get-Content -LiteralPath $stderrPath -Raw) -replace "`r`n", "`n"
        if ($runExit -eq 70 -and $null -ne $stderrText -and $stderrText.Contains($ExpectedMessage)) {
            $script:passed++
            Write-Host "[PASS] $relativePath native host"
        } else {
            $script:failed++
            Write-Host "[FAIL] $relativePath native host"
            Write-Host "       expected exit code 70 and: $ExpectedMessage"
            Write-Host "       actual exit code: $runExit"
            Write-Host "       actual stderr: $stderrText"
        }
    } finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-BuildDriverTest {
    param(
        [System.IO.FileInfo]$TestFile
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $clang = Get-Command clang -ErrorAction SilentlyContinue
    if ($null -eq $clang) {
        Write-Host "[SKIP] $relativePath --build (clang not found)"
        return
    }

    & $InoxExe "--build" $TestFile.FullName *> $null
    $exitCode = $LASTEXITCODE
    if ($exitCode -eq 0) {
        $script:passed++
        Write-Host "[PASS] $relativePath --build"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath --build (exit code $exitCode)"
    }
}

# The driver must show the toolchain's own diagnostics when clang fails. The
# failure is provoked portably: a directory occupies the executable path, so the
# link step cannot write its output.
function Invoke-ToolchainFailureTest {
    param(
        [System.IO.FileInfo]$TestFile
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $clang = Get-Command clang -ErrorAction SilentlyContinue
    if ($null -eq $clang) {
        Write-Host "[SKIP] $relativePath --build (toolchain diagnostics; clang not found)"
        return
    }

    $stem = [System.IO.Path]::GetFileNameWithoutExtension($TestFile.Name)
    $outDir = Join-Path ([System.IO.Path]::GetTempPath()) ("inox-toolchain-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path (Join-Path $outDir $stem) -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $outDir ($stem + ".exe")) -Force | Out-Null
    $previousOutputDir = $env:INOX_OUTPUT_DIR
    $env:INOX_OUTPUT_DIR = $outDir
    try {
        $actual = (& $InoxExe "--build" $TestFile.FullName 2>&1 | Out-String)
        $exitCode = $LASTEXITCODE
    } finally {
        $env:INOX_OUTPUT_DIR = $previousOutputDir
        Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($exitCode -ne 0 -and $actual.Contains("failed while building") -and
        $actual.Contains("linker command failed") -and $actual.Contains("full toolchain output")) {
        $script:passed++
        Write-Host "[PASS] $relativePath --build (toolchain diagnostics)"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath --build (toolchain diagnostics)"
        Write-Host "       exit code: $exitCode"
        Write-Host "       actual error: $actual"
    }
}

function Invoke-RunDriverTest {
    # Command (CANON-23): "--run" (default), "run", or "-" for `inox <file>`
    # alone, which also builds and runs.
    param(
        [System.IO.FileInfo]$TestFile,
        [System.IO.FileInfo]$ExpectedOutputFile,
        [string]$Command = "--run"
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $label = if ($Command -eq "-") { "$relativePath (inox <file>)" } else { "$relativePath $Command" }
    $clang = Get-Command clang -ErrorAction SilentlyContinue
    if ($null -eq $clang) {
        Write-Host "[SKIP] $label (clang not found)"
        return
    }

    if ($Command -eq "-") {
        $actual = & $InoxExe $TestFile.FullName 2>&1 | Out-String
    } else {
        $actual = & $InoxExe $Command $TestFile.FullName 2>&1 | Out-String
    }
    $exitCode = $LASTEXITCODE
    $expected = Get-Content -LiteralPath $ExpectedOutputFile.FullName -Raw
    $actual = ($actual -replace "`r`n", "`n") -replace "`n+$", ""
    $expected = ($expected -replace "`r`n", "`n") -replace "`n+$", ""

    if ($exitCode -eq 0 -and $actual -eq $expected) {
        $script:passed++
        Write-Host "[PASS] $label"
    } else {
        $script:failed++
        Write-Host "[FAIL] $label"
        Write-Host "       exit code: $exitCode"
        Write-Host "       expected output:"
        Write-Host $expected
        Write-Host "       actual output:"
        Write-Host $actual
    }
}

function Invoke-RunDriverInputTest {
    param(
        [System.IO.FileInfo]$TestFile,
        [System.IO.FileInfo]$InputFile,
        [System.IO.FileInfo]$ExpectedOutputFile
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $clang = Get-Command clang -ErrorAction SilentlyContinue
    if ($null -eq $clang) {
        Write-Host "[SKIP] $relativePath --run < input (clang not found)"
        return
    }

    $result = Invoke-InoxWithInput -TestPath $TestFile.FullName -InputPath $InputFile.FullName
    $actual = $result.Stdout + $result.Stderr
    $exitCode = $result.ExitCode
    $expected = Get-Content -LiteralPath $ExpectedOutputFile.FullName -Raw
    $actual = ($actual -replace "`r`n", "`n") -replace "`n+$", ""
    $expected = ($expected -replace "`r`n", "`n") -replace "`n+$", ""

    if ($exitCode -eq 0 -and $actual -eq $expected) {
        $script:passed++
        Write-Host "[PASS] $relativePath --run < input"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath --run < input"
        Write-Host "       exit code: $exitCode"
        Write-Host "       expected output:"
        Write-Host $expected
        Write-Host "       actual output:"
        Write-Host $actual
    }
}

function Invoke-DriverTrapTest {
    param(
        [System.IO.FileInfo]$TestFile,
        [string]$InputPath = ""
    )

    $relativePath = [System.IO.Path]::GetRelativePath($repoRoot, $TestFile.FullName)
    $clang = Get-Command clang -ErrorAction SilentlyContinue
    if ($null -eq $clang) {
        Write-Host "[SKIP] $relativePath --run (expect trap; clang not found)"
        return
    }

    # NAME.trap holds the diagnostic the program must print, for example
    # "Inox runtime error: division by zero" (CANON-19).
    $trapPath = [System.IO.Path]::ChangeExtension($TestFile.FullName, ".trap")
    $expectedMessage = ((Get-Content -LiteralPath $trapPath -TotalCount 1) -replace "`r$", "").Trim()

    # Standard output and standard error are captured separately: when both
    # are piped, Windows gives no ordering between the two streams, so a merged
    # capture can show the runtime diagnostic before output the program had
    # already flushed.
    $stderrPath = [System.IO.Path]::GetTempFileName()
    try {
        if ($InputPath -ne "") {
            $result = Invoke-InoxWithInput -TestPath $TestFile.FullName -InputPath $InputPath
            $stdout = $result.Stdout
            $exitCode = $result.ExitCode
            $stderr = $result.Stderr
        } else {
            $stdout = & $InoxExe "--run" $TestFile.FullName 2>$stderrPath | Out-String
            $exitCode = $LASTEXITCODE
            $stderr = Get-Content -LiteralPath $stderrPath -Raw
        }
    } finally {
        Remove-Item -LiteralPath $stderrPath -Force -ErrorAction SilentlyContinue
    }
    if ($null -eq $stderr) { $stderr = "" }
    $stdout = ($stdout -replace "`r`n", "`n") -replace "`n+$", ""
    $stderr = ($stderr -replace "`r`n", "`n") -replace "`n+$", ""
    $actual = (@($stdout, $stderr) | Where-Object { $_ -ne "" }) -join "`n"

    # A compile error also exits non-zero, so require the runtime diagnostic itself.
    # Optional NAME.out next to NAME.trap: the complete output (program output,
    # runtime diagnostic, driver note) must match exactly, which proves that no
    # handler or ensure block ran.
    $exactPath = [System.IO.Path]::ChangeExtension($TestFile.FullName, ".out")
    $exactOk = $true
    if (Test-Path -LiteralPath $exactPath) {
        # The runtime diagnostic and the driver note go to standard error; the
        # rest of NAME.out is the program's standard output, in order.
        $exactLines = (((Get-Content -LiteralPath $exactPath -Raw) -replace "`r`n", "`n") -replace "`n+$", "") -split "`n"
        $isDiagnostic = { param($line) $line.StartsWith("Inox runtime error:") -or $line.StartsWith("inox:") }
        $expectedOut = ($exactLines | Where-Object { -not (& $isDiagnostic $_) }) -join "`n"
        $expectedErr = ($exactLines | Where-Object { & $isDiagnostic $_ }) -join "`n"
        $exactOk = ($stdout -ceq $expectedOut) -and ($stderr -ceq $expectedErr)
    }
    if ($exitCode -ne 0 -and $expectedMessage -ne "" -and $actual.Contains($expectedMessage) -and $exactOk) {
        $script:passed++
        Write-Host "[PASS] $relativePath --run (trap)"
    } else {
        $script:failed++
        Write-Host "[FAIL] $relativePath --run (trap)"
        Write-Host "       expected the program to compile, run and stop with: $expectedMessage"
        Write-Host "       exit code: $exitCode"
        Write-Host "       actual output:"
        Write-Host $actual
    }
}

# Runs every NAME.inox in a directory according to its sidecar files:
#   NAME.out  exit 0 and exactly this output     NAME.trap  must trap at run time
#   NAME.in   optional standard input
function Invoke-RuntimeTree {
    param([string]$RelativePath)

    $root = Join-Path $repoRoot $RelativePath
    if (-not (Test-Path -LiteralPath $root)) {
        return
    }

    Get-ChildItem -LiteralPath $root -Filter "*.inox" -File | Sort-Object Name | ForEach-Object {
        $testFile = $_
        $base = Join-Path $testFile.DirectoryName ([System.IO.Path]::GetFileNameWithoutExtension($testFile.Name))
        $inputPath = "$base.in"
        $hasInput = Test-Path -LiteralPath $inputPath
        if (Test-Path -LiteralPath "$base.trap") {
            if ($hasInput) {
                Invoke-DriverTrapTest -TestFile $testFile -InputPath $inputPath
            } else {
                Invoke-DriverTrapTest -TestFile $testFile
            }
        } elseif (Test-Path -LiteralPath "$base.out") {
            if ($hasInput) {
                Invoke-RunDriverInputTest `
                    -TestFile $testFile `
                    -InputFile (Get-Item -LiteralPath $inputPath) `
                    -ExpectedOutputFile (Get-Item -LiteralPath "$base.out")
            } else {
                Invoke-RunDriverTest `
                    -TestFile $testFile `
                    -ExpectedOutputFile (Get-Item -LiteralPath "$base.out")
            }
        }
    }
}

# Each NAME.inox must be rejected, and the error output must contain NAME.err.
# Every examples\NAME.inox must build and run: its expected output is
# tests\examples\NAME.out (and its input, if any, tests\examples\NAME.in), so
# the examples directory holds only programs.
function Invoke-Examples {
    $expectedRoot = Join-Path $repoRoot "tests\examples"
    Get-ChildItem -LiteralPath (Join-Path $repoRoot "examples") -Filter "*.inox" -File | Sort-Object Name | ForEach-Object {
        $example = $_
        $name = [System.IO.Path]::GetFileNameWithoutExtension($example.Name)
        $expectedPath = Join-Path $expectedRoot "$name.out"
        $inputPath = Join-Path $expectedRoot "$name.in"
        if (-not (Test-Path -LiteralPath $expectedPath)) {
            $script:failed++
            Write-Host "[FAIL] examples\$($example.Name) runs"
            Write-Host "       missing expected output: $expectedPath"
        } elseif (Test-Path -LiteralPath $inputPath) {
            Invoke-RunDriverInputTest `
                -TestFile $example `
                -InputFile (Get-Item -LiteralPath $inputPath) `
                -ExpectedOutputFile (Get-Item -LiteralPath $expectedPath)
        } else {
            Invoke-RunDriverTest `
                -TestFile $example `
                -ExpectedOutputFile (Get-Item -LiteralPath $expectedPath)
        }
    }
}

function Invoke-DiagnosticTree {
    param([string]$RelativePath)

    $root = Join-Path $repoRoot $RelativePath
    if (-not (Test-Path -LiteralPath $root)) {
        return
    }

    Get-ChildItem -LiteralPath $root -Filter "*.inox" -File | Sort-Object Name | ForEach-Object {
        $testFile = $_
        $relativeFile = [System.IO.Path]::GetRelativePath($repoRoot, $testFile.FullName)
        $expectedPath = Join-Path $testFile.DirectoryName ([System.IO.Path]::GetFileNameWithoutExtension($testFile.Name) + ".err")
        if (-not (Test-Path -LiteralPath $expectedPath)) {
            $script:failed++
            Write-Host "[FAIL] $relativeFile diagnostic"
            Write-Host "       missing expectation file: $expectedPath"
            return
        }
        $expected = ((Get-Content -LiteralPath $expectedPath -Raw) -replace "`r`n", "`n") -replace "`n+$", ""
        $actual = & $InoxExe "--emit-llvm" $testFile.FullName 2>&1 | Out-String
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0 -and $actual.Contains($expected)) {
            $script:passed++
            Write-Host "[PASS] $relativeFile diagnostic"
        } else {
            $script:failed++
            Write-Host "[FAIL] $relativeFile diagnostic"
            Write-Host "       exit code: $exitCode"
            Write-Host "       expected error containing: $expected"
            Write-Host "       actual error: $actual"
        }
    }
}

function Get-InoxTestFiles {
    param(
        [string]$RelativePath,
        [switch]$Recurse
    )

    $root = Join-Path $repoRoot $RelativePath
    if (-not (Test-Path -LiteralPath $root)) {
        return @()
    }

    if ($Recurse) {
        return @(Get-ChildItem -LiteralPath $root -Filter "*.inox" -File -Recurse | Sort-Object FullName)
    }

    return @(Get-ChildItem -LiteralPath $root -Filter "*.inox" -File | Sort-Object FullName)
}

$validTestRoots = @(
    @{ Path = "examples"; Recurse = $false },
    @{ Path = "tests\parser\valid"; Recurse = $true },
    @{ Path = "tests\semantic\valid"; Recurse = $true }
)

$invalidTestRoots = @(
    @{ Path = "tests\invalid"; Recurse = $false },
    @{ Path = "tests\lexer\invalid"; Recurse = $true },
    @{ Path = "tests\parser\invalid"; Recurse = $true },
    @{ Path = "tests\semantic\invalid"; Recurse = $true }
)

foreach ($rootSpec in $validTestRoots) {
    foreach ($test in Get-InoxTestFiles -RelativePath $rootSpec.Path -Recurse:([bool]$rootSpec.Recurse)) {
        Invoke-InoxTest -TestFile $test -ExpectSuccess $true
    }
}

foreach ($rootSpec in $invalidTestRoots) {
    foreach ($test in Get-InoxTestFiles -RelativePath $rootSpec.Path -Recurse:([bool]$rootSpec.Recurse)) {
        Invoke-InoxTest -TestFile $test -ExpectSuccess $false
    }
}

Invoke-ModeFragmentTest `
    -Mode "--dump-tokens" `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\lexer\valid\tokens-keywords-literals.inox")) `
    -RequiredFragments @('Identifier lexeme="Main" normalized="main"', 'Keyword lexeme="Type" normalized="type"', 'Keyword lexeme="Struct" normalized="struct"', 'Keyword lexeme="Retry" normalized="retry"', 'IntegerLiteral lexeme="$2A"', 'StringLiteral lexeme="hello"', 'CharLiteral lexeme=', 'Identifier lexeme="End" normalized="end"', 'Identifier lexeme="Leave" normalized="leave"', 'Keyword lexeme="Ensure" normalized="ensure"', 'Identifier lexeme="Break" normalized="break"', 'Identifier lexeme="Finally" normalized="finally"')

Invoke-ModeExitTest `
    -Mode "--parse-only" `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\parser\valid\canonical-type-and-var.inox")) `
    -ExpectSuccess $true

Invoke-ModeExitTest `
    -Mode "--parse-only" `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\parser\invalid\var-colon.inox")) `
    -ExpectSuccess $false

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\empty.inox")) `
    -RequiredFragments @("define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\integer-function.inox")) `
    -RequiredFragments @("define i64 @inox_sum", "%tmp0 = call i64 @__inox_add_i64(i64 %a, i64 %b)", "ret i64 %tmp0", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\function-call.inox")) `
    -RequiredFragments @("define i64 @inox_sum", "define i64 @inox_double", "%tmp0 = call i64 @inox_sum(i64 %x, i64 %x)", "ret i64 %tmp0", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\local-variables.inox")) `
    -RequiredFragments @("define i64 @inox_compute", "%a = alloca i64", "%b = alloca i64", "store i64 10, ptr %a", "store i64 20, ptr %b", "load i64, ptr %a", "load i64, ptr %b", "call i64 @__inox_add_i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\inline-typed-local.inox")) `
    -RequiredFragments @("define i64 @inox_compute", "%a = alloca i64", "%b = alloca i64", "store i64 10, ptr %a", "store i64 20, ptr %b", "load i64, ptr %a", "load i64, ptr %b", "call i64 @__inox_add_i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\local-assignment.inox")) `
    -RequiredFragments @("define i64 @inox_compute", "%a = alloca i64", "%b = alloca i64", "store i64 10, ptr %a", "store i64 20, ptr %b", "call i64 @__inox_add_i64", "call i64 @__inox_mul_i64", "store i64 %tmp0, ptr %a", "store i64 %tmp3, ptr %b", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\integer-operators.inox")) `
    -RequiredFragments @("define i64 @inox_compute", "%tmp0 = call i64 @__inox_div_i64(i64 %a, i64 %b)", "call i64 @__inox_mod_i64", "call i64 @__inox_shl_i64", "call i64 @__inox_shr_i64", "and i64", "or i64", "xor i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\bool-comparisons.inox")) `
    -RequiredFragments @("define i1 @inox_isgreater", "define i1 @inox_isequal", "define i1 @inox_isdifferent", "icmp sgt i64", "icmp eq i64", "icmp ne i64", "icmp slt i64", "icmp sle i64", "icmp sge i64", "ret i1", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\bool-operators.inox")) `
    -RequiredFragments @("define i1 @inox_both", "define i1 @inox_either", "define i1 @inox_different", "define i1 @inox_notpositive", "and i1", "or i1", "xor i1", "xor i1 %tmp0, true", "ret i1", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\if-return.inox")) `
    -RequiredFragments @("define i64 @inox_max", "icmp sgt i64", "br i1", "label %then0", "label %else0", "then0:", "else0:", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\if-merge.inox")) `
    -RequiredFragments @("define i64 @inox_maxplusone", "%m = alloca i64", "icmp sgt i64", "br i1", "label %then0", "label %else0", "then0:", "else0:", "br label %endif0", "endif0:", "store i64", "load i64", "call i64 @__inox_add_i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\while-loop.inox")) `
    -RequiredFragments @("define i64 @inox_sumto", "whilecond0:", "whilebody0:", "whileend0:", "br i1", "br label %whilecond0", "icmp sgt i64", "call i64 @__inox_add_i64", "call i64 @__inox_sub_i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\while-leave-continue.inox")) `
    -RequiredFragments @("define i64 @inox_findfirstbelow", "whilecond0:", "whilebody0:", "whileend0:", "br i1", "br label %whilecond0", "br label %whileend0", "icmp eq i64", "call i64 @__inox_sub_i64", "store i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\if-no-else.inox")) `
    -RequiredFragments @("define i64 @inox_clamppositive", "%x = alloca i64", "icmp slt i64", "br i1", "label %then0", "label %endif0", "then0:", "br label %endif0", "endif0:", "store i64", "load i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\elif-return.inox")) `
    -RequiredFragments @("define i64 @inox_compare", "icmp sgt i64", "icmp eq i64", "br i1", "elifcond0_0:", "elifthen0_0:", "ret i64 1", "ret i64 0", "ret i64 -1", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\repeat-flexible-end.inox")) `
    -RequiredFragments @("define i64 @inox_countdown", "repeatbody", "repeatend", "br i1", "br label", "icmp", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\repeat-flexible-start.inox")) `
    -RequiredFragments @("define i64 @inox_countdown", "repeatbody", "repeatend", "br i1", "br label", "icmp", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\repeat-flexible-middle.inox")) `
    -RequiredFragments @("define i64 @inox_countdown", "repeatbody", "repeatend", "br i1", "br label", "icmp", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\repeat-leave-continue.inox")) `
    -RequiredFragments @("define i64 @inox_findvalue", "repeatbody", "repeatend", "br i1", "br label", "icmp eq i64", "call i64 @__inox_sub_i64", "store i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\for-range-leave-continue.inox")) `
    -RequiredFragments @("define i64 @inox_sumrange", "forcond", "forbody", "forstep", "forend", "br i1", "br label", "icmp sle i64", "icmp eq i64", "call i64 @__inox_add_i64", "@llvm.sadd.with.overflow.i64", "store i64", "load i64", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\for-range-step.inox")) `
    -RequiredFragments @("define i64 @inox_sumevenuntil", "forcond", "forbody", "forstep", "forend", "store i64 2, ptr %i", "icmp sle i64", "icmp eq i64", "call i64 @__inox_add_i64", "@__inox_for_step_i64(i64 2)", "@llvm.sadd.with.overflow.i64", "br i1", "br label", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\putln-integer.inox")) `
    -RequiredFragments @("declare void @__inox_con_put_i64(i64)", "define i64 @inox_value", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "call void @__inox_runtime_init(i32 %__inox.argc, ptr %__inox.argv)", "call void @__inox_con_put_i64", "call void @__inox_con_put_newline()", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\put-output-basic.inox")) `
    -RequiredFragments @("@.inox.str.", "call void @__inox_con_write(ptr @.inox.str.", "call void @__inox_con_put_bool(i1 zeroext", "call void @__inox_con_put_newline()", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\subroutine-calls.inox")) `
    -RequiredFragments @("define i64 @inox_value", "define void @inox_report", "call void @inox_report", "ret void", "report=", "call void @__inox_con_write", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\struct-basic.inox")) `
    -RequiredFragments @("%tpoint = type { i64, i64 }", "define i64 @inox_sumpoint", "alloca %tpoint", "zeroinitializer", "getelementptr %tpoint", "store i64 10", "store i64 20", "load i64", "call i64 @__inox_add_i64", "call i64 @inox_sumpoint", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\associated-methods.inox")) `
    -RequiredFragments @("%tpoint = type { i64, i64 }", "define void @inox_tpoint.move", "define i64 @inox_tpoint.sum", "ptr %self", "call void @inox_tpoint.move", "call i64 @inox_tpoint.sum", "getelementptr %tpoint", "ret void", "ret i64", "define i32 @main(i32 %__inox.argc, ptr %__inox.argv)", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\struct-field-defaults.inox")) `
    -RequiredFragments @("%tconfig = type { i64, i1 }", "define i64 @inox_getport", "alloca %tconfig", "zeroinitializer", "store i64 8080", "store i1 1", "getelementptr %tconfig", "load i64", "call i64 @inox_getport", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\with-statement.inox")) `
    -RequiredFragments @("%tpoint = type { i64, i64 }", "define i64 @inox_sumpoint", "alloca %tpoint", "getelementptr %tpoint", "store i64 10", "store i64 20", "load i64", "call i64 @__inox_add_i64", "call i64 @inox_sumpoint", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "examples\struct-values.inox")) `
    -RequiredFragments @("%tpoint = type { i64, i64 }", "define %tpoint @inox_makepoint", "define i64 @inox_sumpoint", "define %tpoint @inox_copypoint", "%p.addr = alloca %tpoint", "store %tpoint %p, ptr %p.addr", "load %tpoint", "ret %tpoint", "call %tpoint @inox_makepoint", "call %tpoint @inox_copypoint", "call i64 @inox_sumpoint", "ret i32 0")


Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\codegen\llvm-struct-value-smoke.inox")) `
    -RequiredFragments @("%tpair = type { i64, i64 }", "define %tpair @inox_makepair", "define i64 @inox_sumpair", "call %tpair @inox_makepair", "call i64 @inox_sumpair", "ret i32 0")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\codegen\llvm-string-append-smoke.inox")) `
    -RequiredFragments @("call ptr @__inox_str_concat(i64 3", "call void @__inox_str_append(ptr %s, i64 1", "call void @__inox_str_append(ptr %s, i64 2", "call ptr @__inox_str_concat(i64 2", "ret i32 0")

$exceptionSmokeFragments = if ($IsWindows) {
    @("personality ptr @__CxxFrameHandler3", "catchswitch within none",
      "catchpad within", "[ptr null, i32 64, ptr null]",
      "call ptr @__inox_exception_capture(ptr null)",
      "call i64 @__inox_exception_type", "call void @__inox_exception_release",
      "call void @__inox_exception_rethrow")
} else {
    @("personality ptr @__gxx_personality_v0", "invoke void @inox_fail()",
      "landingpad { ptr, i32 } catch ptr null", "call i64 @__inox_exception_type",
      "call void @__inox_exception_release", "call void @__inox_exception_rethrow")
}
Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\codegen\llvm-exceptions-smoke.inox")) `
    -RequiredFragments $exceptionSmokeFragments

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\codegen\llvm-exceptions-retry-smoke.inox")) `
    -RequiredFragments @("%eh.retry.slot", "%eh.action.slot", "icmp slt i64", "store i32 2", "switch i32", "eh.retry.perform")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\codegen\llvm-owner-check-smoke.inox")) `
    -RequiredFragments @("define i64 @inox_peek(ptr %p)", "icmp eq ptr", "call i1 @llvm.expect.i1(i1", "call void @__inox_arith_fault(i32 17)")

Invoke-LlvmEmissionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\codegen\llvm-loop-conditional-owner-smoke.inox")) `
    -RequiredFragments @("store ptr null, ptr %p ; inox.entry-init", "eh.ensure1:", "call void @__inox_own_free(ptr %", "store ptr null, ptr %p")

Invoke-LlvmDeclarationOrderTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\codegen\llvm-state-global-type-order-smoke.inox")) `
    -OrderedFragments @("%tgrade = type {", "%treport = type { %tgrade", "%`"tpair<string, int64>`" = type {", "@inox.state.report = internal global %treport", "@inox.state.grades = internal global [2 x %tgrade]", "@inox.state.named = internal global %`"tpair<string, int64>`"")

Invoke-NativeOwnerCheckTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\native\owner-check.inox")) `
    -HostFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\native\owner-check-host.cpp")) `
    -ExpectedMessage "Inox runtime error: use of an owner after Move or Free"

Invoke-LinkedExecutionTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\output-basic.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\output-basic.out"))

Invoke-BuildDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.inox"))
Invoke-ToolchainFailureTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.inox"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.out")) `
    -Command "run"
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\run-hello.out")) `
    -Command "-"

# Driver commands (CANON-23): `check` checks without building, `help` and
# `version` are aliases of their switches, a command without a file is an error.
$helloPath = Join-Path $repoRoot "tests\integration\run-hello.inox"
$checkOutput = & $InoxExe "check" $helloPath 2>&1 | Out-String
if ($LASTEXITCODE -eq 0 -and $checkOutput -match "semantic ok") {
    $passed++; Write-Host "[PASS] inox check <file>"
} else {
    $failed++; Write-Host "[FAIL] inox check <file>"; Write-Host "       actual output: $checkOutput"
}
$versionWord = (& $InoxExe "version" 2>&1 | Out-String).Trim()
$versionSwitch = (& $InoxExe "--version" 2>&1 | Out-String).Trim()
if ($versionWord -eq $versionSwitch) {
    $passed++; Write-Host "[PASS] inox version = inox --version"
} else {
    $failed++; Write-Host "[FAIL] inox version = inox --version"
}
$helpOutput = & $InoxExe "help" 2>&1 | Out-String
if ($LASTEXITCODE -eq 0 -and $helpOutput.Contains("inox run <file.inox>")) {
    $passed++; Write-Host "[PASS] inox help"
} else {
    $failed++; Write-Host "[FAIL] inox help"; Write-Host "       actual output: $helpOutput"
}
& $InoxExe "run" *> $null
if ($LASTEXITCODE -ne 0) {
    $passed++; Write-Host "[PASS] inox run without a file is an error"
} else {
    $failed++; Write-Host "[FAIL] inox run without a file is an error"
}
# r3.92 (D4): the words after the file are the program's arguments, and the
# status of Halt is kept.
$argsOutput = (& $InoxExe "run" (Join-Path $repoRoot "tests/integration/system/args.inox") "um arg" "dois" 2>$null | Out-String) -replace "`r`n", "`n"
$argsExit = $LASTEXITCODE
if ($argsExit -eq 2 -and $argsOutput.TrimEnd("`n") -eq "1: um arg`n2: dois") {
    $passed++; Write-Host "[PASS] inox run passes arguments and keeps Halt's status"
} else {
    $failed++; Write-Host "[FAIL] inox run passes arguments and keeps Halt's status"; Write-Host "       exit code: $argsExit"; Write-Host "       actual output: $argsOutput"
}
# r3.98 (CANON-23): programs are built with -O2; `--debug` before the file
# builds them with -O0, and after the file it is the program's word.
$debugOutput = (& $InoxExe "run" "--debug" (Join-Path $repoRoot "tests/integration/system/args.inox") "um arg" "--debug" 2>$null | Out-String) -replace "`r`n", "`n"
$debugExit = $LASTEXITCODE
if ($debugExit -eq 2 -and $debugOutput.TrimEnd("`n") -eq "1: um arg`n2: --debug") {
    $passed++; Write-Host "[PASS] inox run --debug builds without optimization; --debug after the file is an argument"
} else {
    $failed++; Write-Host "[FAIL] inox run --debug builds without optimization; --debug after the file is an argument"; Write-Host "       exit code: $debugExit"; Write-Host "       actual output: $debugOutput"
}
$mathOutput = (& $InoxExe "--debug" (Join-Path $repoRoot "tests/runtime/math-expressions.inox") 2>$null | Out-String) -replace "`r`n", "`n"
$mathExit = $LASTEXITCODE
$mathExpected = (Get-Content -Raw -LiteralPath (Join-Path $repoRoot "tests/runtime/math-expressions.out")) -replace "`r`n", "`n"
if ($mathExit -eq 0 -and $mathOutput.TrimEnd("`n") -eq $mathExpected.TrimEnd("`n")) {
    $passed++; Write-Host "[PASS] inox --debug: math-expressions gives the same values without optimization"
} else {
    $failed++; Write-Host "[FAIL] inox --debug: math-expressions gives the same values without optimization"
}
# PowerShell applies `2>&1 1>$null` left to right: the merged stream would be
# discarded. The diagnostic is looked for in stdout and stderr together.
$trapError = (& $InoxExe "run" "--debug" (Join-Path $repoRoot "tests/runtime/shl-overflow.inox") 2>&1 | Out-String)
$trapExit = $LASTEXITCODE
if ($trapExit -ne 0 -and $trapError -like "*Inox runtime error: integer overflow*") {
    $passed++; Write-Host "[PASS] inox run --debug: a trap stops the program without optimization"
} else {
    $failed++; Write-Host "[FAIL] inox run --debug: a trap stops the program without optimization"; Write-Host "       actual output: $trapError"
}
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\typed-ensure.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\typed-ensure.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\rethrow.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\rethrow.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\plain-except.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\plain-except.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\ensure-propagation.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\ensure-propagation.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-success.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-success.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-exhausted.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-exhausted.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-else.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-else.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-zero.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-zero.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-nested.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\retry-nested.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\taxonomy-arithmetic.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\taxonomy-arithmetic.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\taxonomy-range.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\taxonomy-range.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\ensure-control-transfers.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\ensure-control-transfers.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\nested-loop-ensure-transfers.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\nested-loop-ensure-transfers.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\nested-loop-retry-raise.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\nested-loop-retry-raise.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\until-crossing-ensure.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\exceptions\until-crossing-ensure.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\modules\Main.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\modules\Main.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\modules\math-showcase.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\modules\math-showcase.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\modules\generics-across-modules.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\modules\generics-across-modules.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\stdlib\StdMathDemo.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\stdlib\StdMathDemo.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\stdlib\StdMathExpanded.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\stdlib\StdMathExpanded.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\showcase\account-showcase.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\showcase\account-showcase.out"))
Invoke-RunDriverTest `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\output\variadic-put.inox")) `
    -ExpectedOutputFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\output\variadic-put.out"))
Invoke-RuntimeTree "tests\integration\input"
Invoke-RuntimeTree "tests\runtime"
Invoke-Examples
Invoke-DiagnosticTree "tests\diagnostics"

# r3.99 (CANON-3): each directory of tests/modules is a program of several
# modules; Main.inox is its entry file. Main.out: it runs with exactly that
# output; Main.err: it is rejected with an error containing that text;
# Main.trap: it stops at run time with that diagnostic.
$modulesRoot = Join-Path $repoRoot "tests\modules"
if (Test-Path -LiteralPath $modulesRoot) {
    Get-ChildItem -LiteralPath $modulesRoot -Directory | Sort-Object Name | ForEach-Object {
        $directory = $_
        $relative = [System.IO.Path]::GetRelativePath($repoRoot, $directory.FullName)
        $entry = Get-Item -LiteralPath (Join-Path $directory.FullName "Main.inox")
        $outPath = Join-Path $directory.FullName "Main.out"
        $errPath = Join-Path $directory.FullName "Main.err"
        $trapPath = Join-Path $directory.FullName "Main.trap"
        if (Test-Path -LiteralPath $trapPath) {
            Invoke-DriverTrapTest -TestFile $entry
        } elseif (Test-Path -LiteralPath $outPath) {
            Invoke-RunDriverTest -TestFile $entry -ExpectedOutputFile (Get-Item -LiteralPath $outPath)
        } elseif (Test-Path -LiteralPath $errPath) {
            $expected = ((Get-Content -LiteralPath $errPath -Raw) -replace "`r`n", "`n") -replace "`n+$", ""
            $actual = & $InoxExe "--emit-llvm" $entry.FullName 2>&1 | Out-String
            $exitCode = $LASTEXITCODE
            if ($exitCode -ne 0 -and $actual.Contains($expected)) {
                $script:passed++
                Write-Host "[PASS] $relative diagnostic"
            } else {
                $script:failed++
                Write-Host "[FAIL] $relative diagnostic"
                Write-Host "       expected error containing: $expected"
                Write-Host "       actual error: $actual"
            }
        } else {
            $script:failed++
            Write-Host "[FAIL] $relative"
            Write-Host "       missing Main.out or Main.err"
        }
    }
}
# r3.99: driver cases with their own arguments or environment. "out": the
# driver succeeds and prints exactly the file's text; "fail": it fails with
# an error containing the text. INOX_PATH is set for the case only.
function Invoke-DriverCase {
    param(
        [string]$Label,
        [string]$Kind,
        [string]$Expected,
        [string]$InoxPath,
        [string[]]$Arguments
    )
    if ($Kind -eq "out" -and $Arguments[0] -eq "run" -and $null -eq (Get-Command clang -ErrorAction SilentlyContinue)) {
        Write-Host "[SKIP] $Label (clang not found)"
        return
    }
    $savedPath = $env:INOX_PATH
    Push-Location $repoRoot
    try {
        if ([string]::IsNullOrEmpty($InoxPath)) {
            Remove-Item Env:INOX_PATH -ErrorAction SilentlyContinue
        } else {
            $env:INOX_PATH = $InoxPath
        }
        $actual = (& $InoxExe @Arguments 2>&1 | Out-String)
        $exitCode = $LASTEXITCODE
    } finally {
        Pop-Location
        if ($null -eq $savedPath) {
            Remove-Item Env:INOX_PATH -ErrorAction SilentlyContinue
        } else {
            $env:INOX_PATH = $savedPath
        }
    }
    $actual = ($actual -replace "`r`n", "`n") -replace "`n+$", ""
    if ($Kind -eq "out") {
        $wanted = ((Get-Content -LiteralPath (Join-Path $repoRoot $Expected) -Raw) -replace "`r`n", "`n") -replace "`n+$", ""
        $ok = $exitCode -eq 0 -and $actual -eq $wanted
    } else {
        $wanted = $Expected
        $ok = $exitCode -ne 0 -and $actual.Contains($wanted)
    }
    if ($ok) {
        $script:passed++
        Write-Host "[PASS] $Label"
    } else {
        $script:failed++
        Write-Host "[FAIL] $Label"
        Write-Host "       exit code: $exitCode"
        Write-Host "       expected: $wanted"
        Write-Host "       actual: $actual"
    }
}
$sp = "tests/search-path"
$sep = [System.IO.Path]::PathSeparator
Invoke-DriverCase "D1: --path before INOX_PATH, missing entry skipped" "out" "$sp/Main.out" `
    ((Join-Path $repoRoot "$sp/missing") + $sep + (Join-Path $repoRoot "$sp/inox-path")) `
    @("run", "--path", "$sp/lib", "$sp/Main.inox")
Invoke-DriverCase "D1: INOX_PATH alone" "out" "$sp/Main.env-only.out" (Join-Path $repoRoot "$sp/inox-path") `
    @("run", "$sp/Main.inox")
Invoke-DriverCase "D1: --path to a missing directory" "fail" "--path does not point to an existing directory" "" `
    @("run", "--path", "$sp/nowhere", "$sp/Main.inox")
Invoke-DriverCase "D2: a program file named Std.*" "fail" "the name Std.Thing is reserved" "" `
    @("check", "$sp/Std.Thing.inox")
Invoke-DriverCase "E2: examples/bank runs" "out" "tests/examples/bank.out" "" @("run", "examples/bank/Main.inox")
Invoke-DriverCase "E2: bank balance not writable outside" "fail" "FBalance is not Public in Bank.Accounts" "" `
    @("run", "--path", "examples/bank", "$sp/bank/BalanceWrite.inox")
Invoke-DriverCase "E2: bank balance not readable outside" "fail" "FBalance is not Public in Bank.Accounts" "" `
    @("run", "--path", "examples/bank", "$sp/bank/BalanceRead.inox")
Invoke-DriverCase "E2: bank overdraw stops at the contract" "fail" `
    "precondition violated: Bank.Accounts.TAccount.Withdraw" "" `
    @("run", "--path", "examples/bank", "$sp/bank/Overdraw.inox")
# r3.118: the heading names the module from the first root that holds the
# file (each --path, INOX_PATH, the standard library, the current directory).
Invoke-DriverCase "B4: inox interface of Bank.Accounts" "out" "tests/interface/bank-accounts.out" "" `
    @("interface", "--path", "examples/bank", "examples/bank/Bank/Accounts.inox")
Invoke-DriverCase "B4: the interface's name follows the root (current directory)" "out" `
    "tests/interface/bank-accounts-from-repository.out" "" @("interface", "examples/bank/Bank/Accounts.inox")
Invoke-DriverCase "B4: inox interface of Bank" "out" "tests/interface/bank.out" "" `
    @("interface", "--path", "examples/bank", "examples/bank/Bank.inox")
Invoke-DriverCase "B4: inox interface of Std.DateUtils" "out" "tests/interface/std-dateutils.out" "" `
    @("interface", "stdlib/Std.DateUtils.inox")
Invoke-DriverCase "generic-struct-methods: inox interface of a generic struct's methods" "out" `
    "tests/interface/generic-methods.out" "" `
    @("interface", "--path", "tests/modules/generic-methods", "tests/modules/generic-methods/Pairs.inox")
# F6 (typed-ir): `--dump-tir` prints the typed IR of each program of tests/tir.
foreach ($tirTest in (Get-ChildItem -LiteralPath (Join-Path $repoRoot "tests/tir") -Filter "*.inox" | Sort-Object Name)) {
    Invoke-DriverCase "typed IR: $($tirTest.BaseName)" "out" "tests/tir/$($tirTest.BaseName).tir" "" `
        @("--dump-tir", "tests/tir/$($tirTest.Name)")
}

Invoke-ModeExitTest `
    -Mode "--emit-llvm" `
    -TestFile (Get-Item -LiteralPath (Join-Path $repoRoot "tests\integration\cycles\Cycle.A.inox")) `
    -ExpectSuccess $false

# docs/grammar/grammar.ebnf must agree with the constitution, the lexer and the parser.
$pythonExe = @("python3", "python") | Where-Object {
    $null -ne (Get-Command $_ -ErrorAction SilentlyContinue)
} | Select-Object -First 1
if ($null -eq $pythonExe) {
    Write-Host "[SKIP] docs/grammar/grammar.ebnf consistency (Python 3 not found)"
} else {
    $grammarOutput = & $pythonExe (Join-Path $repoRoot "tools\grammar_consistency.py") $repoRoot 2>&1
    if ($LASTEXITCODE -eq 0) {
        $passed++
        Write-Host "[PASS] docs/grammar/grammar.ebnf consistency"
    } else {
        $failed++
        Write-Host "[FAIL] docs/grammar/grammar.ebnf consistency"
        $grammarOutput | Where-Object { "$_" -match "FAIL|^       " } | ForEach-Object { Write-Host "       $_" }
    }
}

# `inox --version` must match the version and revision at the top of
# docs/openspec/specs/constitution/revisions.md (constitution VERSIONING).
$revisionsText = Get-Content -LiteralPath (Join-Path $repoRoot "docs\openspec\specs\constitution\revisions.md") -Raw
# "Language version: Inox 0.4.0 pre-alpha"; the program prints
# MAJOR.MINOR.RELEASE.BUILD, BUILD being set by each build.
$languageMatch = [regex]::Match($revisionsText, "(?m)^Language version: Inox ([0-9]+\.[0-9]+\.[0-9]+) ([a-z-]+)")
$revisionMatch = [regex]::Match($revisionsText, "(?m)^Canon revision: ([0-9][0-9.]+)")
$expectedVersion = "inox $($languageMatch.Groups[1].Value).<BUILD> $($languageMatch.Groups[2].Value) (canon $($revisionMatch.Groups[1].Value))"
$versionPattern = "^inox " + [regex]::Escape($languageMatch.Groups[1].Value) + "\.[0-9]{1,4} " +
    [regex]::Escape($languageMatch.Groups[2].Value) + " \(canon " + [regex]::Escape($revisionMatch.Groups[1].Value) + "\)$"
$actualVersion = ((& $InoxExe "--version" 2>&1 | Out-String) -replace "`r", "").Trim()
if ($languageMatch.Success -and $revisionMatch.Success -and $actualVersion -match $versionPattern) {
    $passed++
    Write-Host "[PASS] inox --version matches the constitution"
} else {
    $failed++
    Write-Host "[FAIL] inox --version matches the constitution"
    Write-Host "       expected: $expectedVersion"
    Write-Host "       actual: $actualVersion"
}

# Unit tests built next to the compiler: the runtime library (inoxrt-tests)
# and the compiler's own modules (inox-compiler-tests).
foreach ($unit in @(@("inoxrt-tests", "inoxrt unit tests"), @("inox-compiler-tests", "compiler unit tests"))) {
    $unitExe = Join-Path (Split-Path -Parent $InoxExe) ($unit[0] + ".exe")
    if (-not (Test-Path -LiteralPath $unitExe -PathType Leaf)) {
        Write-Host "[SKIP] $($unit[1]) ($($unit[0]).exe not built next to $InoxExe)"
        continue
    }
    $unitOutput = & $unitExe 2>&1
    if ($LASTEXITCODE -eq 0) {
        $passed++
        Write-Host "[PASS] $($unit[1])"
    } else {
        $failed++
        Write-Host "[FAIL] $($unit[1])"
        $unitOutput | ForEach-Object { Write-Host "       $_" }
    }
}

$total = $passed + $failed
Write-Host ""
Write-Host "Summary: $passed passed, $failed failed, $total total"

Pop-Location
Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue

if ($failed -ne 0) {
    exit 1
}

exit 0
