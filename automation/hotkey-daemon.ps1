param(
  [Parameter(Mandatory = $true)]
  [string]$ConfigPath,

  [Parameter(Mandatory = $true)]
  [string]$ServerBaseUrl
)

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

Add-Type -ReferencedAssemblies @("System.dll", "System.Windows.Forms.dll") -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

public class HotKeyPressedEventArgs : EventArgs
{
    public int HotKeyId { get; private set; }

    public HotKeyPressedEventArgs(int hotKeyId)
    {
        HotKeyId = hotKeyId;
    }
}

public class HotkeyWindow : Form
{
    public const int WM_HOTKEY = 0x0312;

    [DllImport("user32.dll")]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll")]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern IntPtr GetAncestor(IntPtr hWnd, uint gaFlags);

    [DllImport("user32.dll", CharSet = CharSet.Auto)]
    public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    public event EventHandler<HotKeyPressedEventArgs> HotKeyPressed;

    protected override void SetVisibleCore(bool value)
    {
        base.SetVisibleCore(false);
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_HOTKEY && HotKeyPressed != null)
        {
            HotKeyPressed(this, new HotKeyPressedEventArgs(m.WParam.ToInt32()));
        }

        base.WndProc(ref m);
    }
}
"@

function Get-WindowClassName {
  param(
    [IntPtr]$Handle
  )

  if ($Handle -eq [IntPtr]::Zero) {
    return ""
  }

  $builder = New-Object System.Text.StringBuilder 256
  [void][HotkeyWindow]::GetClassName($Handle, $builder, $builder.Capacity)
  return $builder.ToString()
}

function Get-ActiveWindowInfo {
  $foregroundWindow = [HotkeyWindow]::GetForegroundWindow()
  if ($foregroundWindow -eq [IntPtr]::Zero) {
    return $null
  }

  $rootWindow = [HotkeyWindow]::GetAncestor($foregroundWindow, 2)
  $rootOwnerWindow = [HotkeyWindow]::GetAncestor($foregroundWindow, 3)
  $candidateHandles = @()

  foreach ($handle in @($foregroundWindow, $rootWindow, $rootOwnerWindow)) {
    if ($handle -eq [IntPtr]::Zero) {
      continue
    }

    $numericHandle = [int64]$handle
    if ($candidateHandles -notcontains $numericHandle) {
      $candidateHandles += $numericHandle
    }
  }

  return [pscustomobject]@{
    ForegroundHandle = $foregroundWindow
    RootHandle = $rootWindow
    RootOwnerHandle = $rootOwnerWindow
    ForegroundClass = Get-WindowClassName -Handle $foregroundWindow
    RootClass = Get-WindowClassName -Handle $rootWindow
    CandidateHandles = $candidateHandles
  }
}

function Resolve-FolderPathCandidate {
  param(
    [string]$Value
  )

  if ([string]::IsNullOrWhiteSpace($Value)) {
    return $null
  }

  $candidate = $Value.Trim().Trim('"').Trim()
  if ([string]::IsNullOrWhiteSpace($candidate)) {
    return $null
  }

  if ($candidate -match '^(?i:file:///)' ) {
    try {
      $fileUri = [Uri]$candidate
      if ($fileUri.IsFile) {
        $candidate = $fileUri.LocalPath
      }
    }
    catch {
      return $null
    }
  }

  try {
    if (Test-Path -LiteralPath $candidate) {
      $item = Get-Item -LiteralPath $candidate -Force
      if ($item.PSIsContainer) {
        return $item.FullName
      }

      if ($null -ne $item.Directory -and (Test-Path -LiteralPath $item.Directory.FullName -PathType Container)) {
        return $item.Directory.FullName
      }
    }
  }
  catch {
    # Keep going. Common file dialogs sometimes expose breadcrumbs that are not valid
    # filesystem paths until we translate them below.
  }

  if ([System.IO.Path]::IsPathRooted($candidate)) {
    $parentPath = Split-Path -Path $candidate -Parent
    if (-not [string]::IsNullOrWhiteSpace($parentPath) -and (Test-Path -LiteralPath $parentPath -PathType Container)) {
      return (Resolve-Path -LiteralPath $parentPath).Path
    }
  }

  return Convert-BreadcrumbToFolderPath -Breadcrumb $candidate
}

