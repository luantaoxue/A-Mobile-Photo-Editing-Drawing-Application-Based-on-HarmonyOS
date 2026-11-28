Add-Type -AssemblyName System.Drawing

$files = @{}
foreach ($k in @('a', 'b', 'c', 'd', 'e', 'g')) {
  $name = @{ 'a' = 'v3_a.jpeg'; 'b' = 'v3_b_rotated.jpeg'; 'c' = 'v3_c_reset.jpeg'; 'd' = 'v3_d_watermark.jpeg'; 'e' = 'v3_e_undo.jpeg'; 'g' = 'v3_g_text.jpeg' }[$k]
  $files[$k] = [System.Drawing.Bitmap]::FromFile("$PWD\.verify\$name")
}

function DiffCanvas($p1, $p2) {
  $diff = 0; $total = 0
  for ($y = 298; $y -le 2236; $y += 3) {
    for ($x = 0; $x -le 1257; $x += 3) {
      $c1 = $p1.GetPixel($x, $y); $c2 = $p2.GetPixel($x, $y)
      $d = [Math]::Abs($c1.R - $c2.R) + [Math]::Abs($c1.G - $c2.G) + [Math]::Abs($c1.B - $c2.B)
      $total++
      if ($d -gt 18) { $diff++ }
    }
  }
  return "$diff / $total"
}

Write-Output ("A-vs-C (redo==initial): " + (DiffCanvas $files['a'] $files['c']))
Write-Output ("A-vs-E (undo==initial): " + (DiffCanvas $files['a'] $files['e']))
Write-Output ("A-vs-B (rotate differs): " + (DiffCanvas $files['a'] $files['b']))
Write-Output ("A-vs-D (watermark differs): " + (DiffCanvas $files['a'] $files['d']))

# B rotation direction: sample near image edges inside canvas
$b = $files['b']
Write-Output ("B left-edge  (30,1267): " + $b.GetPixel(30, 1267).ToString())
Write-Output ("B right-edge (1229,1267): " + $b.GetPixel(1229, 1267).ToString())
Write-Output ("B top-inside (630,645): " + $b.GetPixel(630, 645).ToString())
Write-Output ("B bot-inside (630,1885): " + $b.GetPixel(630, 1885).ToString())

# A initial: ground at bottom
$a = $files['a']
Write-Output ("A bot-inside (630,1885): " + $a.GetPixel(630, 1885).ToString())
Write-Output ("A top-band (630,400): " + $a.GetPixel(630, 400).ToString())

# D watermark: bright-pixel (white overlay) density inside image area vs A
$d = $files['d']
$wmPix = 0; $total = 0
for ($y = 640; $y -le 1890; $y += 2) {
  for ($x = 5; $x -le 1255; $x += 2) {
    $cd = $d.GetPixel($x, $y); $ca = $a.GetPixel($x, $y)
    $total++
    $delta = ($cd.R - $ca.R) + ($cd.G - $ca.G) + ($cd.B - $ca.B)
    if ($delta -gt 60) { $wmPix++ }
  }
}
Write-Output ("D watermark-affected px: $wmPix / $total")

# G red text near tap point (630,1267) +-350
$g = $files['g']
$red = 0; $redX = 0; $redY = 0; $n = 0
for ($y = 1000; $y -le 1600; $y += 2) {
  for ($x = 280; $x -le 1000; $x += 2) {
    $cg = $g.GetPixel($x, $y)
    if ($cg.R -gt 180 -and $cg.G -lt 130 -and $cg.B -lt 140) {
      $red++; $redX += $x; $redY += $y; $n++
    }
  }
}
if ($n -gt 0) {
  Write-Output ("G red-text px=$red centroid=(" + [Math]::Round($redX / $n) + "," + [Math]::Round($redY / $n) + ")")
} else {
  Write-Output "G red-text px=0"
}
