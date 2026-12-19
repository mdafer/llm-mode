# Creates "Free RAM Manager" shortcuts on the Desktop and in the Start menu (no console window flash).
Add-Type -AssemblyName System.Drawing

$script = Join-Path $PSScriptRoot 'FreeRamManager.ps1'
$ps     = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$ico    = Join-Path $PSScriptRoot 'freerammanager.ico'

# Draw the app icon (green circle with a bolt) and save it as a PNG-in-ICO file.
$bmp = New-Object Drawing.Bitmap 128, 128
$g = [Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = 'AntiAlias'
$g.FillEllipse((New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(22, 163, 74))), 4, 4, 120, 120)
$pts = @(@(72, 16), @(32, 72), @(60, 72), @(52, 112), @(96, 52), @(68, 52)) | ForEach-Object { New-Object Drawing.Point $_[0], $_[1] }
$g.FillPolygon([Drawing.Brushes]::White, [Drawing.Point[]]$pts)
$g.Dispose()
$ms = New-Object IO.MemoryStream
$bmp.Save($ms, [Drawing.Imaging.ImageFormat]::Png)
$png = $ms.ToArray()
$fs = [IO.File]::Create($ico)
$w = New-Object IO.BinaryWriter $fs
$w.Write([uint16]0); $w.Write([uint16]1); $w.Write([uint16]1)                 # ICONDIR
$w.Write([byte]128); $w.Write([byte]128); $w.Write([byte]0); $w.Write([byte]0)  # ICONDIRENTRY
$w.Write([uint16]1); $w.Write([uint16]32); $w.Write([uint32]$png.Length); $w.Write([uint32]22)
$w.Write($png)
$w.Close()

$wsh = New-Object -ComObject WScript.Shell
foreach ($dir in @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('Programs'))) {
    $lnk = $wsh.CreateShortcut((Join-Path $dir 'Free RAM Manager.lnk'))
    $lnk.TargetPath       = $ps
    $lnk.Arguments        = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`""
    $lnk.WorkingDirectory = $PSScriptRoot
    $lnk.WindowStyle      = 7   # minimized, so the console never flashes
    $lnk.IconLocation     = "$ico,0"
    $lnk.Description      = 'Free up memory for local LLMs'
    $lnk.Save()
    Write-Host "Created $($lnk.FullName)"
    # Remove the shortcut from when the app was called "LLM Mode".
    $old = Join-Path $dir 'LLM Mode.lnk'
    if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old; Write-Host "Removed $old" }
}
