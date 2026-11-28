$raw = Get-Content ".verify\layout.json" -Raw -Encoding UTF8
$ms = [regex]::Matches($raw, '"bounds":"\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]"[\s\S]{0,800}?"text":"([^"]*)"')
$out = New-Object System.Collections.Generic.List[string]
foreach ($m in $ms) {
  $txt = $m.Groups[5].Value
  if ($txt.Length -gt 0) {
    $out.Add(("TEXT=<{0}> BOUNDS=[{1},{2}][{3},{4}]" -f $txt, $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value, $m.Groups[4].Value))
  }
}
[System.IO.File]::WriteAllLines("$PWD\.verify\buttons.txt", $out, (New-Object System.Text.UTF8Encoding($false)))
Write-Output ("wrote " + $out.Count + " entries")