function Convert-BreadcrumbToFolderPath {
  param(
    [string]$Breadcrumb
  )

  if ([string]::IsNullOrWhiteSpace($Breadcrumb) -or $Breadcrumb -notmatch '>') {
    return $null
  }

  $segments = @(
    $Breadcrumb -split '\s*>\s*' |
      ForEach-Object { $_.Trim() } |
      Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
  )

  if ($segments.Count -eq 0) {
    return $null
  }

  $driveRoot = $null
  $driveIndex = -1

  for ($index = 0; $index -lt $segments.Count; $index += 1) {
    if ($segments[$index] -match '\(([A-Za-z]:)\)$') {
      $driveRoot = $matches[1] + "\"
      $driveIndex = $index
      break
    }

    if ($segments[$index] -match '^([A-Za-z]):\\?$') {
      $driveRoot = $matches[1] + "\"
      $driveIndex = $index
      break
    }
  }

  if ([string]::IsNullOrWhiteSpace($driveRoot)) {
    return $null
  }

  $path = $driveRoot.TrimEnd("\")

  for ($index = $driveIndex + 1; $index -lt $segments.Count; $index += 1) {
    $segment = $segments[$index]
    if ($segment -match '[<>:"/\\|?*]') {
      return $null
    }

    $path = Join-Path -Path $path -ChildPath $segment
  }

  if (Test-Path -LiteralPath $path -PathType Container) {
    return (Resolve-Path -LiteralPath $path).Path
  }

  return $null
}

function Get-ActiveShellFolderPath {
  param(
    $WindowInfo
  )

  if ($null -eq $WindowInfo) {
    return $null
  }

  $shellApplication = New-Object -ComObject Shell.Application

  foreach ($window in $shellApplication.Windows()) {
    try {
      $windowHandleCandidates = @([int64]$window.HWND)

      foreach ($ancestorMode in @(2, 3)) {
        $ancestorHandle = [HotkeyWindow]::GetAncestor([IntPtr]$window.HWND, [uint32]$ancestorMode)
        if ($ancestorHandle -ne [IntPtr]::Zero) {
          $numericAncestorHandle = [int64]$ancestorHandle
          if ($windowHandleCandidates -notcontains $numericAncestorHandle) {
            $windowHandleCandidates += $numericAncestorHandle
          }
        }
      }

      if (($windowHandleCandidates | Where-Object { $WindowInfo.CandidateHandles -contains $_ }).Count -eq 0) {
        continue
      }

      $folder = $window.Document.Folder
      if ($null -ne $folder -and $null -ne $folder.Self) {
        return [string]$folder.Self.Path
      }
    }
    catch {
      continue
    }
  }

  return $null
}

function Get-AutomationTextCandidates {
  param(
    [System.Windows.Automation.AutomationElement]$Element
  )

  $candidates = @()

  foreach ($value in @(
    $Element.Current.Name,
    $Element.Current.HelpText,
    $Element.Current.ItemStatus,
    $Element.Current.AutomationId
  )) {
    if (-not [string]::IsNullOrWhiteSpace($value) -and $candidates -notcontains $value) {
      $candidates += $value
    }
  }

  $valuePattern = $null
  if ($Element.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$valuePattern)) {
    $patternValue = $valuePattern.Current.Value
    if (-not [string]::IsNullOrWhiteSpace($patternValue) -and $candidates -notcontains $patternValue) {
      $candidates += $patternValue
    }
  }

  $legacyPattern = $null
  if ($Element.TryGetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern, [ref]$legacyPattern)) {
    foreach ($value in @($legacyPattern.Current.Name, $legacyPattern.Current.Value)) {
      if (-not [string]::IsNullOrWhiteSpace($value) -and $candidates -notcontains $value) {
        $candidates += $value
      }
    }
  }

  return $candidates
}

