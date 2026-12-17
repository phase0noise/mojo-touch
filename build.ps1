<#
  Build a design with ISE 14.7 from the command line.

    .\build.ps1 link            # src\common\*.v + src\link\*.v, top = link_top

  ISE can't run with a UNC working directory, so the build happens in
  %LOCALAPPDATA%\touch-build\<design>. Only the .bin/.bit and a few small
  reports are copied back to .\build\<design>\ (size budget: < 2 GB total).
  UCF = constraints\mojo_v3.ucf + any src\<design>\*.ucf, concatenated.
#>
param(
    [Parameter(Mandatory = $true)][ValidateSet("probe", "link")][string]$Design,
    [string]$Top = "$($Design)_top",
    [string]$Part = 'xc6slx9-2-tqg144'
)
$ErrorActionPreference = 'Stop'
$Proj     = $PSScriptRoot
$Settings = 'C:\Xilinx\14.7\ISE_DS\settings64.bat'
if ($env:ISE_SETTINGS) { $Settings = $env:ISE_SETTINGS }
if (!(Test-Path -LiteralPath $Settings -PathType Leaf)) {
    throw "Set ISE_SETTINGS to the full path of settings64.bat. Checked $Settings"
}
$Bd       = Join-Path $env:LOCALAPPDATA "touch-build\$Design"
$Out      = Join-Path $Proj "build\$Design"

if (Test-Path $Bd) { Remove-Item -Recurse -Force $Bd }
New-Item -ItemType Directory -Force $Bd, $Out | Out-Null

# sources -> local dir
$srcs = @(Get-ChildItem "$Proj\src\common\*.v") + @(Get-ChildItem "$Proj\src\$Design\*.v")
$prj  = foreach ($s in $srcs) {
    Copy-Item $s.FullName $Bd
    "verilog work `"$($s.Name)`""
}
$prj | Set-Content -Encoding ascii "$Bd\$Top.prj"

$ucf = @(Get-Content "$Proj\constraints\mojo_v3.ucf")
foreach ($u in Get-ChildItem "$Proj\src\$Design\*.ucf" -ErrorAction SilentlyContinue) { $ucf += ''; $ucf += Get-Content $u.FullName }
$ucf | Set-Content -Encoding ascii "$Bd\$Top.ucf"

@"
set -tmpdir xst_tmp
set -xsthdpdir xst_hdp
run
-ifn $Top.prj
-ifmt mixed
-top $Top
-ofn $Top.ngc
-ofmt NGC
-p $Part
-opt_mode Speed
-opt_level 1
-keep_hierarchy Soft
"@ | Set-Content -Encoding ascii "$Bd\$Top.xst"
New-Item -ItemType Directory -Force "$Bd\xst_tmp" | Out-Null

$env:XILINX_VC_CHECK_NOOP = '1'
$steps = @(
    "xst -ifn $Top.xst -ofn $Top.syr",
    "ngdbuild -aul -uc $Top.ucf -p $Part $Top.ngc $Top.ngd",
    "map -w -p $Part -o $($Top)_map.ncd $Top.ngd $Top.pcf",
    "par -w $($Top)_map.ncd $Top.ncd $Top.pcf",
    "trce -v 20 -u 20 $Top.ncd $Top.pcf -o $Top.twr",
    "bitgen -w -g Binary:Yes -g Compress -g StartUpClk:CCLK -g UnusedPin:PullDown -g DonePipe:Yes $Top.ncd $Top.bit $Top.pcf"
)

Push-Location $Bd
try {
    foreach ($s in $steps) {
        $tool = $s.Split(' ')[0]
        Write-Host "==> $tool" -ForegroundColor Cyan
        cmd /c "call `"$Settings`" >nul 2>nul && $s > $tool.log 2>&1"
        if ($LASTEXITCODE -ne 0) {
            Get-Content "$tool.log" | Select-String -Pattern 'ERROR' | Select-Object -First 20 | ForEach-Object { Write-Host $_.Line -ForegroundColor Red }
            throw "$tool failed (log: $Bd\$tool.log)"
        }
    }
} finally { Pop-Location }

foreach ($f in "$Top.bin", "$Top.bit", "$Top.syr", "$($Top)_map.mrp", "$Top.par", "$Top.twr") {
    if (Test-Path "$Bd\$f") { Copy-Item "$Bd\$f" $Out }
}

# summary
$twr = Get-Content "$Bd\$Top.twr" -Raw
if ($twr -match '(\d+) timing errors? detected') { Write-Host "timing errors: $($Matches[1])" }
Get-Content "$Bd\$($Top)_map.mrp" | Select-String 'Number of occupied Slices|Number of Slice LUTs|Number of Slice Registers' | ForEach-Object { Write-Host $_.Line.Trim() }
Write-Host "bin: $Out\$Top.bin ($((Get-Item "$Bd\$Top.bin").Length) bytes)" -ForegroundColor Green
