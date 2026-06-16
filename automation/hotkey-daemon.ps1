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

$script:automationConfigDirectory = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($ConfigPath))
$script:automationLogPath = Join-Path -Path (Join-Path -Path $script:automationConfigDirectory -ChildPath "logs") -ChildPath "automation-warnings-errors.jsonl"
$script:clipboardLogPreviewLimit = 4096
$script:currentHotkeyContext = $null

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

function ConvertTo-DiagnosticPreview {
  param(
    [AllowNull()][string]$Value,
    [int]$Limit = $script:clipboardLogPreviewLimit
  )

  if ($null -eq $Value) {
    return $null
  }

  if ($Value.Length -le $Limit) {
    return $Value
  }

  return $Value.Substring(0, $Limit) + "...[truncated $($Value.Length - $Limit) chars]"
}

function Get-StringSha256 {
  param(
    [AllowNull()][string]$Value
  )

  if ($null -eq $Value) {
    return $null
  }

  $sha256 = [System.Security.Cryptography.SHA256]::Create()
  try {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
    return ([BitConverter]::ToString($sha256.ComputeHash($bytes))).Replace("-", "").ToLowerInvariant()
  }
  finally {
    $sha256.Dispose()
  }
}

function Get-ActiveWindowDiagnosticSnapshot {
  try {
    $windowInfo = Get-ActiveWindowInfo
    if ($null -eq $windowInfo) {
      return $null
    }

    return [ordered]@{
      foregroundClass = $windowInfo.ForegroundClass
      rootClass = $windowInfo.RootClass
      foregroundHandle = [int64]$windowInfo.ForegroundHandle
      rootHandle = [int64]$windowInfo.RootHandle
      rootOwnerHandle = [int64]$windowInfo.RootOwnerHandle
      candidateHandles = @($windowInfo.CandidateHandles)
    }
  }
  catch {
    return [ordered]@{
      readSucceeded = $false
      errorMessage = $_.Exception.Message
    }
  }
}

function Get-ClipboardDiagnosticSnapshot {
  $snapshot = [ordered]@{
    readSucceeded = $false
    errorMessage = $null
    formats = @()
  }

  try {
    $dataObject = [System.Windows.Forms.Clipboard]::GetDataObject()
    if ($null -eq $dataObject) {
      $snapshot.readSucceeded = $true
      $snapshot.isEmpty = $true
      return $snapshot
    }

    $formats = @($dataObject.GetFormats())
    $plainText = Get-ClipboardDataString -DataObject $dataObject -Format ([System.Windows.Forms.DataFormats]::UnicodeText)
    if ([string]::IsNullOrWhiteSpace($plainText)) {
      $plainText = Get-ClipboardDataString -DataObject $dataObject -Format ([System.Windows.Forms.DataFormats]::Text)
    }

    $htmlFormat = Get-ClipboardDataString -DataObject $dataObject -Format ([System.Windows.Forms.DataFormats]::Html)
    $htmlText = Convert-ClipboardHtmlFormatToHtmlText -HtmlFormat $htmlFormat
    $candidateHtml = if (-not [string]::IsNullOrWhiteSpace($plainText)) { $plainText } else { $htmlText }

    $snapshot.readSucceeded = $true
    $snapshot.formats = $formats
    $snapshot.hasPlainText = -not [string]::IsNullOrWhiteSpace($plainText)
    $snapshot.plainTextLength = if ($null -eq $plainText) { 0 } else { $plainText.Length }
    $snapshot.plainTextSha256 = Get-StringSha256 -Value $plainText
    $snapshot.plainTextPreview = ConvertTo-DiagnosticPreview -Value $plainText
    $snapshot.hasHtmlFormat = -not [string]::IsNullOrWhiteSpace($htmlFormat)
    $snapshot.htmlFormatLength = if ($null -eq $htmlFormat) { 0 } else { $htmlFormat.Length }
    $snapshot.htmlFragmentLength = if ($null -eq $htmlText) { 0 } else { $htmlText.Length }
    $snapshot.htmlFragmentSha256 = Get-StringSha256 -Value $htmlText
    $snapshot.htmlFragmentPreview = ConvertTo-DiagnosticPreview -Value $htmlText
    $snapshot.looksLikeHtml = Test-LooksLikeHtmlText -Text $candidateHtml
  }
  catch {
    $snapshot.errorMessage = $_.Exception.Message
  }

  return $snapshot
}

