# Capture the full virtual desktop after an optional delay.
# Used during acceptance runs to photograph the guide card + virtual pointer
# while a blocking coop_guide tool call is waiting for the user.
#
#   powershell -File .dev/capture-screen.ps1 -OutDir <dir> [-DelaySeconds 10]

param(
  [string]$OutDir = (Join-Path $env:TEMP 'dsh-coop-guide-shots'),
  [int]$DelaySeconds = 0
)

Add-Type -AssemblyName System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CoopShotDpi {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
}
'@

[void][CoopShotDpi]::SetProcessDPIAware()
if ($DelaySeconds -gt 0) { Start-Sleep -Seconds $DelaySeconds }

$x = [CoopShotDpi]::GetSystemMetrics(76)
$y = [CoopShotDpi]::GetSystemMetrics(77)
$width = [CoopShotDpi]::GetSystemMetrics(78)
$height = [CoopShotDpi]::GetSystemMetrics(79)
if ($width -le 0 -or $height -le 0) {
  $x = 0; $y = 0
  $width = [CoopShotDpi]::GetSystemMetrics(0)
  $height = [CoopShotDpi]::GetSystemMetrics(1)
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$bitmap = New-Object System.Drawing.Bitmap $width, $height
$graphics = [System.Drawing.Graphics]::FromImage($bitmap)
try {
  $graphics.CopyFromScreen($x, $y, 0, 0, $bitmap.Size)
  $name = 'coop-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.png'
  $path = Join-Path $OutDir $name
  $bitmap.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  Write-Output $path
} finally {
  $graphics.Dispose()
  $bitmap.Dispose()
}
