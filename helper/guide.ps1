# dsh-coop-guide helper
#
# A single-threaded STA PowerShell process that draws two WPF windows:
#   1. a full-screen, click-through, never-activating overlay with a virtual
#      arrow + target ring (the model points; the real mouse is untouched);
#   2. a top-right guide card that steps the user through a task and reports
#      "done" / "skipped" back over NDJSON.
#
# Protocol (one JSON object per line):
#   <- {"id":1,"cmd":"point","args":{"x":100,"y":200,"label":"点这里"}}
#   -> {"id":1,"ok":true,"result":{"shown":true,"x":100,"y":200}}
#   <- {"id":2,"cmd":"guide","args":{"title":"...","steps":[...],"timeoutMs":600000}}
#   -> {"event":"guide-shown","requestId":2,"steps":2}
#   -> {"event":"guide-done","requestId":2,"step":2,"total":2,"elapsedMs":8300}
#
# The card owns its deadline: a DispatcherTimer closes it and emits
# guide-timeout even if the Node side has already gone away.
#
# IMPORTANT: this file must be saved as UTF-8 *with BOM* and CRLF line endings.
# PowerShell 5.1 decodes a BOM-less script with the ANSI code page and the
# Chinese strings below would turn into mojibake.
#
# DPI: the process is made system-DPI-aware before any window exists, so
# GetSystemMetrics and the target coordinates are physical pixels; WPF layout is
# DIPs and every screen->canvas conversion divides by the overlay window's DPI
# scale. Mixed-DPI multi-monitor desktops use the system (primary) scale.

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml

$nativeCode = @'
using System;
using System.Runtime.InteropServices;

public static class CoopGuideNative
{
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern uint GetDpiForSystem();
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int nIndex);
    [DllImport("user32.dll", SetLastError = true)] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", SetLastError = true)] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_TRANSPARENT = 0x00000020;
    public const int WS_EX_TOOLWINDOW = 0x00000080;
    public const int WS_EX_NOACTIVATE = 0x08000000;

    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const uint SWP_FRAMECHANGED = 0x0020;
    public const uint SWP_SHOWWINDOW = 0x0040;

    public const int SM_CXSCREEN = 0;
    public const int SM_CYSCREEN = 1;
    public const int SM_XVIRTUALSCREEN = 76;
    public const int SM_YVIRTUALSCREEN = 77;
    public const int SM_CXVIRTUALSCREEN = 78;
    public const int SM_CYVIRTUALSCREEN = 79;

    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
}
'@

Add-Type -TypeDefinition $nativeCode -Language CSharp
[void][CoopGuideNative]::SetProcessDPIAware()

$utf8 = New-Object System.Text.UTF8Encoding $false
$script:out = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $utf8)
$script:out.AutoFlush = $true
$script:in = [Console]::OpenStandardInput()

$script:quit = $false
$script:config = @{
  timeoutMs = 600000
  radius = 34
}

$script:overlay = $null
$script:canvas = $null
$script:overlayHwnd = [IntPtr]::Zero
$script:overlayRect = $null
$script:scale = 1.0
$script:dpi = 96
$script:arrow = $null
$script:arrowShift = $null
$script:ring = $null
$script:ringScale = $null
$script:dot = $null
$script:labelBorder = $null
$script:labelText = $null
$script:pointer = @{ visible = $false; x = 0; y = 0; label = '' }

$script:card = $null
$script:guide = @{
  active = $false
  requestId = $null
  steps = @()
  index = 0
  title = ''
  timeoutMs = 0
  startedAt = $null
  deadline = $null
  radius = 34
}
$script:timer = $null

function Write-Line([string]$line) {
  $script:out.WriteLine($line)
}

function Send-Reply($id, [bool]$ok, $payload) {
  $msg = @{ id = $id; ok = $ok }
  if ($ok) { $msg.result = $payload } else { $msg.error = [string]$payload }
  Write-Line ($msg | ConvertTo-Json -Compress -Depth 10)
}

function Send-Event([string]$name, $payload) {
  $msg = @{ event = $name }
  if ($null -ne $payload) {
    foreach ($key in $payload.Keys) { $msg[$key] = $payload[$key] }
  }
  Write-Line ($msg | ConvertTo-Json -Compress -Depth 10)
}

function ConvertTo-Brush([string]$hex) {
  $color = [System.Windows.Media.ColorConverter]::ConvertFromString($hex)
  return New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]$color)
}

