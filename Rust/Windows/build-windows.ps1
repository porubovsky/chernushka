param([switch]$Lite)
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$target = 'x86_64-pc-windows-gnu'
if (-not $Lite) { python ../models.py; if ($LASTEXITCODE -ne 0) { throw "Model download failed" } }
$features = @()
if ($Lite) { $features += '--no-default-features' }
cargo build @features --target $target --release --locked
if ($LASTEXITCODE -ne 0) { throw 'Build failed' }
$metadata = cargo metadata --format-version 1 --filter-platform $target --locked | ConvertFrom-Json
$web = $metadata.packages | Where-Object { $_.name -eq 'webview2-com-sys' } | Select-Object -First 1
$loader = Join-Path (Split-Path $web.manifest_path) 'x64/WebView2Loader.dll'
New-Item -ItemType Directory -Force -Path dist | Out-Null
Copy-Item (Join-Path $metadata.target_directory "$target/release/chernushka.exe") dist/Chernushka.exe
Copy-Item $loader dist/
Copy-Item README.md dist/
Copy-Item ThirdParty.txt dist/