function Copy-DiagnosticProperties {
  param(
    $Source,
    [System.Collections.Specialized.OrderedDictionary]$Target
  )

  if ($null -eq $Source) {
    return
  }

  if ($Source -is [System.Collections.IDictionary]) {
    foreach ($key in $Source.Keys) {
      $Target[[string]$key] = $Source[$key]
    }

    return
  }

  foreach ($property in $Source.PSObject.Properties) {
    $Target[$property.Name] = $property.Value
  }
}

function New-DiagnosticContext {
  param(
    $AdditionalContext
  )

  $context = [ordered]@{}
  Copy-DiagnosticProperties -Source $script:currentHotkeyContext -Target $context
  Copy-DiagnosticProperties -Source $AdditionalContext -Target $context
  $context.activeWindow = Get-ActiveWindowDiagnosticSnapshot
  return $context
}

function Get-AutomationEventCause {
  param(
    [string]$Type,
    [string]$Message
  )

  if ($Message -match "Clipboard is temporarily unavailable") {
    return "Windows clipboard could not be opened after retries. Another app is likely still copying data or holding the clipboard lock."
  }

  if ($Message -match "Clipboard does not contain raw HTML text") {
    return "The clipboard was readable, but it did not contain usable raw HTML text or Windows HTML Format data."
  }

  if ($Message -match "Upload hotkey only works") {
    return "An upload hotkey was pressed while the active window was not a Windows file dialog."
  }

  if ($Message -match "Open a Windows Explorer folder") {
    return "The listener could not resolve a target folder from the active Explorer window or file dialog."
  }

  if ($Message -match "Unable to register hotkey") {
    return "Windows rejected the global hotkey registration, usually because another process already owns that shortcut."
  }

  if ($Message -match "could not be opened") {
    return "The PDF was saved, but Windows could not open it through the default associated application."
  }

  if ($Type -eq "error") {
    return "An exception occurred while handling the automation request. See exception context and clipboard snapshot for likely input-related causes."
  }

  return "The automation listener reported a warning during hotkey handling."
}

function Write-AutomationDiagnosticLog {
  param(
    [string]$Level,
    [string]$Message,
    [AllowNull()][string]$Cause,
    $Context,
    [switch]$IncludeClipboard
  )

  if ($Level -ne "warning" -and $Level -ne "error") {
    return
  }

  $resolvedCause = $Cause
  if ([string]::IsNullOrWhiteSpace($resolvedCause)) {
    $resolvedCause = Get-AutomationEventCause -Type $Level -Message $Message
  }

  $entry = [ordered]@{
    timestamp = (Get-Date).ToString("o")
    source = "hotkey-daemon"
    level = $Level
    message = $Message
    cause = $resolvedCause
    context = New-DiagnosticContext -AdditionalContext $Context
  }

  if ($IncludeClipboard) {
    $entry.clipboard = Get-ClipboardDiagnosticSnapshot
  }

  try {
    $logDirectory = [System.IO.Path]::GetDirectoryName($script:automationLogPath)
    if (-not (Test-Path -LiteralPath $logDirectory -PathType Container)) {
      New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
    }

    ($entry | ConvertTo-Json -Depth 12 -Compress) | Add-Content -LiteralPath $script:automationLogPath -Encoding UTF8
  }
  catch {
  }
}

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