function Pump-Messages([int]$milliseconds) {
  $frame = New-Object System.Windows.Threading.DispatcherFrame
  $timer = New-Object System.Windows.Threading.DispatcherTimer
  $timer.Interval = [TimeSpan]::FromMilliseconds($milliseconds)
  $tick = {
    param($sender, $eventArgs)
    $sender.Stop()
    $frame.Continue = $false
  }
  $timer.Add_Tick($tick)
  $timer.Start()
  try {
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
  } finally {
    $timer.Stop()
  }
  $null = $timer.Remove_Tick($tick)
}

function Get-ScreenMetrics {
  $virtualX = [CoopGuideNative]::GetSystemMetrics(76)
  $virtualY = [CoopGuideNative]::GetSystemMetrics(77)
  $virtualWidth = [CoopGuideNative]::GetSystemMetrics(78)
  $virtualHeight = [CoopGuideNative]::GetSystemMetrics(79)
  if ($virtualWidth -le 0 -or $virtualHeight -le 0) {
    $virtualX = 0
    $virtualY = 0
    $virtualWidth = [CoopGuideNative]::GetSystemMetrics(0)
    $virtualHeight = [CoopGuideNative]::GetSystemMetrics(1)
  }
  return @{
    x = [int]$virtualX
    y = [int]$virtualY
    width = [int]$virtualWidth
    height = [int]$virtualHeight
    primaryWidth = [int][CoopGuideNative]::GetSystemMetrics(0)
    primaryHeight = [int][CoopGuideNative]::GetSystemMetrics(1)
  }
}

function Set-NoActivateStyle($window) {
  $interop = New-Object System.Windows.Interop.WindowInteropHelper($window)
  $hwnd = $interop.Handle
  $exStyle = [CoopGuideNative]::GetWindowLong($hwnd, -20)
  $exStyle = $exStyle -bor [CoopGuideNative]::WS_EX_NOACTIVATE -bor [CoopGuideNative]::WS_EX_TOOLWINDOW
  [void][CoopGuideNative]::SetWindowLong($hwnd, -20, $exStyle)
  return $hwnd
}

# ------------------------------------------------------------------ overlay

function Apply-OverlayBounds {
  if ($null -eq $script:overlay -or $null -eq $script:overlayRect) { return }
  $scale = $script:scale
  $rect = $script:overlayRect
  $script:overlay.Left = $rect.x / $scale
  $script:overlay.Top = $rect.y / $scale
  $script:overlay.Width = $rect.width / $scale
  $script:overlay.Height = $rect.height / $scale
  if ($script:overlayHwnd -ne [IntPtr]::Zero) {
    $flags = [CoopGuideNative]::SWP_NOACTIVATE -bor [CoopGuideNative]::SWP_SHOWWINDOW
    [void][CoopGuideNative]::SetWindowPos(
      $script:overlayHwnd,
      [CoopGuideNative]::HWND_TOPMOST,
      [int]$rect.x,
      [int]$rect.y,
      [int]$rect.width,
      [int]$rect.height,
      $flags
    )
  }
}

