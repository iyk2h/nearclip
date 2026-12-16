param([string]$Expected)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
$exe=Join-Path $env:RUNNER_TEMP 'NearClip upgrade.exe'
curl.exe -fsSL --retry 3 https://github.com/iyk2h/nearclip/releases/download/windows-v0.1.2-preview3/NearClip.exe -o $exe
if ($LASTEXITCODE -or (Get-FileHash $exe).Hash -ne '76675b6145fd1eff6fc55b36a6328edf84f5cfae502a6819754aec842004daec') {throw 'Preview 3 mismatch'}
function Invoke-Button($root,$property,$value){
    $match=[Windows.Automation.PropertyCondition]::new($property,$value)
    $button=$root.FindFirst([Windows.Automation.TreeScope]::Descendants,$match)
    if (!$button) {throw "Missing button $value"}
    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
$p=Start-Process $exe -PassThru
try {
    if (!$p.WaitForInputIdle(30000)) {throw 'Preview 3 startup timeout'}
    Start-Sleep -Seconds 3
    $p.Refresh()
    $root=[Windows.Automation.AutomationElement]::FromHandle($p.MainWindowHandle)
    Invoke-Button $root ([Windows.Automation.AutomationElement]::NameProperty) 'Check for Updates'
    $condition=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'Update NearClip')
    for ($i=0;$i -lt 30;$i++){
        Start-Sleep -Seconds 1
        $dialog=[Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants,$condition) |
            Where-Object {$_.Current.ProcessId -eq $p.Id} | Select-Object -First 1
        if ($dialog) {break}
    }
    if (!$dialog){throw 'Update dialog missing'}
    Invoke-Button $dialog ([Windows.Automation.AutomationElement]::AutomationIdProperty) '6'
    if (!$p.WaitForExit(180000)) {throw 'Previous version did not exit'}
    if ((Get-FileHash $exe).Hash -ne (Get-FileHash $Expected).Hash) {throw 'Installed preview differs from published asset'}
    for ($i=0;$i -lt 30;$i++){
        Start-Sleep -Seconds 1
        $child=Get-Process -Name 'NearClip upgrade' -ErrorAction SilentlyContinue | Where-Object {$_.Path -eq $exe -and $_.MainWindowTitle -like '*Windows preview 4*'}
        if ($child -and $child.Responding) {break}
    }
    if (!$child -or !$child.Responding){throw 'New version did not restart'}
    $child.CloseMainWindow() | Out-Null
    if (!$child.WaitForExit(15000)) {throw 'Updated window did not close'}
    Write-Host "Preview 3 updated and restarted as Preview 4."
}finally{if (!$p.HasExited){$p.Kill()}}