function Get-FolderPathFromAutomation {
  param(
    $WindowInfo
  )

  if ($null -eq $WindowInfo) {
    return $null
  }

  $rootHandle = $WindowInfo.RootHandle
  if ($rootHandle -eq [IntPtr]::Zero) {
    $rootHandle = $WindowInfo.ForegroundHandle
  }

  if ($rootHandle -eq [IntPtr]::Zero) {
    return $null
  }

  try {
    $rootElement = [System.Windows.Automation.AutomationElement]::FromHandle($rootHandle)
  }
  catch {
    return $null
  }

  if ($null -eq $rootElement) {
    return $null
  }

  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  $queue = [System.Collections.Queue]::new()
  $queue.Enqueue($rootElement)
  $visited = 0

  while ($queue.Count -gt 0 -and $visited -lt 500) {
    $visited += 1
    $element = $queue.Dequeue()

    try {
      foreach ($candidate in Get-AutomationTextCandidates -Element $element) {
        $resolvedPath = Resolve-FolderPathCandidate -Value $candidate
        if (-not [string]::IsNullOrWhiteSpace($resolvedPath)) {
          return $resolvedPath
        }
      }

      $child = $walker.GetFirstChild($element)
      while ($null -ne $child) {
        $queue.Enqueue($child)
        $child = $walker.GetNextSibling($child)
      }
    }
    catch {
      continue
    }
  }

  return $null
}

function Get-FolderPathFromDialogShortcut {
  param(
    $WindowInfo,
    [string]$ClipboardText
  )

  if ($null -eq $WindowInfo -or [string]::IsNullOrWhiteSpace($ClipboardText)) {
    return $null
  }

  $dialogClasses = @("#32770")
  if ($dialogClasses -notcontains $WindowInfo.ForegroundClass -and $dialogClasses -notcontains $WindowInfo.RootClass) {
    return $null
  }

  $candidate = $null

  try {
    Start-Sleep -Milliseconds 150
    [System.Windows.Forms.SendKeys]::SendWait("%d")
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait("^c")
    Start-Sleep -Milliseconds 160
    $candidate = Get-ClipboardTextSafely
    [System.Windows.Forms.SendKeys]::SendWait("{ESC}")
  }
  catch {
    $candidate = $null
  }
  finally {
    Set-ClipboardTextSafely -Text $ClipboardText -Quiet | Out-Null
  }

  return Resolve-FolderPathCandidate -Value $candidate
}

function Get-ClipboardTextSafely {
  for ($attempt = 1; $attempt -le 5; $attempt++) {
    try {
      if ([System.Windows.Forms.Clipboard]::ContainsText()) {
        return [System.Windows.Forms.Clipboard]::GetText()
      }

      return $null
    }
    catch {
      if ($attempt -eq 5) {
        Write-ListenerMessage -Type "warning" -Message "Clipboard is temporarily unavailable. Try again in a moment."
        return $null
      }

      Start-Sleep -Milliseconds 100
    }
  }

  return $null
}

function Set-ClipboardTextSafely {
  param(
    [AllowNull()][string]$Text,
    [switch]$Quiet
  )

  $value = $Text
  if ($null -eq $value) {
    $value = ""
  }

  for ($attempt = 1; $attempt -le 5; $attempt++) {
    try {
      [System.Windows.Forms.Clipboard]::SetText($value)
      return $true
    }
    catch {
      if ($attempt -eq 5) {
        if (-not $Quiet) {
          Write-ListenerMessage -Type "warning" -Message "Clipboard is temporarily unavailable. Try again in a moment."
        }

        return $false
      }

      Start-Sleep -Milliseconds 100
    }
  }

  return $false
}

function Get-TargetFolderPath {
  param(
    [string]$ClipboardText
  )

  $windowInfo = Get-ActiveWindowInfo
  if ($null -eq $windowInfo) {
    return $null
  }

  foreach ($resolver in @(
    { param($info, $text) Get-ActiveShellFolderPath -WindowInfo $info },
    { param($info, $text) Get-FolderPathFromAutomation -WindowInfo $info },
    { param($info, $text) Get-FolderPathFromDialogShortcut -WindowInfo $info -ClipboardText $text }
  )) {
    $folderPath = & $resolver $windowInfo $ClipboardText
    if (-not [string]::IsNullOrWhiteSpace($folderPath)) {
      return $folderPath
    }
  }

  return $null
}