function Initialize-Overlay {
  if ($null -ne $script:overlay) { return }

  $window = New-Object System.Windows.Window
  $window.WindowStyle = [System.Windows.WindowStyle]::None
  $window.AllowsTransparency = $true
  $window.Background = [System.Windows.Media.Brushes]::Transparent
  $window.Topmost = $true
  $window.ShowInTaskbar = $false
  $window.ShowActivated = $false
  $window.ResizeMode = [System.Windows.ResizeMode]::NoResize
  $window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
  $window.Left = 0
  $window.Top = 0
  $window.Width = 320
  $window.Height = 240

  $canvas = New-Object System.Windows.Controls.Canvas
  $canvas.Background = [System.Windows.Media.Brushes]::Transparent
  $canvas.IsHitTestVisible = $false
  $canvas.Opacity = 1
  $window.Content = $canvas

  $window.Show()
  $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle

  # Click-through + never-activating + no taskbar/alt-tab entry.
  $exStyle = [CoopGuideNative]::GetWindowLong($hwnd, -20)
  $exStyle = $exStyle -bor [CoopGuideNative]::WS_EX_TRANSPARENT -bor [CoopGuideNative]::WS_EX_NOACTIVATE -bor [CoopGuideNative]::WS_EX_TOOLWINDOW
  [void][CoopGuideNative]::SetWindowLong($hwnd, -20, $exStyle)

  $dpi = [CoopGuideNative]::GetDpiForWindow($hwnd)
  if ($dpi -le 0) { $dpi = [CoopGuideNative]::GetDpiForSystem() }
  if ($dpi -le 0) { $dpi = 96 }
  $script:dpi = [int]$dpi
  $script:scale = [double]$dpi / 96.0
  $script:overlayRect = Get-ScreenMetrics
  $script:overlayHwnd = $hwnd
  $script:overlay = $window
  $script:canvas = $canvas

  Apply-OverlayBounds
  $window.UpdateLayout()

  # Soft halo + target ring + centre dot.
  $halo = New-Object System.Windows.Shapes.Ellipse
  $halo.Stroke = ConvertTo-Brush '#33E03131'
  $halo.StrokeThickness = 12
  $halo.IsHitTestVisible = $false
  $halo.Visibility = [System.Windows.Visibility]::Collapsed
  $null = $canvas.Children.Add($halo)

  $ring = New-Object System.Windows.Shapes.Ellipse
  $ring.Stroke = ConvertTo-Brush '#FFE03131'
  $ring.StrokeThickness = 3.2
  $ring.IsHitTestVisible = $false
  $ring.Visibility = [System.Windows.Visibility]::Collapsed
  $ringScale = New-Object System.Windows.Media.ScaleTransform
  $ring.RenderTransformOrigin = New-Object System.Windows.Point 0.5, 0.5
  $ring.RenderTransform = $ringScale
  $null = $canvas.Children.Add($ring)

  $dot = New-Object System.Windows.Shapes.Ellipse
  $dot.Width = 8
  $dot.Height = 8
  $dot.Fill = ConvertTo-Brush '#FFE03131'
  $dot.IsHitTestVisible = $false
  $dot.Visibility = [System.Windows.Visibility]::Collapsed
  $null = $canvas.Children.Add($dot)

  # Virtual arrow: tip at geometry origin (0,0), body extends down-right.
  $arrow = New-Object System.Windows.Shapes.Path
  $arrow.Data = [System.Windows.Media.Geometry]::Parse('M 0,0 L 0,28 L 7.5,21.5 L 12,32 L 18.5,29 L 14,18.5 L 24,18.5 Z')
  $arrow.Fill = ConvertTo-Brush '#FFF7F7FB'
  $arrow.Stroke = ConvertTo-Brush '#FF0B1020'
  $arrow.StrokeThickness = 2.2
  $arrow.StrokeLineJoin = [System.Windows.Media.PenLineJoin]::Round
  $arrow.IsHitTestVisible = $false
  $arrow.Visibility = [System.Windows.Visibility]::Collapsed
  $arrowShift = New-Object System.Windows.Media.TranslateTransform
  $arrow.RenderTransform = $arrowShift
  $null = $canvas.Children.Add($arrow)

  $labelText = New-Object System.Windows.Controls.TextBlock
  $labelText.FontSize = 12
  $labelText.Foreground = ConvertTo-Brush '#FFF2F2F7'
  $labelText.FontFamily = New-Object System.Windows.Media.FontFamily 'Microsoft YaHei UI'
  $labelText.TextWrapping = [System.Windows.TextWrapping]::Wrap
  $labelText.MaxWidth = 300

  $labelBorder = New-Object System.Windows.Controls.Border
  $labelBorder.Background = ConvertTo-Brush '#E61E1E24'
  $labelBorder.BorderBrush = ConvertTo-Brush '#664C6EF5'
  $labelBorder.BorderThickness = New-Object System.Windows.Thickness 1
  $labelBorder.CornerRadius = New-Object System.Windows.CornerRadius 8
  $labelBorder.Padding = New-Object System.Windows.Thickness 9, 5, 9, 5
  $labelBorder.IsHitTestVisible = $false
  $labelBorder.Visibility = [System.Windows.Visibility]::Collapsed
  $labelBorder.Child = $labelText
  $null = $canvas.Children.Add($labelBorder)

  $script:halo = $halo
  $script:ring = $ring
  $script:ringScale = $ringScale
  $script:dot = $dot
  $script:arrow = $arrow
  $script:arrowShift = $arrowShift
  $script:labelBorder = $labelBorder
  $script:labelText = $labelText

  $window.Hide()
}

function Show-Overlay {
  if ($null -eq $script:overlay) { return }
  if (-not $script:overlay.IsVisible) {
    Apply-OverlayBounds
    $script:overlay.Show()
    Apply-OverlayBounds
    $script:overlay.UpdateLayout()
  }
}

