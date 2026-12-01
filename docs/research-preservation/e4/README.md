# E4 result and historical snapshot

The only official E4 result is run `ac0a37ac5be0479da31a52f8b4012294` (29 Nov 2026). See the [active result summary](../../../experiments/e4/experiment_result/summary.md) and the [E4 README](../../../experiments/e4/README.md) for `--verify-active` instructions.

The `7f5ddab6` ZIP is a historical snapshot retained for the [routing-research reproducibility test](../../../experiments/routing_research/algorithms/tests/test_reproducibility.py). It preserves the original root and method manifests, recorded sources, frozen inputs, and 22 artifacts at their original repository-relative paths.

| Run ID | Source revision | Recorded sources | ZIP SHA-256 |
| --- | --- | ---: | --- |
| [7f5ddab6c0f94b20adffc878d3a97217](e4-7f5ddab6c0f94b20adffc878d3a97217.zip) | `865542df74a94ef415847378030d3663d213f743` | 86 | `208425bce88e0ec37765aa0a04f004128adbea93313776cb0027342d0a7cd37b` |

## Verify the historical snapshot

Use Python 3.12 or newer. Verification uses the standard library and needs no package installation, Git checkout, database, or network connection. Run these commands from the directory containing the ZIP. The check stops before extraction if the SHA-256 differs from the value above.

```powershell
$archive = 'e4-7f5ddab6c0f94b20adffc878d3a97217.zip'
$expected = '208425bce88e0ec37765aa0a04f004128adbea93313776cb0027342d0a7cd37b'
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash -ne $expected) {
    throw 'Historical E4 ZIP SHA-256 mismatch.'
}
$snapshot = Join-Path $env:TEMP ("e4-" + [guid]::NewGuid())
Expand-Archive -LiteralPath $archive -DestinationPath $snapshot
python -I -B (Join-Path $snapshot '_e4_snapshot\verify.py')
```

The verifier checks the original manifest digest, run ID, completion status, and every recorded source, input, and artifact hash. It resolves those files inside the extracted snapshot and exits nonzero if verification fails. Expect 86 sources, eight frozen inputs, and 22 artifacts.

## Inspect or reproduce the historical run

Open `experiments/e4/experiment_result/summary.md` within the extraction to inspect the historical results. To reproduce the procedure, use a separate disposable extraction because the runner replaces its active result files on success. The recorded environment uses Windows x64 CPython **3.13.9**. The snapshot contains the matching `experiments/e4/requirements.txt` with all dependency pins, including OR-Tools **9.15.6755**, NumPy **2.1.3**, SciPy **1.18.1**, and Matplotlib **3.11.2**.

From the root of the disposable extraction, check the interpreter version, install the pinned dependencies, and run preflight before running the driver.

```powershell
py -3.13 --version
py -3.13 -m venv .venv-e4
$e4Python = '.\.venv-e4\Scripts\python.exe'
& $e4Python -m pip install -r experiments/e4/requirements.txt
& $e4Python -m pip check
& $e4Python -B experiments/e4/run_e4.py --preflight-only
```

After confirming Python 3.13.9 and a successful preflight, `& $e4Python -B experiments/e4/run_e4.py` runs the three methods and writes a new result set inside the disposable extraction. A reproduction generates a new run ID and execution timings.

## Byte reconstruction

The snapshot preserves the original bytes. `run_e4.py` uses CRLF on line 254 and LF elsewhere, and `test_harness/test_e4_publication.py` uses CRLF on line 148 and LF elsewhere. Avoid saving or normalizing extracted files before verification.
