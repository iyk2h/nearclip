namespace NearClip;
sealed partial class Home
{
    readonly Button update=ButtonFor("Check for Updates");
    bool BusyUpdating()=>transfer?.Busy==true || sharing?.Active==true ||
        (running!=null && wire==null);
    async Task UpdateApp()
    {
        if(!update.Enabled)return;
        update.Enabled=false;
        string? stage=null;
        try{
            update.Text="Checking…";
            Log("Checking the Windows release feed…");
            var release=await Updates.Check();
            if(IsDisposed)return;
            if(release.Number<=Updates.Current){Log("NearClip for Windows is up to date.");return;}
            Log($"Windows preview {release.preview} is available.");
            if(BusyUpdating()){Log("Finish pairing, file transfer or remote control before updating.");return;}
            if(MessageBox.Show(this,$"Download preview {release.preview} ({release.size/1000000.0:F1} MB) and restart NearClip?\n\nYour pairing will be kept. Sharing stops during restart.",
                "Update NearClip",MessageBoxButtons.YesNo)!=DialogResult.Yes)return;
            stage=Environment.ProcessPath+"."+Guid.NewGuid().ToString("N")+".download";
            await Updates.Download(release,stage,new Progress<int>(p=>{if(!IsDisposed)update.Text=$"Downloading {p}%";}));
            if(IsDisposed)return;
            if(BusyUpdating()){Log("Update deferred. Check again after sharing finishes.");return;}
            update.Text="Verifying…";
            Updates.Install(stage,release);
            Close();
        }catch(CryptographicException){Log("Update verification failed. Nothing was installed.");}
        catch(UnauthorizedAccessException){Log("Move NearClip to a folder you can write to and try again.");}
        catch(Exception e){Log("Update failed · "+e.GetType().Name+". Try again or use the Windows download link.");}
        finally{
            if(stage!=null)try{File.Delete(stage);}catch{}
            if(!IsDisposed){update.Enabled=true;update.Text="Check for Updates";}
        }
    }
}
