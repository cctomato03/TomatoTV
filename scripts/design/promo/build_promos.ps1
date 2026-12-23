# Generates the five AppGallery promo images (1024x500) from promo_spec.json.
# Text is read from JSON (UTF-8) so this script stays pure ASCII.
# Usage:
#   powershell -ExecutionPolicy Bypass -File scripts/design/promo/build_promos.ps1

Add-Type -AssemblyName System.Drawing

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $scriptDir))
$specPath = Join-Path $scriptDir 'promo_spec.json'
$outDir = Join-Path $root 'design\store'

$spec = Get-Content -LiteralPath $specPath -Encoding UTF8 -Raw | ConvertFrom-Json
$W = [int]$spec.width
$H = [int]$spec.height

function Get-Font([float]$size, [System.Drawing.FontStyle]$style) {
  try {
    return New-Object System.Drawing.Font('Microsoft YaHei UI', $size, $style, [System.Drawing.GraphicsUnit]::Pixel)
  } catch {
    return New-Object System.Drawing.Font('Microsoft YaHei', $size, $style, [System.Drawing.GraphicsUnit]::Pixel)
  }
}

function New-RoundRect([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
  $p = New-Object System.Drawing.Drawing2D.GraphicsPath
  $d = $r * 2
  $p.AddArc($x, $y, $d, $d, 180, 90)
  $p.AddArc($x + $w - $d, $y, $d, $d, 270, 90)
  $p.AddArc($x + $w - $d, $y + $h - $d, $d, $d, 0, 90)
  $p.AddArc($x, $y + $h - $d, $d, $d, 90, 90)
  $p.CloseFigure()
  return $p
}

function Load-Image([string]$path) {
  $bytes = [System.IO.File]::ReadAllBytes($path)
  $ms = New-Object System.IO.MemoryStream(, $bytes)
  $img = [System.Drawing.Image]::FromStream($ms)
  return @{ Image = $img; Stream = $ms }
}

$accent = [System.Drawing.Color]::FromArgb(255, 229, 72, 53)
$accentSoft = [System.Drawing.Color]::FromArgb(255, 240, 131, 111)
$ink = [System.Drawing.Color]::FromArgb(255, 255, 255, 255)
$inkSoft = [System.Drawing.Color]::FromArgb(255, 206, 176, 167)

$titleFont = Get-Font 46 ([System.Drawing.FontStyle]::Bold)
$kickerFont = Get-Font 21 ([System.Drawing.FontStyle]::Bold)
$bulletFont = Get-Font 19 ([System.Drawing.FontStyle]::Regular)
$brandFont = Get-Font 22 ([System.Drawing.FontStyle]::Bold)

$accentBrush = New-Object System.Drawing.SolidBrush($accent)
$accentSoftBrush = New-Object System.Drawing.SolidBrush($accentSoft)
$inkBrush = New-Object System.Drawing.SolidBrush($ink)
$inkSoftBrush = New-Object System.Drawing.SolidBrush($inkSoft)

$logoPath = Join-Path $root 'design\logo\logo_128.png'
if (-not (Test-Path -LiteralPath $logoPath)) { $logoPath = Join-Path $root 'design\logo\logo_96.png' }
if (-not (Test-Path -LiteralPath $logoPath)) { $logoPath = Join-Path $root 'design\logo\logo_256.png' }

function Draw-Base([System.Drawing.Graphics]$g) {
  $rect = New-Object System.Drawing.Rectangle(0, 0, $W, $H)
  $grad = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
    $rect,
    [System.Drawing.Color]::FromArgb(255, 24, 13, 11),
    [System.Drawing.Color]::FromArgb(255, 53, 24, 19),
    [System.Drawing.Drawing2D.LinearGradientMode]::ForwardDiagonal)
  $g.FillRectangle($grad, $rect)
  $grad.Dispose()

  $glowPath = New-Object System.Drawing.Drawing2D.GraphicsPath
  $glowPath.AddEllipse(620, 150, 720, 720)
  $pgb = New-Object System.Drawing.Drawing2D.PathGradientBrush($glowPath)
  $pgb.CenterColor = [System.Drawing.Color]::FromArgb(90, 229, 72, 53)
  $pgb.SurroundColors = [System.Drawing.Color[]]@([System.Drawing.Color]::FromArgb(0, 229, 72, 53))
  $g.FillPath($pgb, $glowPath)
  $pgb.Dispose()
  $glowPath.Dispose()

  $hair = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(46, 255, 255, 255), 1)
  $g.DrawRectangle($hair, 0, 0, $W - 1, $H - 1)
  $hair.Dispose()
}

function Draw-Brand([System.Drawing.Graphics]$g, [string]$brand, [float]$x, [float]$y, [bool]$dark) {
  $size = 50
  $loaded = Load-Image $logoPath
  $g.DrawImage($loaded.Image, $x, $y, $size, $size)
  $loaded.Image.Dispose()
  $loaded.Stream.Dispose()
  $brush = if ($dark) { $inkBrush } else { $inkBrush }
  $g.DrawString($brand, $brandFont, $brush, [float]($x + $size + 14), [float]($y + 12))
}

function Draw-TextBlock([System.Drawing.Graphics]$g, $item, [float]$x, [float]$top) {
  $g.FillRectangle($accentBrush, $x, $top + 6, 4, 20)
  $g.DrawString($item.kicker, $kickerFont, $accentSoftBrush, [float]($x + 16), [float]$top)

  $titleTop = $top + 42
  $g.DrawString($item.title, $titleFont, $inkBrush, [float]$x, [float]$titleTop)
  $titleSize = $g.MeasureString($item.title, $titleFont)
  $bulletTop = $titleTop + $titleSize.Height + 18

  $i = 0
  foreach ($b in $item.bullets) {
    $by = $bulletTop + ($i * 34)
    $g.FillEllipse($accentBrush, $x + 2, $by + 11, 7, 7)
    $g.DrawString([string]$b, $bulletFont, $inkSoftBrush, [float]($x + 22), [float]$by)
    $i++
  }
}