function Hide-Overlay {
  if ($null -eq $script:overlay) { return }
  if ($script:overlay.IsVisible) { $script:overlay.Hide() }
}

function Hide-Pointer {
  $script:pointer.visible = $false
  foreach ($element in @($script:halo, $script:ring, $script:dot, $script:arrow, $script:labelBorder)) {
    if ($null -ne $element) { $element.Visibility = [System.Windows.Visibility]::Collapsed }
  }
  if ($null -ne $script:ringScale) {
    $script:ringScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
    $script:ringScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
  }
  if ($null -ne $script:arrowShift) {
    $script:arrowShift.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null)
    $script:arrowShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
  }
  Hide-Overlay
}

function Show-PointerAt([double]$x, [double]$y, [string]$label, [int]$radius) {
  Initialize-Overlay
  Show-Overlay
  if ($null -eq $script:overlay) { return }

  if ($radius -le 0) { $radius = [int]$script:config.radius }
  $scale = $script:scale
  $rect = $script:overlayRect
  $dipX = ($x - $rect.x) / $scale
  $dipY = ($y - $rect.y) / $scale
  $dipRadius = $radius / $scale

  $canvasWidth = $rect.width / $scale
  $canvasHeight = $rect.height / $scale

  # Ring + halo.
  $diameter = $dipRadius * 2
  foreach ($element in @($script:ring, $script:halo)) {
    $element.Width = $diameter
    $element.Height = $diameter
    [System.Windows.Controls.Canvas]::SetLeft($element, $dipX - $dipRadius)
    [System.Windows.Controls.Canvas]::SetTop($element, $dipY - $dipRadius)
    $element.Visibility = [System.Windows.Visibility]::Visible
  }
  $script:halo.StrokeThickness = [Math]::Max(8, $dipRadius * 0.55)

  # Centre dot.
  $script:dot.Width = 8
  $script:dot.Height = 8
  [System.Windows.Controls.Canvas]::SetLeft($script:dot, $dipX - 4)
  [System.Windows.Controls.Canvas]::SetTop($script:dot, $dipY - 4)
  $script:dot.Visibility = [System.Windows.Visibility]::Visible

  # Arrow tip on the target.
  [System.Windows.Controls.Canvas]::SetLeft($script:arrow, $dipX - 1)
  [System.Windows.Controls.Canvas]::SetTop($script:arrow, $dipY - 1)
  $script:arrow.Visibility = [System.Windows.Visibility]::Visible

  # Slide the arrow in from the upper-left and fade it.
  $slideX = New-Object System.Windows.Media.Animation.DoubleAnimation
  $slideX.From = -30
  $slideX.To = 0
  $slideX.Duration = [TimeSpan]::FromMilliseconds(240)
  $slideX.EasingFunction = New-Object System.Windows.Media.Animation.QuadraticEase
  $slideX.EasingFunction.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
  $script:arrowShift.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $slideX)

  $slideY = New-Object System.Windows.Media.Animation.DoubleAnimation
  $slideY.From = -30
  $slideY.To = 0
  $slideY.Duration = [TimeSpan]::FromMilliseconds(240)
  $slideY.EasingFunction = New-Object System.Windows.Media.Animation.QuadraticEase
  $slideY.EasingFunction.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
  $script:arrowShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slideY)

  $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
  $fade.From = 0
  $fade.To = 1
  $fade.Duration = [TimeSpan]::FromMilliseconds(160)
  $script:arrow.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

  # Ring pulse.
  $pulseX = New-Object System.Windows.Media.Animation.DoubleAnimation
  $pulseX.From = 1
  $pulseX.To = 1.16
  $pulseX.Duration = [TimeSpan]::FromMilliseconds(820)
  $pulseX.AutoReverse = $true
  $pulseX.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
  $script:ringScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $pulseX)

  $pulseY = New-Object System.Windows.Media.Animation.DoubleAnimation
  $pulseY.From = 1
  $pulseY.To = 1.16
  $pulseY.Duration = [TimeSpan]::FromMilliseconds(820)
  $pulseY.AutoReverse = $true
  $pulseY.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
  $script:ringScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $pulseY)

  # Label next to the arrow.
  if ($label -ne '') {
    $script:labelText.Text = $label
    $script:labelBorder.Visibility = [System.Windows.Visibility]::Visible
    $labelLeft = $dipX + 26
    $labelTop = $dipY + 30
    if ($labelLeft + 180 -gt $canvasWidth) { $labelLeft = $dipX - 190 }
    if ($labelTop + 36 -gt $canvasHeight) { $labelTop = $dipY - 46 }
    if ($labelLeft -lt 4) { $labelLeft = 4 }
    if ($labelTop -lt 4) { $labelTop = 4 }
    [System.Windows.Controls.Canvas]::SetLeft($script:labelBorder, $labelLeft)
    [System.Windows.Controls.Canvas]::SetTop($script:labelBorder, $labelTop)
  } else {
    $script:labelBorder.Visibility = [System.Windows.Visibility]::Collapsed
  }

  $script:pointer = @{ visible = $true; x = [int][Math]::Round($x); y = [int][Math]::Round($y); label = $label }
}

