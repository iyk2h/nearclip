namespace NearClip;
sealed partial class Home
{
    void UpdateLog(string message){ui.UpdateNote.Text=message;Log(message);}
    bool BusyUpdating()=>transfer?.Busy==true || sharing?.Active==true ||
        (running!=null && wire==null);
    async Task UpdateApp()
    {
        if(!ui.Update.IsEnabled)return;
        ui.Update.IsEnabled=false;
        string? stage=null;
        try{
            ui.Update.Content="Checking…";
            UpdateLog("Checking the Windows release feed…");
            var release=await Updates.Check();
            if(IsDisposed)return;
            if(release.Number<=Updates.Current){UpdateLog("NearClip for Windows is up to date.");return;}
            UpdateLog($"Windows preview {release.preview} is available.");
            if(BusyUpdating()){UpdateLog("Finish pairing, file transfer or remote control before updating.");return;}
            if(MessageBox.Show(this,$"Download preview {release.preview} ({release.size/1000000.0:F1} MB) and restart NearClip?\n\nYour pairing will be kept. Sharing stops during restart.",
                "Update NearClip",MessageBoxButtons.YesNo)!=DialogResult.Yes)return;
            stage=Environment.ProcessPath+"."+Guid.NewGuid().ToString("N")+".download";
            await Updates.Download(release,stage,new Progress<int>(p=>{if(!IsDisposed)ui.Update.Content=$"Downloading {p}%";}));
            if(IsDisposed)return;
            if(BusyUpdating()){UpdateLog("Update deferred. Check again after sharing finishes.");return;}
            ui.Update.Content="Verifying…";
            Updates.Install(stage,release);
            ExitApp();
        }catch(CryptographicException){UpdateLog("Update verification failed. Nothing was installed.");}
        catch(UnauthorizedAccessException){UpdateLog("Move NearClip to a folder you can write to and try again.");}
        catch(Exception e){UpdateLog("Update failed · "+e.GetType().Name+". Try again or use the Windows download link.");}
        finally{
            if(stage!=null)try{File.Delete(stage);}catch{}
            if(!IsDisposed){ui.Update.IsEnabled=true;ui.Update.Content="Check for Updates";}
        }
    }
}