function Draw-PhoneShot([System.Drawing.Graphics]$g, [string]$path) {
  $loaded = Load-Image $path
  $img = $loaded.Image
  $sh = 452.0
  $sw = [int]([Math]::Round($sh * $img.Width / $img.Height))
  $sx = [float]($W - 66 - $sw)
  $sy = [float](($H - $sh) / 2)

  $shadow = New-RoundPathSafe ($sx - 14) ($sy - 10) ($sw + 28) ($sh + 20) 34
  $sbr = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(70, 0, 0, 0))
  $g.FillPath($sbr, $shadow)
  $sbr.Dispose()
  $shadow.Dispose()

  $clip = New-RoundRect $sx $sy $sw $sh 24
  $g.SetClip($clip)
  $g.DrawImage($img, [int]$sx, [int]$sy, [int]$sw, [int]$sh)
  $g.ResetClip()
  $border = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(60, 255, 255, 255), 1.5)
  $g.DrawPath($border, $clip)
  $border.Dispose()
  $clip.Dispose()
  $img.Dispose()
  $loaded.Stream.Dispose()
}

function New-RoundPathSafe([float]$x, [float]$y, [float]$w, [float]$h, [float]$r) {
  return (New-RoundRect $x $y $w $h $r)
}

function Draw-TvShot([System.Drawing.Graphics]$g, [string]$path) {
  $loaded = Load-Image $path
  $img = $loaded.Image
  $sw = 488.0
  $sh = 275.0
  $sx = [float]($W - 44 - $sw)
  $sy = [float](($H - $sh) / 2)

  $shadow = New-RoundPathSafe ($sx - 14) ($sy - 10) ($sw + 28) ($sh + 20) 30
  $sbr = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(90, 0, 0, 0))
  $g.FillPath($sbr, $shadow)
  $sbr.Dispose()
  $shadow.Dispose()

  $clip = New-RoundRect $sx $sy $sw $sh 18
  $g.SetClip($clip)
  $g.DrawImage($img, [int]$sx, [int]$sy, [int]$sw, [int]$sh)
  $g.ResetClip()
  $border = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(110, 255, 255, 255), 2)
  $g.DrawPath($border, $clip)
  $border.Dispose()
  $clip.Dispose()
  $img.Dispose()
  $loaded.Stream.Dispose()
}

function Draw-WideShot([System.Drawing.Graphics]$g, [string]$path) {
  $loaded = Load-Image $path
  $img = $loaded.Image

  $targetAspect = $W / $H
  $srcW = [double]$img.Width
  $srcH = [double]$img.Height
  if (($srcW / $srcH) -gt $targetAspect) {
    $cropW = $srcH * $targetAspect
    $cropH = $srcH
  } else {
    $cropW = $srcW
    $cropH = $srcW / $targetAspect
  }
  $cropX = ($srcW - $cropW) / 2
  $cropY = ($srcH - $cropH) / 2

  $dest = New-Object System.Drawing.RectangleF(0, 0, [float]$W, [float]$H)
  $srcRect = New-Object System.Drawing.RectangleF([float]$cropX, [float]$cropY, [float]$cropW, [float]$cropH)
  $g.DrawImage($img, $dest, $srcRect, [System.Drawing.GraphicsUnit]::Pixel)
  $img.Dispose()
  $loaded.Stream.Dispose()

  $rect = New-Object System.Drawing.Rectangle(0, 0, $W, $H)
  $overlay = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
    $rect,
    [System.Drawing.Color]::FromArgb(238, 18, 10, 9),
    [System.Drawing.Color]::FromArgb(0, 18, 10, 9),
    [System.Drawing.Drawing2D.LinearGradientMode]::Horizontal)
  $blend = New-Object System.Drawing.Drawing2D.ColorBlend(3)
  $blend.Colors = [System.Drawing.Color[]]@(
    [System.Drawing.Color]::FromArgb(246, 18, 10, 9),
    [System.Drawing.Color]::FromArgb(214, 18, 10, 9),
    [System.Drawing.Color]::FromArgb(0, 18, 10, 9)
  )
  $blend.Positions = [float[]]@(0.0, 0.44, 0.74)
  $overlay.InterpolationColors = $blend
  $g.FillRectangle($overlay, $rect)
  $overlay.Dispose()
}

foreach ($item in $spec.items) {
  $bmp = New-Object System.Drawing.Bitmap($W, $H, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
  $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit

  $shotPath = Join-Path $root ($item.screenshot -replace '/', '\')

  if ($item.layout -eq 'wide') {
    Draw-Base $g
    Draw-Brand $g $spec.brand 64 54 $false
    Draw-TextBlock $g $item 64 150
    Draw-TvShot $g $shotPath
  } else {
    Draw-Base $g
    Draw-Brand $g $spec.brand 64 54 $false
    Draw-TextBlock $g $item 64 150
    Draw-PhoneShot $g $shotPath
  }

  $g.Dispose()
  $out = Join-Path $outDir $item.file
  $bmp.Save($out, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  Write-Output "promo $out"
}

$titleFont.Dispose()
$kickerFont.Dispose()
$bulletFont.Dispose()
$brandFont.Dispose()
$accentBrush.Dispose()
$accentSoftBrush.Dispose()
$inkBrush.Dispose()
$inkSoftBrush.Dispose()
Write-Output 'promo done'