# --------------------------------------------------------------------- card

function Position-Card {
  if ($null -eq $script:card) { return }
  $window = $script:card.window
  $area = [System.Windows.SystemParameters]::WorkArea
  $width = $window.ActualWidth
  if ($width -le 0) { $width = 392 }
  $window.Left = $area.Right - $width - 16
  $window.Top = $area.Top + 16
}

function New-GuideButton([string]$text, [bool]$primary) {
  $button = New-Object System.Windows.Controls.Button
  $button.Content = $text
  $button.Padding = New-Object System.Windows.Thickness 16, 8, 16, 8
  $button.Margin = New-Object System.Windows.Thickness 8, 0, 0, 0
  $button.BorderThickness = New-Object System.Windows.Thickness 0
  $button.FontSize = 13
  $button.Cursor = [System.Windows.Input.Cursors]::Hand
  $button.Foreground = ConvertTo-Brush '#FFFFFFFF'
  if ($primary) {
    $button.Background = ConvertTo-Brush '#FF4C6EF5'
  } else {
    $button.Background = ConvertTo-Brush '#FF3A3A48'
  }
  return $button
}

function Initialize-GuideCard {
  if ($null -ne $script:card) { return }

  $window = New-Object System.Windows.Window
  $window.WindowStyle = [System.Windows.WindowStyle]::None
  $window.AllowsTransparency = $true
  $window.Background = [System.Windows.Media.Brushes]::Transparent
  $window.Topmost = $true
  $window.ShowInTaskbar = $false
  $window.ShowActivated = $false
  $window.ResizeMode = [System.Windows.ResizeMode]::NoResize
  $window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
  $window.Width = 392
  $window.SizeToContent = [System.Windows.SizeToContent]::Height
  $window.FontFamily = New-Object System.Windows.Media.FontFamily 'Microsoft YaHei UI'

  $border = New-Object System.Windows.Controls.Border
  $border.CornerRadius = New-Object System.Windows.CornerRadius 16
  $border.Background = ConvertTo-Brush '#F21E1E24'
  $border.BorderThickness = New-Object System.Windows.Thickness 1
  $border.BorderBrush = ConvertTo-Brush '#884C6EF5'
  $border.Padding = New-Object System.Windows.Thickness 18, 14, 16, 14

  $stack = New-Object System.Windows.Controls.StackPanel

  $header = New-Object System.Windows.Controls.DockPanel
  $brand = New-Object System.Windows.Controls.TextBlock
  $brand.Text = '协作引导'
  $brand.FontSize = 12
  $brand.FontWeight = [System.Windows.FontWeights]::SemiBold
  $brand.Foreground = ConvertTo-Brush '#FF7C93FF'
  $null = $header.Children.Add($brand)

  $stepLabel = New-Object System.Windows.Controls.TextBlock
  $stepLabel.Text = ''
  $stepLabel.FontSize = 12
  $stepLabel.Foreground = ConvertTo-Brush '#FF9A9AA8'
  [System.Windows.Controls.DockPanel]::SetDock($stepLabel, [System.Windows.Controls.Dock]::Right)
  $null = $header.Children.Add($stepLabel)
  $null = $stack.Children.Add($header)

  $titleBlock = New-Object System.Windows.Controls.TextBlock
  $titleBlock.FontSize = 15
  $titleBlock.FontWeight = [System.Windows.FontWeights]::SemiBold
  $titleBlock.Foreground = ConvertTo-Brush '#FFF2F2F7'
  $titleBlock.TextWrapping = [System.Windows.TextWrapping]::Wrap
  $titleBlock.Margin = New-Object System.Windows.Thickness 0, 6, 0, 0
  $null = $stack.Children.Add($titleBlock)

  $textBlock = New-Object System.Windows.Controls.TextBlock
  $textBlock.FontSize = 13
  $textBlock.Foreground = ConvertTo-Brush '#FFD3D3DF'
  $textBlock.TextWrapping = [System.Windows.TextWrapping]::Wrap
  $textBlock.MaxHeight = 300
  $textBlock.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
  $textBlock.Margin = New-Object System.Windows.Thickness 0, 8, 0, 0
  $null = $stack.Children.Add($textBlock)

  $hint = New-Object System.Windows.Controls.TextBlock
  $hint.Text = '红圈标出的位置就是目标'
  $hint.FontSize = 11.5
  $hint.Foreground = ConvertTo-Brush '#FF8C8CA0'
  $hint.Margin = New-Object System.Windows.Thickness 0, 8, 0, 0
  $hint.Visibility = [System.Windows.Visibility]::Collapsed
  $null = $stack.Children.Add($hint)

  $footer = New-Object System.Windows.Controls.DockPanel
  $footer.Margin = New-Object System.Windows.Thickness 0, 12, 0, 0

  $countdown = New-Object System.Windows.Controls.TextBlock
  $countdown.FontSize = 11.5
  $countdown.Foreground = ConvertTo-Brush '#FF8C8CA0'
  $countdown.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $null = $footer.Children.Add($countdown)

  $buttonBar = New-Object System.Windows.Controls.StackPanel
  $buttonBar.Orientation = [System.Windows.Controls.Orientation]::Horizontal
  [System.Windows.Controls.DockPanel]::SetDock($buttonBar, [System.Windows.Controls.Dock]::Right)
  $null = $footer.Children.Add($buttonBar)

  $skipButton = New-GuideButton '做不了' $false
  $doneButton = New-GuideButton '我做好了' $true
  $null = $buttonBar.Children.Add($skipButton)
  $null = $buttonBar.Children.Add($doneButton)
  $null = $stack.Children.Add($footer)

  $border.Child = $stack
  $window.Content = $border

  $doneButton.Add_Click({
    if (-not $script:guide.active) { return }
    Send-Event 'guide-click' @{
      requestId = $script:guide.requestId
      step = $script:guide.index + 1
      action = 'done'
      at = [int]((Get-Date) - $script:guide.startedAt).TotalMilliseconds
    }
    if ($script:guide.index -lt ($script:guide.steps.Count - 1)) {
      $script:guide.index = $script:guide.index + 1
      Render-GuideStep
      Send-Event 'guide-step' @{
        requestId = $script:guide.requestId
        step = $script:guide.index + 1
        total = $script:guide.steps.Count
      }
    } else {
      Finish-Guide 'done'
    }
  })

  $skipButton.Add_Click({
    if ($script:guide.active) {
      Send-Event 'guide-click' @{
        requestId = $script:guide.requestId
        step = $script:guide.index + 1
        action = 'skip'
        at = [int]((Get-Date) - $script:guide.startedAt).TotalMilliseconds
      }
      Finish-Guide 'skipped'
    }
  })

  $window.Add_SizeChanged({
    param($sender, $eventArgs)
    Position-Card
  })

  $window.Show()
  [void](Set-NoActivateStyle $window)
  $script:card = @{
    window = $window
    stepLabel = $stepLabel
    titleBlock = $titleBlock
    textBlock = $textBlock
    hint = $hint
    countdown = $countdown
    doneButton = $doneButton
    skipButton = $skipButton
  }
  $window.UpdateLayout()
  Position-Card

  $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
  $fade.From = 0
  $fade.To = 1
  $fade.Duration = [TimeSpan]::FromMilliseconds(160)
  $window.BeginAnimation([System.Windows.Window]::OpacityProperty, $fade)
}

