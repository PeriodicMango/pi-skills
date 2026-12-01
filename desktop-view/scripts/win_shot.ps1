param(
  [string]$Title = "",
  [int]$Pad = 0,
  [string]$Out = "",
  [switch]$List,
  [switch]$Screen,
  [switch]$Physical,
  [switch]$Virtualized
)

# Window reader / screen reporter for a Windows host. Run it through winshot.sh, which
# handles the ssh round trip and the temp paths.
#
#   -List                 dump every visible top-level window as hwnd|class|title|x,y,w,h
#                         (text only, no pixels - use this first to find the target)
#   -Title <substring>    capture that window. Matches on GetWindowText, picks the largest
#                         match if several, and prints every match.
#   -Pad <n>              add an n-pixel ring around the window, grabbed from the screen.
#                         WARNING: the ring shows whatever is stacked there, including
#                         other windows. Default 0 = the window's own pixels only.
#   -Screen               report the virtual desktop, each monitor's bounds and DPI, the
#                         process's DPI awareness, and the coordinate space -List uses.
#                         Run this before trusting any coordinate you read elsewhere.
#   -Virtualized          opt out of DPI awareness: the process stays DPI-unaware and both
#                         -List and the capture use the virtualized coordinate space. Use
#                         this when the numbers must line up with another DPI-unaware
#                         process (Rainmeter skin geometry, for example). Capture is still
#                         correct for DPI-unaware target apps, but a DPI-aware app (browser,
#                         terminal) is clipped in -Virtualized mode, which is the old bug.
#                         Default is per-monitor aware: physical pixels, no clipping.
#   -Physical             accepted for compatibility, no effect. Per-monitor awareness is
#                         now the default. Do NOT go back to SetProcessDPIAware() (system
#                         awareness): it scales every window by the PRIMARY monitor's
#                         factor, so a window on a monitor with a different scale comes
#                         back letterboxed or clipped.
#
# Why PrintWindow and not CopyFromScreen: CopyFromScreen captures the composited screen, so
# whatever window is stacked on top ends up in the image. PrintWindow asks the target window
# itself, so occlusion and even off-screen placement do not matter. PW_RENDERFULLCONTENT (2)
# is required for DWM-composited windows, otherwise PrintWindow returns a blank bitmap.
#
# Sizing: the bitmap is allocated slightly LARGER than the measured window, pre-filled with
# a sentinel colour, and after PrintWindow the content extent is measured. If the content
# reaches the far edge the bitmap was too small, so it doubles and retries. The final image
# is cropped to the content extent. Nothing assumes PrintWindow filled what we asked for.
#
# Known limits: menu popups, tooltips and context menus are separate top-level windows
# (capture them by their own title or class), the desktop/wallpaper is not a window, and
# minimized windows may come back blank.
#
# ASCII ONLY in this file. PowerShell 5.1 reads .ps1 as ANSI, and non-ASCII comment bytes
# can swallow the following line.

# Force UTF-8 on stdout, otherwise window titles with non-ASCII characters come back
# mojibake through ssh (PowerShell writes them in the console codepage).
[Console]::OutputEncoding = [Text.Encoding]::UTF8

if ($Out -eq "") { $Out = Join-Path $env:TEMP "winshot.png" }

Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @"
using System;
using System.Text;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

