Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

$dialogReady = New-Object System.Threading.AutoResetEvent($false)
$resultPath = Join-Path $env:TEMP 'open-dialog-tree.txt'
if (Test-Path $resultPath) { Remove-Item $resultPath -Force }

$thread = [System.Threading.Thread]::new({
    param($eventHandle)
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.InitialDirectory = 'D:\\work\\RevolutionaryResumeTailorTool'
    $dialog.FileName = 'sample.pdf'
    $null = $eventHandle.Set()
    $null = $dialog.ShowDialog()
}, $dialogReady)
$thread.SetApartmentState([System.Threading.ApartmentState]::STA)
$thread.Start($dialogReady)
$null = $dialogReady.WaitOne(5000)
Start-Sleep -Seconds 2

$root = [System.Windows.Automation.AutomationElement]::RootElement
$dialog = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Window)))

if ($null -eq $dialog) {
    throw 'No dialog window found.'
}

$descendants = $dialog.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("Window Name: $($dialog.Current.Name)")
for ($i = 0; $i -lt $descendants.Count; $i++) {
    $element = $descendants.Item($i)
    $lines.Add(("Type={0}; Name={1}; AutomationId={2}; ClassName={3}" -f $element.Current.ControlType.ProgrammaticName, $element.Current.Name, $element.Current.AutomationId, $element.Current.ClassName))
}
$lines | Set-Content -LiteralPath $resultPath -Encoding UTF8
$thread.Abort()
Get-Content $resultPath