function Close-GuideCard {
  $card = $script:card
  $script:card = $null
  if ($null -ne $card) {
    try { $card.window.Close() } catch { }
  }
}

function Update-Countdown {
  if ($null -eq $script:card -or -not $script:guide.active) { return }
  $remaining = [int][Math]::Max(0, ($script:guide.deadline - (Get-Date)).TotalSeconds)
  $minutes = [int][Math]::Floor($remaining / 60)
  $seconds = $remaining % 60
  $script:card.countdown.Text = ('剩余 {0}:{1:00}' -f $minutes, $seconds)
}

function Render-GuideStep {
  if ($null -eq $script:card) { return }
  $guide = $script:guide
  $step = $guide.steps[$guide.index]
  $total = $guide.steps.Count
  $script:card.stepLabel.Text = "第 $($guide.index + 1)/$total 步"
  $script:card.titleBlock.Text = $guide.title
  $script:card.textBlock.Text = [string]$step.text

  $hasTarget = ($null -ne $step.x -and $null -ne $step.y)
  if ($hasTarget) {
    $script:card.hint.Visibility = [System.Windows.Visibility]::Visible
    Show-PointerAt ([double]$step.x) ([double]$step.y) ([string]$step.label) ([int]$guide.radius)
  } else {
    $script:card.hint.Visibility = [System.Windows.Visibility]::Collapsed
    Hide-Pointer
  }
  Update-Countdown
  Position-Card
}

