Add-Type -AssemblyName System.Drawing
$g = [System.Drawing.Bitmap]::FromFile("$PWD\.verify\v3_g_text.jpeg")
$f = [System.Drawing.Bitmap]::FromFile("$PWD\.verify\v3_f_dialog.jpeg")
$strictRed = 0
$sumX = 0.0
$sumY = 0.0
$minX = 99999; $maxX = -1; $minY = 99999; $maxY = -1
for ($y = 950; $y -le 1550; $y += 1) {
  for ($x = 350; $x -le 1050; $x += 1) {
    $c = $g.GetPixel($x, $y)
    if ($c.R -gt 230 -and $c.G -lt 95 -and $c.B -lt 130) {
      $strictRed++
      $sumX += $x; $sumY += $y
      if ($x -lt $minX) { $minX = $x }
      if ($x -gt $maxX) { $maxX = $x }
      if ($y -lt $minY) { $minY = $y }
      if ($y -gt $maxY) { $maxY = $y }
    }
  }
}
if ($strictRed -gt 0) {
  Write-Output ("strict-red px=" + $strictRed + " bbox=[" + $minX + "," + $minY + "][" + $maxX + "," + $maxY + "] centroid=(" + [Math]::Round($sumX / $strictRed) + "," + [Math]::Round($sumY / $strictRed) + ")")
} else {
  Write-Output "strict-red px=0"
}
# dialog present in F? check dialog title band brightness vs G same region
$litF = 0; $litG = 0
for ($y = 1139; $y -le 1204; $y += 2) {
  for ($x = 520; $x -le 741; $x += 2) {
    if ($f.GetPixel($x, $y).R -gt 120) { $litF++ }
    if ($g.GetPixel($x, $y).R -gt 120) { $litG++ }
  }
}
Write-Output ("dialog-title-band lit px F=" + $litF + " G=" + $litG)