function Test-IsFileDialog {
  param(
    $WindowInfo
  )

  if ($null -eq $WindowInfo) {
    return $false
  }

  $dialogClasses = @("#32770")
  return $dialogClasses -contains $WindowInfo.ForegroundClass -or $dialogClasses -contains $WindowInfo.RootClass
}

function Refresh-ActiveDialogView {
  $windowInfo = Get-ActiveWindowInfo
  if (-not (Test-IsFileDialog -WindowInfo $windowInfo)) {
    return
  }

  try {
    Start-Sleep -Milliseconds 80
    [System.Windows.Forms.SendKeys]::SendWait("{F5}")
  }
  catch {
  }
}

function Submit-FileDialogUpload {
  param(
    [string]$FilePath,
    [string]$ClipboardText
  )

  $windowInfo = Get-ActiveWindowInfo
  if (-not (Test-IsFileDialog -WindowInfo $windowInfo)) {
    throw "Upload hotkey only works while a Windows file dialog is focused."
  }

  if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) {
    throw "Saved PDF was not found at $FilePath."
  }

  try {
    if (-not (Set-ClipboardTextSafely -Text $FilePath)) {
      throw "Clipboard is temporarily unavailable. Try again in a moment."
    }

    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait("%n")
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait("^a")
    Start-Sleep -Milliseconds 80
    [System.Windows.Forms.SendKeys]::SendWait("^v")
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
  }
  finally {
    Set-ClipboardTextSafely -Text $ClipboardText -Quiet | Out-Null
  }
}

function Initialize-NotificationIcon {
  if ($null -ne $script:notifyIcon) {
    return
  }

  $script:notifyIcon = New-Object System.Windows.Forms.NotifyIcon
  $script:notifyIcon.Icon = [System.Drawing.SystemIcons]::Application
  $script:notifyIcon.Text = "Clipboard HTML PDF Automator"
  $script:notifyIcon.Visible = $true
}

function Get-NotificationTitle {
  param(
    [string]$Type
  )

  switch ($Type) {
    "ready" { return "Automation Ready" }
    "pressed" { return "Hotkey Pressed" }
    "saved" { return "PDF Saved" }
    "uploaded" { return "PDF Uploaded" }
    "warning" { return "Automation Warning" }
    "error" { return "Automation Error" }
    default { return "Automation Update" }
  }
}

function Get-NotificationIcon {
  param(
    [string]$Type
  )

  switch ($Type) {
    "warning" { return [System.Windows.Forms.ToolTipIcon]::Warning }
    "error" { return [System.Windows.Forms.ToolTipIcon]::Error }
    default { return [System.Windows.Forms.ToolTipIcon]::Info }
  }
}

function Show-ListenerNotification {
  param(
    [string]$Type,
    [string]$Message
  )

  try {
    Initialize-NotificationIcon

    if ($null -eq $script:notifyIcon) {
      return
    }

    $notificationText = if ([string]::IsNullOrWhiteSpace($Message)) {
      ""
    }
    elseif ($Message.Length -gt 240) {
      $Message.Substring(0, 237) + "..."
    }
    else {
      $Message
    }

    $script:notifyIcon.BalloonTipTitle = Get-NotificationTitle -Type $Type
    $script:notifyIcon.BalloonTipText = $notificationText
    $script:notifyIcon.BalloonTipIcon = Get-NotificationIcon -Type $Type
    $script:notifyIcon.ShowBalloonTip(4000)
  }
  catch {
  }
}