function Start-Guide($id, $requestArgs) {
  if ($script:guide.active) { Finish-Guide 'cancelled' }

  $steps = @($requestArgs.steps)
  if ($steps.Count -eq 0) { throw 'steps is empty' }

  $timeoutMs = 0
  if ($null -ne $requestArgs.timeoutMs) { $timeoutMs = [int]$requestArgs.timeoutMs }
  if ($timeoutMs -le 0) { $timeoutMs = [int]$script:config.timeoutMs }
  $radius = 0
  if ($null -ne $requestArgs.radius) { $radius = [int]$requestArgs.radius }
  if ($radius -le 0) { $radius = [int]$script:config.radius }

  $script:guide = @{
    active = $true
    requestId = $id
    steps = $steps
    index = 0
    title = [string]$requestArgs.title
    timeoutMs = $timeoutMs
    startedAt = Get-Date
    deadline = (Get-Date).AddMilliseconds($timeoutMs)
    radius = $radius
  }

  Initialize-GuideCard
  Render-GuideStep
  if ($null -ne $script:timer -and -not $script:timer.IsEnabled) { $script:timer.Start() }

  Send-Reply $id $true @{ shown = $true; steps = $steps.Count; timeoutMs = $timeoutMs }
  Send-Event 'guide-shown' @{ requestId = $id; steps = $steps.Count; title = $script:guide.title }
}

function Finish-Guide([string]$status) {
  if (-not $script:guide.active) { return }
  $guide = $script:guide
  $guide.active = $false
  $elapsed = [int]((Get-Date) - $guide.startedAt).TotalMilliseconds
  $payload = @{
    requestId = $guide.requestId
    status = $status
    step = $guide.index + 1
    total = $guide.steps.Count
    elapsedMs = $elapsed
  }
  if ($status -eq 'done') { $payload.step = $guide.steps.Count }

  Close-GuideCard
  Hide-Pointer
  if ($null -ne $script:timer) { $script:timer.Stop() }
  Send-Event ("guide-" + $status) $payload

  $script:guide = @{
    active = $false
    requestId = $null
    steps = @()
    index = 0
    title = ''
    timeoutMs = 0
    startedAt = $null
    deadline = $null
    radius = [int]$script:config.radius
  }
}

# ---------------------------------------------------------------- commands

