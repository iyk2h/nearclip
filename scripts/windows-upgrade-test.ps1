param([string]$Expected,[string]$Candidate)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TestDialog {
  [DllImport("user32.dll",CharSet=CharSet.Unicode)] static extern IntPtr FindWindow(string cls,string title);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h,out uint id);
  public static IntPtr Find(uint pid){
    var dialog=FindWindow("#32770","Update NearClip");
    GetWindowThreadProcessId(dialog,out uint owner);
    return owner==pid?dialog:IntPtr.Zero;
  }
  [DllImport("user32.dll")] public static extern IntPtr GetDlgItem(IntPtr parent, int id);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint message, IntPtr w, IntPtr l);
}
'@
$exe=Join-Path $env:RUNNER_TEMP 'NearClip upgrade.exe'
if ($Candidate) { Copy-Item $Candidate $exe -Force } else {
curl.exe -fsSL --retry 3 https://github.com/iyk2h/nearclip/releases/download/windows-v0.1.2-preview3/NearClip.exe -o $exe
if ($LASTEXITCODE -or (Get-FileHash $exe).Hash -ne '76675b6145fd1eff6fc55b36a6328edf84f5cfae502a6819754aec842004daec') {throw 'Preview 3 mismatch'}
}
function Invoke-Button($root,$property,$value){
    $match=[Windows.Automation.PropertyCondition]::new($property,$value)
    $button=$root.FindFirst([Windows.Automation.TreeScope]::Descendants,$match)
    if (!$button) {throw "Missing button $value"}
    Write-Host "Invoking $value"
    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
$p=Start-Process $exe -PassThru
try {
    if (!$p.WaitForInputIdle(30000)) {throw 'Preview 3 startup timeout'}
    Start-Sleep -Seconds 3
    $p.Refresh()
    $root=[Windows.Automation.AutomationElement]::FromHandle($p.MainWindowHandle)
    if ($Candidate) {
        Invoke-Button $root ([Windows.Automation.AutomationElement]::NameProperty) 'Preferences'
        Start-Sleep -Seconds 1
    }
    Invoke-Button $root ([Windows.Automation.AutomationElement]::NameProperty) 'Check for Updates'
    for ($i=0;$i -lt 30;$i++){
        Start-Sleep -Seconds 1
        $dialog = [TestDialog]::Find($p.Id)
        if ($dialog -ne [IntPtr]::Zero) {break}
    }
    if ($dialog -eq [IntPtr]::Zero) {
        $texts=$root.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
            $_.GetCurrentPropertyValue([Windows.Automation.ValuePattern]::ValueProperty)
        }
        throw "Update dialog missing. $texts"
    }
    # The native MessageBox uses IDYES. UI Automation can expose the caption as a non-invokable child.
    $yes=[TestDialog]::GetDlgItem([IntPtr]$dialog,6)
    if ($yes -eq [IntPtr]::Zero -or ![TestDialog]::PostMessage($dialog,0x0111,[IntPtr]6,$yes)) {throw 'No Yes button'}
    for ($i=0;$i -lt 12;$i++){
        if ($p.WaitForExit(5000)) {break}
        if ([TestDialog]::Find($p.Id) -eq $dialog) {throw 'Confirmation still open'}
        if (Test-Path updater-error.txt) {throw (Get-Content updater-error.txt -Raw)}
        Get-ChildItem -Path "$exe*" | Select-Object Name,Length | Out-Host
        if ($i -eq 0 -or $i -eq 11){
            $root.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
                $_.GetCurrentPropertyValue([Windows.Automation.ValuePattern]::ValueProperty)
            } | Where-Object {$_ -is [string] -and $_ -match 'update|preview'} | Write-Host
        }
    }
    if (!$p.HasExited) {throw 'Previous version did not exit'}
    if ((Get-FileHash $exe).Hash -ne (Get-FileHash $Expected).Hash) {throw 'Installed preview differs from published asset'}
    for ($i=0;$i -lt 30;$i++){
        Start-Sleep -Seconds 1
        $child=Get-Process -Name 'NearClip upgrade' -ErrorAction SilentlyContinue | Where-Object {$_.Path -eq $exe -and $_.MainWindowTitle -like '*Windows preview 4*'}
        if ($child -and $child.Responding) {break}
    }
    if (!$child -or !$child.Responding){throw 'New version did not restart'}
    $child.CloseMainWindow() | Out-Null
    if (!$child.WaitForExit(15000)) {throw 'Updated window did not close'}
    Write-Host 'Updater installed the verified Preview 4 and restarted.'
}finally{if (!$p.HasExited){$p.Kill()}}