function Get-ClipboardDataString {
  param(
    $DataObject,
    [string]$Format
  )

  if ($null -eq $DataObject -or [string]::IsNullOrWhiteSpace($Format)) {
    return $null
  }

  if (-not $DataObject.GetDataPresent($Format)) {
    return $null
  }

  $value = $DataObject.GetData($Format)
  if ($value -is [string]) {
    return $value
  }

  if ($null -ne $value) {
    return [string]$value
  }

  return $null
}

function Get-ClipboardHtmlOffset {
  param(
    [string]$HtmlFormat,
    [string]$Name
  )

  $match = [regex]::Match($HtmlFormat, "(?m)^$([regex]::Escape($Name)):(\d+)")
  if (-not $match.Success) {
    return $null
  }

  return [int]$match.Groups[1].Value
}

function Convert-ClipboardHtmlFormatToHtmlText {
  param(
    [AllowNull()][string]$HtmlFormat
  )

  if ([string]::IsNullOrWhiteSpace($HtmlFormat)) {
    return $null
  }

  $startMarker = "<!--StartFragment-->"
  $endMarker = "<!--EndFragment-->"
  $startMarkerIndex = $HtmlFormat.IndexOf($startMarker, [System.StringComparison]::OrdinalIgnoreCase)
  $endMarkerIndex = $HtmlFormat.IndexOf($endMarker, [System.StringComparison]::OrdinalIgnoreCase)

  if ($startMarkerIndex -ge 0 -and $endMarkerIndex -gt $startMarkerIndex) {
    $startIndex = $startMarkerIndex + $startMarker.Length
    return $HtmlFormat.Substring($startIndex, $endMarkerIndex - $startIndex).Trim()
  }

  $startFragment = Get-ClipboardHtmlOffset -HtmlFormat $HtmlFormat -Name "StartFragment"
  $endFragment = Get-ClipboardHtmlOffset -HtmlFormat $HtmlFormat -Name "EndFragment"

  if (
    $null -ne $startFragment -and
    $null -ne $endFragment -and
    $startFragment -ge 0 -and
    $endFragment -gt $startFragment -and
    $endFragment -le $HtmlFormat.Length
  ) {
    return $HtmlFormat.Substring($startFragment, $endFragment - $startFragment).Trim()
  }

  $startHtml = Get-ClipboardHtmlOffset -HtmlFormat $HtmlFormat -Name "StartHTML"
  $endHtml = Get-ClipboardHtmlOffset -HtmlFormat $HtmlFormat -Name "EndHTML"

  if ($null -ne $startHtml -and $startHtml -ge 0 -and $startHtml -lt $HtmlFormat.Length) {
    if ($null -ne $endHtml -and $endHtml -gt $startHtml -and $endHtml -le $HtmlFormat.Length) {
      return $HtmlFormat.Substring($startHtml, $endHtml - $startHtml).Trim()
    }

    return $HtmlFormat.Substring($startHtml).Trim()
  }

  return $HtmlFormat.Trim()
}

function Test-LooksLikeHtmlText {
  param(
    [AllowNull()][string]$Text
  )

  if ([string]::IsNullOrWhiteSpace($Text)) {
    return $false
  }

  return $Text -match '(?is)<\s*(?:!doctype|html|head|body|style|div|section|article|main|table|p|span|h[1-6]|ul|ol|li|br|img|a)\b|</\s*[a-z][a-z0-9:-]*\s*>'
}

function New-ClipboardReadResult {
  param(
    [bool]$Succeeded,
    [AllowNull()][string]$Text,
    [AllowNull()][string]$ErrorMessage
  )

  return [pscustomobject]@{
    Succeeded = $Succeeded
    Text = $Text
    ErrorMessage = $ErrorMessage
  }
}