function Handle-Command($message) {
  $cmd = [string]$message.cmd
  $id = $message.id
  $requestArgs = $message.args

  switch ($cmd) {
    'config' {
      if ($null -ne $requestArgs.timeoutMs) {
        $value = [int]$requestArgs.timeoutMs
        if ($value -gt 0) { $script:config.timeoutMs = $value }
      }
      if ($null -ne $requestArgs.radius) {
        $value = [int]$requestArgs.radius
        if ($value -gt 0) { $script:config.radius = $value }
      }
      Send-Reply $id $true @{ config = $script:config }
    }
    'point' {
      $x = 0.0
      $y = 0.0
      $resolved = $false
      if ($null -ne $requestArgs.x -and $null -ne $requestArgs.y) {
        $x = [double]$requestArgs.x
        $y = [double]$requestArgs.y
        $resolved = $true
      } elseif ($null -ne $requestArgs.nx -and $null -ne $requestArgs.ny) {
        $metrics = Get-ScreenMetrics
        $x = [double]$requestArgs.nx * $metrics.primaryWidth
        $y = [double]$requestArgs.ny * $metrics.primaryHeight
        $resolved = $true
      }
      if (-not $resolved) { throw 'point needs x+y or nx+ny' }
      $radius = 0
      if ($null -ne $requestArgs.radius) { $radius = [int]$requestArgs.radius }
      Show-PointerAt $x $y ([string]$requestArgs.label) $radius
      if ($radius -le 0) { $radius = [int]$script:config.radius }
      Send-Reply $id $true @{
        shown = $true
        x = [int][Math]::Round($x)
        y = [int][Math]::Round($y)
        radius = $radius
        dpi = $script:dpi
        scale = $script:scale
        screen = $script:overlayRect
      }
    }
    'guide' {
      Start-Guide $id $requestArgs
    }
    'status' {
      $guide = $script:guide
      $remainingMs = 0
      if ($guide.active) {
        $remainingMs = [int][Math]::Max(0, ($guide.deadline - (Get-Date)).TotalMilliseconds)
      }
      $guideInfo = @{
        active = [bool]$guide.active
        step = $(if ($guide.active) { $guide.index + 1 } else { 0 })
        total = $guide.steps.Count
        title = [string]$guide.title
        remainingMs = $remainingMs
      }
      Send-Reply $id $true @{
        pid = $PID
        dpi = $script:dpi
        scale = $script:scale
        screen = (Get-ScreenMetrics)
        overlayVisible = ($null -ne $script:overlay -and $script:overlay.IsVisible)
        pointer = @{ visible = $script:pointer.visible; x = $script:pointer.x; y = $script:pointer.y; label = $script:pointer.label }
        guide = $guideInfo
        config = $script:config
      }
    }
    'clear' {
      $hadGuide = $script:guide.active
      if ($hadGuide) { Finish-Guide 'cancelled' }
      Hide-Pointer
      Send-Reply $id $true @{ cleared = $true; guideWasActive = $hadGuide }
    }
    'cancel' {
      $hadGuide = $script:guide.active
      if ($hadGuide) { Finish-Guide 'cancelled' }
      Hide-Pointer
      Send-Reply $id $true @{ cancelled = $true; guideWasActive = $hadGuide }
    }
    'ping' {
      Send-Reply $id $true @{ pong = $true }
    }
    'quit' {
      Send-Reply $id $true @{ bye = $true }
      $script:quit = $true
    }
    default {
      Send-Reply $id $false "unknown command: $cmd"
    }
  }
}

# ---------------------------------------------------------------- main loop

$systemDpi = [CoopGuideNative]::GetDpiForSystem()
if ($systemDpi -le 0) { $systemDpi = 96 }
$script:dpi = [int]$systemDpi
$script:scale = [double]$systemDpi / 96.0

$script:timer = New-Object System.Windows.Threading.DispatcherTimer
$script:timer.Interval = [TimeSpan]::FromMilliseconds(500)
$script:timer.Add_Tick({
  try {
    if ($script:guide.active) {
      Update-Countdown
      if ((Get-Date) -ge $script:guide.deadline) { Finish-Guide 'timeout' }
    } else {
      $script:timer.Stop()
    }
  } catch {
    Send-Event 'error' @{ message = [string]$_.Exception.Message }
  }
})

Send-Event 'ready' @{
  pid = $PID
  dpi = $script:dpi
  screen = (Get-ScreenMetrics)
}

$buffer = New-Object byte[] 65536
$pending = New-Object System.Text.StringBuilder
$read = $null

while (-not $script:quit) {
  if ($null -eq $read) {
    try {
      $read = $script:in.BeginRead($buffer, 0, $buffer.Length, $null, $null)
    } catch {
      break
    }
  }

  if ($read.IsCompleted) {
    $count = 0
    try {
      $count = $script:in.EndRead($read)
    } catch {
      $count = 0
    }
    $read = $null
    if ($count -le 0) { break }
    $null = $pending.Append([System.Text.Encoding]::UTF8.GetString($buffer, 0, $count))
    while ($true) {
      $text = $pending.ToString()
      $index = $text.IndexOf("`n")
      if ($index -lt 0) { break }
      $line = $text.Substring(0, $index).Trim()
      $null = $pending.Remove(0, $index + 1)
      if ($line -eq '') { continue }
      $message = $null
      try {
        $message = $line | ConvertFrom-Json
        Handle-Command $message
      } catch {
        $errorId = $null
        try { $errorId = $message.id } catch { }
        if ($null -ne $errorId) {
          Send-Reply $errorId $false ([string]$_.Exception.Message)
        } else {
          Send-Event 'error' @{ message = [string]$_.Exception.Message }
        }
      }
      if ($script:quit) { break }
    }
  }

  Pump-Messages 15
}

Close-GuideCard
Hide-Overlay
$script:out.Flush()
exit 0
