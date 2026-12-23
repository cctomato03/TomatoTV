# 为智慧屏 banner / 商店宣传图叠加「番茄TV」字标。
# 依赖 Windows 自带 System.Drawing（Microsoft YaHei UI 字体）。
# 用法：先生成图标，再执行本脚本：
#   node scripts/design/gen_logo.mjs
#   powershell -ExecutionPolicy Bypass -File scripts/design/brand_banners.ps1

Add-Type -AssemblyName System.Drawing

$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path))
$logoDir = Join-Path $root 'design\logo'
$storeDir = Join-Path $root 'design\store'

$title = [string][char]0x756A + [char]0x8304 + 'TV'
$subtitle = -join @(
  [char]0x672C, [char]0x5730, [char]0x4E0E, [char]0x7F51, [char]0x7EDC,
  [char]0x5A92, [char]0x4F53, [char]0x5E93, ' ', [char]0x00B7, ' ',
  [char]0x5927, [char]0x5C4F, [char]0x64AD, [char]0x653E
)

function Get-Font([string]$family, [float]$size, [System.Drawing.FontStyle]$style) {
  try {
    return New-Object System.Drawing.Font($family, $size, $style, [System.Drawing.GraphicsUnit]::Pixel)
  } catch {
    return New-Object System.Drawing.Font('Microsoft YaHei', $size, $style, [System.Drawing.GraphicsUnit]::Pixel)
  }
}

function Add-Wordmark([string]$path, [int]$width, [int]$height) {
  $bytes = [System.IO.File]::ReadAllBytes($path)
  $stream = New-Object System.IO.MemoryStream(, $bytes)
  $bmp = [System.Drawing.Bitmap]::FromStream($stream)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
  $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit

  $titleSize = [Math]::Max(18, [int]($height * 0.155))
  $subSize = [Math]::Max(9, [int]($height * 0.042))
  $showSub = $width -ge 480
  if (-not $showSub) {
    $subSize = 0
  }
  $titleFont = Get-Font 'Microsoft YaHei UI' $titleSize ([System.Drawing.FontStyle]::Bold)
  $subFont = $null
  if ($showSub) {
    $subFont = Get-Font 'Microsoft YaHei UI' $subSize ([System.Drawing.FontStyle]::Regular)
  }
  $titleBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 58, 36, 28))
  $subBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 138, 104, 92))
  $accentBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(255, 229, 72, 53))

  $titleMeasure = $g.MeasureString($title, $titleFont)
  $subMeasure = if ($showSub) { $g.MeasureString($subtitle, $subFont) } else { New-Object System.Drawing.SizeF(0, 0) }
  $gap = if ($showSub) { [int]($height * 0.035) } else { 0 }
  $block = $titleMeasure.Height + $gap + $(if ($showSub) { $subMeasure.Height } else { 0 })
  $x = [int]($width * 0.56)
  $y = [int](($height - $block) / 2)

  $barWidth = [Math]::Max(5, [int]($height * 0.012))
  $barHeight = [int]($titleMeasure.Height * 0.72)
  $barX = $x
  $barY = [int]($y + ($titleMeasure.Height - $barHeight) / 2)
  $g.FillRectangle($accentBrush, $barX, $barY, $barWidth, $barHeight)

  $textX = $barX + $barWidth + [int]($height * 0.022)
  $g.DrawString($title, $titleFont, $titleBrush, [float]$textX, [float]$y)
  if ($showSub) {
    $g.DrawString($subtitle, $subFont, $subBrush, [float]($textX + 3), [float]($y + $titleMeasure.Height + $gap))
  }

  $g.Dispose()
  $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
  $bmp.Dispose()
  $stream.Dispose()
  $titleFont.Dispose()
  if ($subFont -ne $null) {
    $subFont.Dispose()
  }
  $titleBrush.Dispose()
  $subBrush.Dispose()
  $accentBrush.Dispose()
  Write-Output "branded $path"
}

$banners = @(
  @{ w = 1920; h = 1080 },
  @{ w = 1280; h = 720 },
  @{ w = 640; h = 360 },
  @{ w = 320; h = 180 }
)

foreach ($b in $banners) {
  $file = Join-Path $logoDir ("banner_tv_{0}x{1}.png" -f $b.w, $b.h)
  $plain = Join-Path $logoDir ("banner_tv_{0}x{1}_plain.png" -f $b.w, $b.h)
  if (Test-Path -LiteralPath $plain) {
    Copy-Item -LiteralPath $plain -Destination $file -Force
  } else {
    Copy-Item -LiteralPath $file -Destination $plain
  }
  Add-Wordmark $file $b.w $b.h
  Copy-Item -LiteralPath $file -Destination (Join-Path $storeDir ("banner_tv_{0}x{1}.png" -f $b.w, $b.h)) -Force
}

$promo = Join-Path $storeDir 'promo_1024x500.png'
$promoPlain = Join-Path $storeDir 'promo_1024x500_plain.png'
if (Test-Path -LiteralPath $promoPlain) {
  Copy-Item -LiteralPath $promoPlain -Destination $promo -Force
}
if (Test-Path -LiteralPath $promo) {
  Add-Wordmark $promo 1024 500
}

Write-Output 'banner wordmark done'
