Add-Type -AssemblyName System.Drawing
$g = [System.Drawing.Bitmap]::FromFile("$PWD\.verify\v3_g_text.jpeg")
$a = [System.Drawing.Bitmap]::FromFile("$PWD\.verify\v3_a.jpeg")
$red = 0; $sx = 0; $sy = 0
for ($y = 900; $y -le 1700; $y += 2) {
  for ($x = 350; $x -le 1100; $x += 2) {
    $c = $g.GetPixel($x, $y)
    if ($c.R -gt 230 -and $c.G -lt 95 -and $c.B -lt 130 -and ($c.R - $c.G) -gt 130) {
      $red++; $sx += $x; $sy += $y
    }
  }
}
if ($red -gt 0) {
  Write-Output ("strict red-text px=" + $red + " centroid=(" + [Math]::Round($sx / $red) + "," + [Math]::Round($sy / $red) + ")  tap=(630,1267)")
} else {
  Write-Output "strict red-text px=0"
}
# also verify no strict-red in A (baseline)
$redA = 0
for ($y = 900; $y -le 1700; $y += 2) {
  for ($x = 350; $x -le 1100; $x += 2) {
    $c = $a.GetPixel($x, $y)
    if ($c.R -gt 230 -and $c.G -lt 95 -and $c.B -lt 130 -and ($c.R - $c.G) -gt 130) {
      $redA++
    }
  }
}
Write-Output ("strict red in baseline A: " + $redA)
