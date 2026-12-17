param([string]$Exe, [int]$Preview)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
function Find-Control($root, $name) {
    $filter = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$name)
    $root.FindFirst([Windows.Automation.TreeScope]::Descendants,$filter)
}
function Invoke-Control($root, $name) {
    $control = Find-Control $root $name
    if (!$control) { throw "Missing $name" }
    $control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 500
}
foreach ($attempt in 1..2) {
    $p = Start-Process -FilePath $Exe -PassThru
    try {
        if (!$p.WaitForInputIdle(30000)) { throw "Window timeout" }
        Start-Sleep -Seconds 3
        $p.Refresh()
        if ($p.MainWindowTitle -notlike "*Windows preview $Preview*" -or !$p.Responding) { throw "No responsive main window" }
        $root = [Windows.Automation.AutomationElement]::FromHandle($p.MainWindowHandle)
        if ($Preview -ge 9 -and ($root.Current.BoundingRectangle.Width -lt 640 -or $root.Current.BoundingRectangle.Height -lt 620)) { throw "Unexpected initial window size" }
        if (!(Find-Control $root 'Pair')) { throw 'Missing Pair' }
        Invoke-Control $root 'Preferences'
        Invoke-Control $root 'Check for Updates'
        for ($i=0;$i -lt 25;$i++){
            Start-Sleep -Seconds 1
            if (Find-Control $root 'NearClip for Windows is up to date.') { break }
        }
        if ($i -ge 25) {
            $all=$root.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)
            throw "Update failed. $($all.Current.Name)"
        }
        Invoke-Control $root 'Done'
        Invoke-Control $root 'Activity'
        if (!(Find-Control $root 'Copy log')) { throw 'Activity pane missing' }
        Write-Host "Run $attempt. Pair, Preferences, update check and Activity OK."
        $p.CloseMainWindow() | Out-Null
        if (!$p.WaitForExit(10000)) { throw "Exit timeout" }
    } finally { if (!$p.HasExited) { $p.Kill() } }
}