public class WinShot {
  public delegate bool EnumProc(IntPtr h, IntPtr p);
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L; public int T; public int R; public int B; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }

  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromWindow(IntPtr h, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr MonitorFromPoint(POINT pt, uint flags);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("kernel32.dll", SetLastError=true)] public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);
  [DllImport("user32.dll", SetLastError=true)] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int v);
  [DllImport("shcore.dll")] public static extern int GetDpiForMonitor(IntPtr hmon, int type, out uint x, out uint y);
  [DllImport("shcore.dll")] public static extern int GetProcessDpiAwareness(IntPtr h, out int v);
  [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);

  // Bounding box of everything that is neither the sentinel colour nor fully transparent.
  // Returns {minX, minY, maxX, maxY}, or {-1,-1,-1,-1} when nothing was drawn.
  // Done here rather than in PowerShell: a 2560x1600 scan is 4M pixels per attempt.
  public static int[] ContentBounds(Bitmap bmp, int sentinelRgb) {
    int w = bmp.Width, h = bmp.Height;
    int sr = (sentinelRgb >> 16) & 0xFF, sg = (sentinelRgb >> 8) & 0xFF, sb = sentinelRgb & 0xFF;
    BitmapData bd = null;
    try {
      bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
      int stride = bd.Stride;
      byte[] buf = new byte[stride * h];
      Marshal.Copy(bd.Scan0, buf, 0, buf.Length);
      int minX = w, minY = h, maxX = -1, maxY = -1;
      for (int y = 0; y < h; y++) {
        int row = y * stride;
        bool rowHit = false;
        for (int x = 0; x < w; x++) {
          int i = row + (x << 2);
          int a = buf[i + 3];
          if (a == 0) continue;
          if (buf[i] == sb && buf[i + 1] == sg && buf[i + 2] == sr) continue;
          rowHit = true;
          if (x < minX) minX = x;
          if (x > maxX) maxX = x;
        }
        if (rowHit) { if (y < minY) minY = y; if (y > maxY) maxY = y; }
      }
      if (maxX < 0) return new int[] { -1, -1, -1, -1 };
      return new int[] { minX, minY, maxX, maxY };
    } finally {
      if (bd != null) bmp.UnlockBits(bd);
    }
  }
  // Fraction of sampled pixels inside the rect that are neither fully transparent nor pure
  // black. Used to decide whether DWM actually composited a region that sits off the
  // desktop: PrintWindow fills those parts with black instead of saying it could not paint
  // them. A fraction rather than a yes/no, because one stray pixel is not content.
  public static double NonBlackFraction(Bitmap bmp, int x0, int y0, int w, int h) {
    if (w <= 0 || h <= 0) return 0.0;
    int xa = Math.Max(0, x0), ya = Math.Max(0, y0);
    int xb = Math.Min(bmp.Width, x0 + w), yb = Math.Min(bmp.Height, y0 + h);
    if (xb <= xa || yb <= ya) return 0.0;
    BitmapData bd = null;
    try {
      bd = bmp.LockBits(new Rectangle(0, 0, bmp.Width, bmp.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
      int stride = bd.Stride;
      byte[] buf = new byte[stride * bmp.Height];
      Marshal.Copy(bd.Scan0, buf, 0, buf.Length);
      long total = 0, hit = 0;
      for (int y = ya; y < yb; y += 2) {
        int row = y * stride;
        for (int x = xa; x < xb; x += 2) {
          int i = row + (x << 2);
          total++;
          if (buf[i + 3] != 0 && (buf[i] | buf[i + 1] | buf[i + 2]) != 0) hit++;
        }
      }
      return total == 0 ? 0.0 : (double)hit / (double)total;
    } finally {
      if (bd != null) bmp.UnlockBits(bd);
    }
  }
}
"@

# ---- DPI awareness: set once, before any coordinate is read -------------------------------
# A DPI-unaware process sees a virtualized coordinate space while PrintWindow renders in
# physical pixels, so a bitmap sized from GetWindowRect clips the right and bottom of the
# window. Per-monitor v2 is the correct level for a process that needs real pixel sizes on
# a multi-monitor box with different scales. Fall back a step at a time on old Windows.
$awareMode = "unaware"
if ($Virtualized) {
  $awareMode = "unaware"
} else {
  try {
    if ([WinShot]::SetProcessDpiAwarenessContext([IntPtr](-4))) { $awareMode = "per-monitor-v2" }
  } catch { }
  if ($awareMode -eq "unaware") {
    try { if ([WinShot]::SetProcessDpiAwareness(2) -eq 0) { $awareMode = "per-monitor" } } catch { }
  }
  if ($awareMode -eq "unaware") {
    try { if ([WinShot]::SetProcessDPIAware()) { $awareMode = "system" } } catch { }
  }
}
if ($awareMode -eq "unaware") { $coords = "virtualized" } else { $coords = "physical" }

if ($Screen) {
  $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
  Write-Output ("VIRTUAL|{0},{1},{2},{3}" -f $vs.Left, $vs.Top, $vs.Width, $vs.Height)
  foreach ($s in [System.Windows.Forms.Screen]::AllScreens) {
    $b = $s.Bounds
    Write-Output ("MONITOR|{0}|{1},{2},{3},{4}|primary={5}" -f $s.DeviceName, $b.X, $b.Y, $b.Width, $b.Height, $s.Primary)
    $pt = New-Object WinShot+POINT
    $pt.X = $b.X; $pt.Y = $b.Y
    $mon = [WinShot]::MonitorFromPoint($pt, 2)
    $dx = [uint32]0; $dy = [uint32]0
    try {
      if ([WinShot]::GetDpiForMonitor($mon, 0, [ref]$dx, [ref]$dy) -eq 0) {
        Write-Output ("MONITOR_DPI|{0}|dpi={1}|scale={2}%" -f $s.DeviceName, $dx, [int]([Math]::Round($dx * 100.0 / 96.0)))
      }
    } catch { }
  }
  $aware = -1
  try { [void][WinShot]::GetProcessDpiAwareness([System.Diagnostics.Process]::GetCurrentProcess().Handle, [ref]$aware) } catch { $aware = -1 }
  $name = switch ($aware) { 0 { "unaware" } 1 { "system" } 2 { "per-monitor" } default { "unknown" } }
  Write-Output ("DPI_AWARENESS|{0}|{1}" -f $aware, $name)
  Write-Output ("CAPTURE|requested={0}|granted={1}|coords={2}" -f $(if ($Virtualized) { "unaware" } else { "per-monitor-v2" }), $awareMode, $coords)
  Write-Output "NOTE|Coordinates in this output, in -List, and in every capture RECT/SIZE line are all in the same space (physical pixels unless -Virtualized). Coordinates from another program are only comparable if its DPI awareness matches this one."
  exit 0
}

$rows = New-Object System.Collections.ArrayList
$cb = [WinShot+EnumProc]{
  param($hw, $p)
  if ([WinShot]::IsWindowVisible($hw)) {
    $t = New-Object System.Text.StringBuilder 512
    [void][WinShot]::GetWindowTextW($hw, $t, 512)
    $c = New-Object System.Text.StringBuilder 512
    [void][WinShot]::GetClassNameW($hw, $c, 512)
    $r = New-Object WinShot+RECT
    [void][WinShot]::GetWindowRect($hw, [ref]$r)
    $w = $r.R - $r.L
    $h = $r.B - $r.T
    if ($w -ge 32 -and $h -ge 32) {
      [void]$rows.Add([pscustomobject]@{
        Hwnd = $hw.ToString(); Class = $c.ToString(); Title = $t.ToString()
        X = $r.L; Y = $r.T; W = $w; H = $h
      })
    }
  }
  return $true
}
[void][WinShot]::EnumWindows($cb, [IntPtr]::Zero)

if ($List -or $Title -eq "") {
  foreach ($r in $rows) {
    Write-Output ("{0}|{1}|{2}|{3},{4},{5},{6}" -f $r.Hwnd, $r.Class, $r.Title, $r.X, $r.Y, $r.W, $r.H)
  }
  exit 0
}

$hits = @($rows | Where-Object { $_.Title.Contains($Title) })
Write-Output ("MATCHCOUNT|" + $hits.Count)
foreach ($h in $hits) {
  Write-Output ("MATCH|{0}|{1}|{2}|{3},{4},{5},{6}" -f $h.Hwnd, $h.Class, $h.Title, $h.X, $h.Y, $h.W, $h.H)
}
if ($hits.Count -eq 0) { Write-Output "NOTFOUND"; exit 1 }

$t = $hits | Sort-Object -Property @{Expression={$_.W * $_.H}} -Descending | Select-Object -First 1
Write-Output ("CHOSEN|{0}|{1}" -f $t.Hwnd, $t.Title)

$hwnd = [IntPtr][long]$t.Hwnd

# ---- measure the window in two ways -------------------------------------------------------
# GetWindowRect includes the invisible DWM resize border (8px per side on a maximized
# window); DWMWA_EXTENDED_FRAME_BOUNDS is the frame a user actually sees. They differ by
# exactly the part that PrintWindow may or may not paint, so report both and treat the
# rendered extent as the truth.
$rw = New-Object WinShot+RECT
[void][WinShot]::GetWindowRect($hwnd, [ref]$rw)
$rd = New-Object WinShot+RECT
$dwmOk = $false
try { $dwmOk = ([WinShot]::DwmGetWindowAttribute($hwnd, 9, [ref]$rd, 16) -eq 0) } catch { $dwmOk = $false }
if ($dwmOk -and (($rd.R - $rd.L) -le 0 -or ($rd.B - $rd.T) -le 0)) { $dwmOk = $false }
# DWM answers in physical pixels even when we asked from a DPI-unaware process, so in
# -Virtualized mode its rect is in a different space than GetWindowRect and mixing them
# would scale the frame by 1.5. That mode deliberately keeps the legacy coordinate space,
# so it keeps the legacy measurement too.
if ($awareMode -eq "unaware") { $dwmOk = $false }

$winX = $rw.L; $winY = $rw.T
$winW = $rw.R - $rw.L; $winH = $rw.B - $rw.T
if ($dwmOk) { $baseX = $rd.L; $baseY = $rd.T; $baseW = $rd.R - $rd.L; $baseH = $rd.B - $rd.T }
else { $baseX = $winX; $baseY = $winY; $baseW = $winW; $baseH = $winH }

$dpi = -1
try { $dpi = [int][WinShot]::GetDpiForWindow($hwnd) } catch { $dpi = -1 }

# How big will PrintWindow actually paint? A DPI-aware target paints at the physical size
# we measured; a DPI-unaware target is stretched by DWM at composition time and paints its
# OWN unscaled pixels, so the expected render size is the physical rect divided by the
# monitor scale. Without this, every Rainmeter skin on a 150% display reads as truncated.
$targetAware = -1
try {
  $tpid = [uint32]0
  [void][WinShot]::GetWindowThreadProcessId($hwnd, [ref]$tpid)
  $ph = [WinShot]::OpenProcess(0x1000, $false, $tpid)
  if ($ph -ne [IntPtr]::Zero) {
    [void][WinShot]::GetProcessDpiAwareness($ph, [ref]$targetAware)
    [void][WinShot]::CloseHandle($ph)
  }
} catch { $targetAware = -1 }

$monDpi = $dpi
$mx = [uint32]0; $my = [uint32]0
try {
  $mon = [WinShot]::MonitorFromWindow($hwnd, 2)
  if ([WinShot]::GetDpiForMonitor($mon, 0, [ref]$mx, [ref]$my) -eq 0 -and $mx -gt 0) { $monDpi = [int]$mx }
} catch { }

# Scan factor between the rect space we measured in and the pixel space PrintWindow paints in:
# a DPI-unaware process is shown virtualized rects, an aware one physical rects, and a target
# paints in its own space. A 150% display makes those differ by 1.5 in one direction or the
# other, which is exactly the bug this script exists to fix.
$scale = 1.0
if ($targetAware -eq 0 -and $monDpi -gt 0) { $scale = 96.0 / $monDpi }
# renderW/H is how far PrintWindow is expected to paint (the whole window rect, scaled for a
# DPI-unaware target); frameW/H is the visible DWM frame inside it, which is what we keep.
$renderW = [int][Math]::Round($winW * $scale)
$renderH = [int][Math]::Round($winH * $scale)
$frameW = [int][Math]::Round($baseW * $scale)
$frameH = [int][Math]::Round($baseH * $scale)
$expW = $renderW
$expH = $renderH
# rounding and DWM's 8px border make an exact match impossible; 4px of slack is noise,
# a real clip is hundreds of pixels
$tol = [Math]::Max(4, [int][Math]::Ceiling(4 / [Math]::Max($scale, 0.1)))

Write-Output ("DPIMODE|{0}|coords={1}" -f $awareMode, $coords)
Write-Output ("RECT|window={0},{1},{2}x{3}|dwm={4},{5},{6}x{7}|dpi={8}" -f `
  $winX, $winY, $winW, $winH, $(if ($dwmOk) { $rd.L } else { "-" }), $(if ($dwmOk) { $rd.T } else { "-" }), `
  $(if ($dwmOk) { $baseW } else { "-" }), $(if ($dwmOk) { $baseH } else { "-" }), $dpi)
Write-Output ("TARGET|pid={0}|awareness={1}|monitor_dpi={2}|scale={3}|render={4}x{5}|frame={6}x{7}" -f $tpid, $targetAware, $monDpi, [Math]::Round($scale, 3), $renderW, $renderH, $frameW, $frameH)

# ---- render, measure the result, retry larger, crop ---------------------------------------
$sentinel = 0xFE01FE
$sentinelColor = [System.Drawing.Color]::FromArgb(255, 0xFE, 0x01, 0xFE)
$margin = 64
$maxAttempts = 3
$bmp = $null
$box = $null
$ok = $false
$attempt = 0
$clipped = $false

while ($attempt -lt $maxAttempts) {
  $attempt++
  $bw = [Math]::Min($expW + $margin, 16384)
  $bh = [Math]::Min($expH + $margin, 16384)
  if ($bmp -ne $null) { $bmp.Dispose(); $bmp = $null }
  $bmp = New-Object System.Drawing.Bitmap($bw, $bh, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.Clear($sentinelColor)
  $hdc = $g.GetHdc()
  $ok = [WinShot]::PrintWindow($hwnd, $hdc, 2)
  $g.ReleaseHdc($hdc)
  $g.Dispose()

  $box = [WinShot]::ContentBounds($bmp, $sentinel)
  $clipped = $false
  if ($box[2] -lt 0) {
    # nothing drawn: give it one bigger try, then give up and say so
    if ($bw -ge 16384 -and $bh -ge 16384) { break }
    $margin = $margin * 2
    continue
  }
  if ($box[2] -ge ($bw - 1) -or $box[3] -ge ($bh - 1)) {
    # content ran into the far edge, so the bitmap was smaller than the real window
    $clipped = $true
    if ($bw -ge 16384 -and $bh -ge 16384) { break }
    $margin = $margin * 2
    continue
  }
  break
}
Write-Output ("PRINTWINDOW|" + $ok)
Write-Output ("ATTEMPTS|{0}|margin={1}" -f $attempt, $margin)

if ($bmp -eq $null -or $box[2] -lt 0) {
  Write-Output ("SIZE|requested={0}x{1}|actual=0x0|dpi={2}|status=empty" -f $expW, $expH, $dpi)
  Write-Output "FAILED|PrintWindow drew nothing (window may be minimized or cloaked)"
  exit 4
}

# PrintWindow paints the visible DWM frame at the bitmap origin and fills the rest of the
# window rect with opaque black, so the painted extent is the window rect while the pixels
# worth keeping are the DWM frame at 0,0. Crop that deterministic rect. A bounding box of
# "coloured pixels" cannot be the crop: the black fill reads as content and would leave a
# band of the invisible resize border in the image.
$cropX = 0; $cropY = 0
$cropW = [Math]::Min($frameW, $bmp.Width)
$cropH = [Math]::Min($frameH, $bmp.Height)
$paintW = $box[2] - $box[0] + 1
$paintH = $box[3] - $box[1] + 1
$missW = [Math]::Max(0, $frameW - $cropW)
$missH = [Math]::Max(0, $frameH - $cropH)

# A window can hang off the desktop. DWM then has no surface for that part, and PrintWindow
# fills it with black rather than failing, which is how a capture comes back silently cut.
# So: work out the visible part, look at what was painted outside it, and if that is black,
# keep only the visible part and say the rest is missing. If DWM did paint real pixels out
# there (it does for some maximized windows) the image is genuinely complete.
$vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
$vx0 = [Math]::Max($winX, $vs.Left)
$vy0 = [Math]::Max($winY, $vs.Top)
$vx1 = [Math]::Min($winX + $winW, $vs.Left + $vs.Width)
$vy1 = [Math]::Min($winY + $winH, $vs.Top + $vs.Height)
$visW = [Math]::Max(0, $vx1 - $vx0)
$visH = [Math]::Max(0, $vy1 - $vy0)
$bVisX = [int][Math]::Round(($vx0 - $winX) * $scale)
$bVisY = [int][Math]::Round(($vy0 - $winY) * $scale)
$bVisW = [int][Math]::Round($visW * $scale)
$bVisH = [int][Math]::Round($visH * $scale)
$offscreen = ($bVisW -lt $renderW - $tol) -or ($bVisH -lt $renderH - $tol)
Write-Output ("VISIBLE|{0},{1},{2}x{3}|window_visible={4}" -f $vx0, $vy0, $visW, $visH, (-not $offscreen))

if ($visW -le 0 -or $visH -le 0) {
  Write-Output ("SIZE|requested={0}x{1}|actual=0x0|dpi={2}|target_awareness={3}|status=offscreen" -f $frameW, $frameH, $dpi, $targetAware)
  Write-Output ("TRUNCATED|visible={0},{1},{2}x{3}|window={4},{5},{6}x{7}|reason=offscreen" -f `
    $vx0, $vy0, $visW, $visH, $winX, $winY, $winW, $winH)
  Write-Output "FAILED|the window lies entirely outside the desktop, so there is nothing to capture"
  exit 3
}

if ($offscreen) {
  # 1% of the sampled pixels outside the visible part counting as content is enough: DWM
  # either composited that region or it did not, and it does not half-paint it.
  $paintedOff = $false
  if (($bVisX + $bVisW) -lt $renderW -and
      ([WinShot]::NonBlackFraction($bmp, $bVisX + $bVisW, 0, $renderW - ($bVisX + $bVisW), $bmp.Height) -ge 0.01)) { $paintedOff = $true }
  if (($bVisY + $bVisH) -lt $renderH -and
      ([WinShot]::NonBlackFraction($bmp, 0, $bVisY + $bVisH, $bmp.Width, $renderH - ($bVisY + $bVisH)) -ge 0.01)) { $paintedOff = $true }
  if ($bVisX -gt 0 -and ([WinShot]::NonBlackFraction($bmp, 0, 0, $bVisX, $bmp.Height) -ge 0.01)) { $paintedOff = $true }
  if ($bVisY -gt 0 -and ([WinShot]::NonBlackFraction($bmp, 0, 0, $bmp.Width, $bVisY) -ge 0.01)) { $paintedOff = $true }

  if (-not $paintedOff) {
    # keep only the visible part of the frame
    $cropX = [Math]::Max(0, $bVisX)
    $cropY = [Math]::Max(0, $bVisY)
    $cropW = [Math]::Min($frameW - $cropX, $bVisW)
    $cropH = [Math]::Min($frameH - $cropY, $bVisH)
    $missW = $frameW - $cropW
    $missH = $frameH - $cropH
  }
}

# Also check that PrintWindow painted as far as the window rect goes. If it painted less,
# part of the window was never composited. Never return that silently.
if ($paintW -lt ($renderW - $tol)) { $missW = [Math]::Max($missW, $frameW - $paintW) }
if ($paintH -lt ($renderH - $tol)) { $missH = [Math]::Max($missH, $frameH - $paintH) }

$status = "full"
if ($clipped) { $status = "clipped" }
elseif ($missW -gt $tol -or $missH -gt $tol) { $status = "truncated" }
# -Virtualized against a DPI-aware target: it painted more pixels than the legacy rect we
# measured, so this image is the top-left of a bigger window. Say so instead of calling it
# full. Unaware targets (Rainmeter) cannot hit this.
if ($status -eq "full" -and $awareMode -eq "unaware" -and ($paintW -gt $renderW + $tol -or $paintH -gt $renderH + $tol)) {
  $status = "legacy-clipped"
  $missW = [Math]::Max($missW, $paintW - $frameW)
  $missH = [Math]::Max($missH, $paintH - $frameH)
}

$win = $bmp.Clone((New-Object System.Drawing.Rectangle($cropX, $cropY, $cropW, $cropH)), $bmp.PixelFormat)
$bmp.Dispose()

# ---- optional ring from the composited screen ---------------------------------------------
# The window area is overwritten by the cropped bitmap afterwards, so an occluder cannot
# leak into the window itself.
$outW = $cropW; $outH = $cropH
$dstX = 0; $dstY = 0
if ($Pad -gt 0) {
  $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
  $rx = [Math]::Max($baseX - $Pad, $vs.Left)
  $ry = [Math]::Max($baseY - $Pad, $vs.Top)
  $rr = [Math]::Min($baseX + $baseW + $Pad, $vs.Left + $vs.Width)
  $rb = [Math]::Min($baseY + $baseH + $Pad, $vs.Top + $vs.Height)
  $outW = $rr - $rx; $outH = $rb - $ry
  $dstX = $baseX - $rx; $dstY = $baseY - $ry
  Write-Output ("RING|{0},{1},{2},{3}" -f $rx, $ry, $outW, $outH)
}

$bmp = New-Object System.Drawing.Bitmap($outW, $outH)
$g = [System.Drawing.Graphics]::FromImage($bmp)
if ($Pad -gt 0) {
  $g.CopyFromScreen($rx, $ry, 0, 0, (New-Object System.Drawing.Size $outW, $outH))
}
# Draw into the physical frame the window occupies, even when the crop came back at the
# target's own (unscaled) size, so a -Pad ring lines up with the window it surrounds.
$g.DrawImage($win, $dstX, $dstY, $baseW, $baseH)
$g.Dispose()
$bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
$bmp.Dispose()
$win.Dispose()

Write-Output ("SIZE|requested={0}x{1}|actual={2}x{3}|dpi={4}|target_awareness={5}|status={6}|dst={7},{8}" -f `
  $frameW, $frameH, $outW, $outH, $dpi, $targetAware, $status, $dstX, $dstY)
if ($status -ne "full") {
  Write-Output ("TRUNCATED|visible={0},{1},{2}x{3}|window={4},{5},{6}x{7}|reason={8}|painted={9}x{10}|expected={11}x{12}" -f `
    $vx0, $vy0, $visW, $visH, $winX, $winY, $winW, $winH, $status, $paintW, $paintH, $renderW, $renderH)
}
Write-Output ("SAVED|" + $Out)

if ($status -eq "full") { exit 0 }
exit 3
