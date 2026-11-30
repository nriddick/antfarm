param(
    [string] $Compiler = 'ldc2',
    [switch] $Fast,
    [switch] $RequireMimalloc
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$archive = Join-Path $root 'tests/actors/.build/mimalloc-v3.7.0-windows-release/lib/mimalloc.lib'
$hasMimalloc = Test-Path -LiteralPath $archive
if ($RequireMimalloc -and -not $hasMimalloc) {
    throw 'Build the Release allocator with tests/actors/run-mimalloc-windows.ps1 first.'
}

$targets = if ($Fast) {
    @('throughput', 'dual', 'tail', 'actor_churn', 'forkjoin_bench', 'parallel', 'slot_ring', 'fiber_mt', 'scaling')
} else {
    @('throughput', 'dual', 'tail', 'actor_ready', 'actor_churn', 'scaling', 'offccd', 'c2c',
      'forkjoin_bench', 'parallel', 'slot_ring', 'fiber_mt')
}
if ($hasMimalloc) { $targets += 'actor_churn_mimalloc' }

$opt = if ($Compiler -eq 'ldc2') { @('-O2', '-release') } else { @('-O', '-release') }
$verFlag = if ($Compiler -eq 'ldc2') { '-d-version=AntfarmMimallocV3' } else { '-version=AntfarmMimallocV3' }

Push-Location $root
try {
    foreach ($name in $targets) {
        $sources = switch ($name) {
            'actor_churn_mimalloc' { @('tools/perf/actor_churn.d') }
            'fiber_mt'             { @('tools/perf/ant_fibers/benchmark_mt.d', 'tools/perf/ant_fibers/bench_common.d') }
            default                { @("tools/perf/$name.d") }
        }
        # Library packages must precede the benchmark directory: it also has
        # ant_fibers/actor_wave.d, an executable rather than the library module.
        $args = $opt + @('-i', '-I.', '-Ithreadpool/source', '-Iant_fibers/source',
            '-Iforkjoin/source', '-Itools/perf', '-Itools/perf/ant_fibers',
            "-od=tools/perf/.obj-$name", "-of=tools/perf/$name.exe") + $sources
        if ($name -eq 'actor_churn_mimalloc') {
            if ($Compiler -eq 'ldc2') { $args += '-mscrtlib=libcmt' }
            $args += @($verFlag, $archive)
        }
        & $Compiler @args
        if ($LASTEXITCODE -ne 0) { throw "Build failed: $name" }
    }
}
finally { Pop-Location }