function Read-ClipboardHtmlTextSafely {
  param(
    [switch]$Quiet
  )

  $lastErrorMessage = $null

  for ($attempt = 1; $attempt -le 12; $attempt++) {
    try {
      $dataObject = [System.Windows.Forms.Clipboard]::GetDataObject()
      if ($null -eq $dataObject) {
        return New-ClipboardReadResult -Succeeded $true -Text $null -ErrorMessage $null
      }

      $plainText = Get-ClipboardDataString -DataObject $dataObject -Format ([System.Windows.Forms.DataFormats]::UnicodeText)
      if ([string]::IsNullOrWhiteSpace($plainText)) {
        $plainText = Get-ClipboardDataString -DataObject $dataObject -Format ([System.Windows.Forms.DataFormats]::Text)
      }

      $htmlFormat = Get-ClipboardDataString -DataObject $dataObject -Format ([System.Windows.Forms.DataFormats]::Html)
      $htmlText = Convert-ClipboardHtmlFormatToHtmlText -HtmlFormat $htmlFormat

      if (-not [string]::IsNullOrWhiteSpace($plainText) -and (Test-LooksLikeHtmlText -Text $plainText)) {
        return New-ClipboardReadResult -Succeeded $true -Text $plainText -ErrorMessage $null
      }

      if (-not [string]::IsNullOrWhiteSpace($htmlText)) {
        return New-ClipboardReadResult -Succeeded $true -Text $htmlText -ErrorMessage $null
      }

      return New-ClipboardReadResult -Succeeded $true -Text $plainText -ErrorMessage $null
    }
    catch {
      $lastErrorMessage = $_.Exception.Message

      if ($attempt -lt 12) {
        Start-Sleep -Milliseconds 150
      }
    }
  }

  if (-not $Quiet) {
    Write-ListenerMessage `
      -Type "warning" `
      -Message "Clipboard is temporarily unavailable. Try again in a moment." `
      -Cause "Windows clipboard could not be opened after 12 read attempts. Last exception: $lastErrorMessage" `
      -Context @{
        attempts = 12
        lastClipboardError = $lastErrorMessage
        operation = "read clipboard HTML"
      } `
      -IncludeClipboard
  }

  return New-ClipboardReadResult -Succeeded $false -Text $null -ErrorMessage $lastErrorMessage
}

function Get-ClipboardTextSafely {
  param(
    [switch]$Quiet
  )

  $result = Read-ClipboardHtmlTextSafely -Quiet:$Quiet
  return $result.Text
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
          Write-ListenerMessage `
            -Type "warning" `
            -Message "Clipboard is temporarily unavailable. Try again in a moment." `
            -Cause "Windows clipboard could not be opened for writing after 5 attempts. Last exception: $($_.Exception.Message)" `
            -Context @{
              attempts = 5
              operation = "set clipboard text"
              requestedTextLength = $value.Length
              requestedTextSha256 = Get-StringSha256 -Value $value
              requestedTextPreview = ConvertTo-DiagnosticPreview -Value $value
            } `
            -IncludeClipboard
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
    [string]$Message,
    [AllowNull()][string]$Cause,
    $Context,
    [switch]$IncludeClipboard
  )

  [Console]::Out.WriteLine("$Type|$Message")
  [Console]::Out.Flush()

  if ($Type -eq "warning" -or $Type -eq "error") {
    Write-AutomationDiagnosticLog `
      -Level $Type `
      -Message $Message `
      -Cause $Cause `
      -Context $Context `
      -IncludeClipboard:$IncludeClipboard
  }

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

try {
  $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
  $bindings = Get-ConfiguredBindings -Config $config
}
catch {
  Write-AutomationDiagnosticLog `
    -Level "error" `
    -Message $_.Exception.Message `
    -Cause "The automation listener could not read or validate automation-config.json." `
    -Context @{
      configPath = $ConfigPath
      exceptionType = $_.Exception.GetType().FullName
      scriptStackTrace = $_.ScriptStackTrace
    }

  throw
}

$window = New-Object HotkeyWindow
$null = $window.CreateControl()
$script:hotkeyBindingMap = @{}
$script:registeredHotkeyIds = @()
$script:isBusy = $false
$script:notifyIcon = $null
$script:pendingHotkeyAlert = $null
$script:currentHotkeyContext = $null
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

    $message = "Unable to register hotkey $($binding.Hotkey). It may already be in use."
    Write-AutomationDiagnosticLog `
      -Level "error" `
      -Message $message `
      -Cause "Windows rejected RegisterHotKey for this binding. Another process likely owns the shortcut, or the binding metadata is invalid." `
      -Context @{
        hotkey = $binding.Hotkey
        mode = $binding.Mode
        modifiers = $binding.HotkeyBinding.modifiers
        virtualKey = $binding.HotkeyBinding.virtualKey
      }

    Show-ListenerNotification -Type "error" -Message $message
    throw $message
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
      Write-ListenerMessage `
        -Type "warning" `
        -Message "Received an unknown hotkey event." `
        -Cause "Windows delivered a hotkey id that is not present in the active listener binding map." `
        -Context @{ hotkeyId = [int]$eventArgs.HotKeyId }
      return
    }

    $script:currentHotkeyContext = [ordered]@{
      hotkey = $binding.Hotkey
      mode = $binding.Mode
      filenameTemplate = $binding.FilenameTemplate
      savePath = $binding.SavePath
      openAfterSave = $binding.OpenAfterSave
    }

    Write-ListenerMessage -Type "pressed" -Message $binding.Hotkey

    if ($binding.Mode -eq "upload" -and -not (Test-IsFileDialog -WindowInfo (Get-ActiveWindowInfo))) {
      Write-ListenerMessage `
        -Type "warning" `
        -Message "Upload hotkey only works while a Windows file dialog is focused." `
        -Cause "The upload route requires a focused Windows file dialog so the saved PDF can be submitted."
      return
    }

    $clipboardResult = Read-ClipboardHtmlTextSafely
    if (-not $clipboardResult.Succeeded) {
      return
    }

    $html = $clipboardResult.Text
    if ([string]::IsNullOrWhiteSpace($html)) {
      Write-ListenerMessage `
        -Type "warning" `
        -Message "Clipboard does not contain raw HTML text." `
        -Cause "The clipboard was readable, but no usable raw HTML or Windows HTML Format fragment was found." `
        -Context @{ operation = "read clipboard HTML" } `
        -IncludeClipboard
      return
    }

    $script:currentHotkeyContext["clipboardHtmlLength"] = $html.Length
    $script:currentHotkeyContext["clipboardHtmlSha256"] = Get-StringSha256 -Value $html

    if ($binding.Mode -eq "direct") {
      $folderPath = [string]$binding.SavePath
    }
    else {
      $folderPath = Get-TargetFolderPath -ClipboardText $html
      if ([string]::IsNullOrWhiteSpace($folderPath)) {
        Write-ListenerMessage `
          -Type "warning" `
          -Message "Open a Windows Explorer folder or a Windows file dialog before pressing the hotkey." `
          -Cause "The listener could not map the currently focused window to a filesystem folder."
        return
      }
    }

    $script:currentHotkeyContext["folderPath"] = $folderPath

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
          Write-ListenerMessage `
            -Type "warning" `
            -Message "PDF was saved to $($response.path), but could not be opened: $($_.Exception.Message)" `
            -Cause "The PDF export succeeded, but Windows failed to open the saved file through the default PDF handler." `
            -Context @{
              savedPdfPath = $response.path
              openError = $_.Exception.Message
            }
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
    Write-ListenerMessage `
      -Type "error" `
      -Message $_.Exception.Message `
      -Cause "An exception occurred while the listener was processing the hotkey request." `
      -Context @{
        exceptionType = $_.Exception.GetType().FullName
        scriptStackTrace = $_.ScriptStackTrace
      } `
      -IncludeClipboard
  }
  finally {
    $script:currentHotkeyContext = $null
    $script:isBusy = $false
  }
})

Write-ListenerMessage -Type "ready" -Message (($bindings | ForEach-Object { $_.Hotkey }) -join ", ")
[System.Windows.Forms.Application]::Run($window)