function Write-ListenerMessage {
  param(
    [string]$Type,
    [string]$Message
  )

  [Console]::Out.WriteLine("$Type|$Message")
  [Console]::Out.Flush()

  if ($Type -eq "pressed") {
    $script:pendingHotkeyAlert = $Message
    return
  }

  $notificationMessage = $Message

  if (-not [string]::IsNullOrWhiteSpace($script:pendingHotkeyAlert)) {
    if ($Type -eq "saved") {
      $notificationMessage = "Hotkey: $script:pendingHotkeyAlert`nSaved PDF: $Message"
    }
    elseif ($Type -eq "uploaded") {
      $notificationMessage = "Hotkey: $script:pendingHotkeyAlert`nUploaded PDF: $Message"
    }
    elseif ($Type -eq "warning" -or $Type -eq "error") {
      $notificationMessage = "Hotkey: $script:pendingHotkeyAlert`n$Message"
    }

    $script:pendingHotkeyAlert = $null
  }

  Show-ListenerNotification -Type $Type -Message $notificationMessage
}

function Get-ConfiguredBindings {
  param(
    $Config
  )

  $bindings = @()

  if ($null -ne $Config.bindings) {
    foreach ($binding in @($Config.bindings)) {
      if ($null -eq $binding) {
        continue
      }

      $bindings += [pscustomobject]@{
        Hotkey = [string]$binding.hotkey
        HotkeyBinding = $binding.hotkeyBinding
        FilenameTemplate = [string]$binding.filenameTemplate
        Mode = "save"
      }
    }
  }

  if ($null -ne $Config.directBindings) {
    foreach ($binding in @($Config.directBindings)) {
      if ($null -eq $binding) {
        continue
      }

      $bindings += [pscustomobject]@{
        Hotkey = [string]$binding.hotkey
        HotkeyBinding = $binding.hotkeyBinding
        FilenameTemplate = [string]$binding.filenameTemplate
        SavePath = [string]$binding.savePath
        OpenAfterSave = [bool]$binding.openAfterSave
        Mode = "direct"
      }
    }
  }

  if ($null -ne $Config.uploadBindings) {
    foreach ($binding in @($Config.uploadBindings)) {
      if ($null -eq $binding) {
        continue
      }

      $bindings += [pscustomobject]@{
        Hotkey = [string]$binding.hotkey
        HotkeyBinding = $binding.hotkeyBinding
        FilenameTemplate = [string]$binding.filenameTemplate
        Mode = "upload"
      }
    }
  }
  elseif ($null -ne $Config.hotkeyBinding) {
    $bindings += [pscustomobject]@{
      Hotkey = [string]$Config.hotkey
      HotkeyBinding = $Config.hotkeyBinding
      FilenameTemplate = [string]$Config.filenameTemplate
      Mode = "save"
    }
  }

  if ($bindings.Count -eq 0) {
    throw "At least one hotkey binding is required in the automation config."
  }

  foreach ($binding in $bindings) {
    if ([string]::IsNullOrWhiteSpace($binding.Hotkey)) {
      throw "Every hotkey pair must include a hotkey."
    }

    if ($null -eq $binding.HotkeyBinding) {
      throw "Hotkey binding metadata is missing for $($binding.Hotkey)."
    }

    if ([string]::IsNullOrWhiteSpace($binding.FilenameTemplate)) {
      throw "Every hotkey pair must include a filename template."
    }

    if ($binding.Mode -eq "direct" -and [string]::IsNullOrWhiteSpace($binding.SavePath)) {
      throw "Every direct-save hotkey must include a save path."
    }
  }

  return $bindings
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$bindings = Get-ConfiguredBindings -Config $config
$window = New-Object HotkeyWindow
$null = $window.CreateControl()
$script:hotkeyBindingMap = @{}
$script:registeredHotkeyIds = @()
$script:isBusy = $false
$script:notifyIcon = $null
$script:pendingHotkeyAlert = $null
Initialize-NotificationIcon

for ($index = 0; $index -lt $bindings.Count; $index += 1) {
  $hotkeyId = $index + 1
  $binding = $bindings[$index]
  $registered = [HotkeyWindow]::RegisterHotKey(
    $window.Handle,
    $hotkeyId,
    [uint32]$binding.HotkeyBinding.modifiers,
    [uint32]$binding.HotkeyBinding.virtualKey
  )

  if (-not $registered) {
    foreach ($registeredHotkeyId in $script:registeredHotkeyIds) {
      [HotkeyWindow]::UnregisterHotKey($window.Handle, $registeredHotkeyId) | Out-Null
    }

    Show-ListenerNotification -Type "error" -Message "Unable to register hotkey $($binding.Hotkey). It may already be in use."
    throw "Unable to register hotkey $($binding.Hotkey). It may already be in use."
  }

  $script:hotkeyBindingMap[$hotkeyId] = $binding
  $script:registeredHotkeyIds += $hotkeyId
}

$window.add_FormClosed({
  foreach ($registeredHotkeyId in $script:registeredHotkeyIds) {
    [HotkeyWindow]::UnregisterHotKey($window.Handle, $registeredHotkeyId) | Out-Null
  }

  if ($null -ne $script:notifyIcon) {
    $script:notifyIcon.Visible = $false
    $script:notifyIcon.Dispose()
    $script:notifyIcon = $null
  }
})

$window.add_HotKeyPressed({
  param($sender, $eventArgs)

  if ($script:isBusy) {
    return
  }

  $script:isBusy = $true

  try {
    $binding = $script:hotkeyBindingMap[[int]$eventArgs.HotKeyId]
    if ($null -eq $binding) {
      Write-ListenerMessage -Type "warning" -Message "Received an unknown hotkey event."
      return
    }

    Write-ListenerMessage -Type "pressed" -Message $binding.Hotkey

    if ($binding.Mode -eq "upload" -and -not (Test-IsFileDialog -WindowInfo (Get-ActiveWindowInfo))) {
      Write-ListenerMessage -Type "warning" -Message "Upload hotkey only works while a Windows file dialog is focused."
      return
    }

    $html = Get-ClipboardTextSafely
    if ([string]::IsNullOrWhiteSpace($html)) {
      Write-ListenerMessage -Type "warning" -Message "Clipboard does not contain raw HTML text."
      return
    }

    if ($binding.Mode -eq "direct") {
      $folderPath = [string]$binding.SavePath
    }
    else {
      $folderPath = Get-TargetFolderPath -ClipboardText $html
      if ([string]::IsNullOrWhiteSpace($folderPath)) {
        Write-ListenerMessage -Type "warning" -Message "Open a Windows Explorer folder or a Windows file dialog before pressing the hotkey."
        return
      }
    }

    $payload = @{
      html = $html
      folderPath = $folderPath
      filenameTemplate = $binding.FilenameTemplate
    } | ConvertTo-Json -Compress
    $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)

    $response = Invoke-RestMethod `
      -Uri ($ServerBaseUrl.TrimEnd("/") + "/api/automation/clipboard-export") `
      -Method Post `
      -ContentType "application/json; charset=utf-8" `
      -Body $payloadBytes

    if ($binding.Mode -eq "upload") {
      Refresh-ActiveDialogView

      try {
        Submit-FileDialogUpload -FilePath $response.path -ClipboardText $html
      }
      catch {
        throw "PDF was saved to $($response.path), but automatic upload failed: $($_.Exception.Message)"
      }

      Write-ListenerMessage -Type "uploaded" -Message $response.path
    }
    elseif ($binding.Mode -eq "direct") {
      if ($binding.OpenAfterSave) {
        try {
          Invoke-Item -LiteralPath $response.path
        }
        catch {
          Write-ListenerMessage -Type "warning" -Message "PDF was saved to $($response.path), but could not be opened: $($_.Exception.Message)"
          return
        }
      }

      Write-ListenerMessage -Type "saved" -Message $response.path
    }
    else {
      Refresh-ActiveDialogView
      Write-ListenerMessage -Type "saved" -Message $response.path
    }
  }
  catch {
    Write-ListenerMessage -Type "error" -Message $_.Exception.Message
  }
  finally {
    $script:isBusy = $false
  }
})

Write-ListenerMessage -Type "ready" -Message (($bindings | ForEach-Object { $_.Hotkey }) -join ", ")
[System.Windows.Forms.Application]::Run($window)
