using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms.Integration;
using Microsoft.Win32;
using W=System.Windows;
using static NearClip.Dashboard;

namespace NearClip;
sealed partial class Home
{
    [DllImport("dwmapi.dll")]static extern int DwmSetWindowAttribute(IntPtr hwnd,int key,ref int value,int size);
    string state="Pair your Mac";
    readonly NotifyIcon tray=new();
    readonly ContextMenuStrip menu=new();
    bool quit;
    const string PrefsKey=@"HKEY_CURRENT_USER\Software\NearClip";
    readonly CancellationTokenSource lifetime=new();
    int appearance;
    string? mappingPeer;
    bool? previousSide;
    bool discovering,restoring;
    long lastDiscoverAt;
    string lastFoundKey="";
    string lastDiscoveryReport="";
    public Home()
    {
        Text="NearClip   /   Windows preview 13";
        Icon=Icon.ExtractAssociatedIcon(Environment.ProcessPath!);
        AutoScaleMode=AutoScaleMode.Dpi;
        AutoScaleDimensions=new SizeF(96,96);
        ClientSize=new(640,620);
        MinimumSize=new(548,420);
        StartPosition=FormStartPosition.CenterScreen;
        Controls.Add(new ElementHost{Dock=DockStyle.Fill,Child=ui});
        ui.SetPair(false,"");
        ui.ToTray.IsChecked=(int?)Registry.GetValue(PrefsKey,"Tray",0)==1;
        appearance=Math.Clamp((int?)Registry.GetValue(PrefsKey,"Appearance",0)??0,0,2);
        ui.ToTray.Click+=(_,_)=>Save("Tray",ui.ToTray.IsChecked==true?1:0);
        ui.Theme.Click+=(_,_)=>{appearance=(appearance+1)%3;Save("Appearance",appearance);ApplyTheme();};
        ui.AddMac.Click+=async(_,_)=>await SelectMac(null);
        ui.AllClip.IsChecked=LoadPref("AllClip")==1;
        ui.AllClip.Click+=(_,_)=>{Save("AllClip",AllClip?1:0);seq=GetClipboardSequenceNumber();};
        ui.Update.Click+=async(_,_)=>await UpdateApp();
        ui.Mapping.SelectionChanged+=(_,_)=>{
            if(restoring || peer==null || AnyControl || ui.Mapping.SelectedIndex<0)return;
            Save("Mapping",ui.Mapping.SelectedIndex);
            if(sharing!=null)sharing.Mapping=ui.Mapping.SelectedIndex;
        };
        ui.Done.Click+=(_,_)=>RefreshUI();
        ui.Help.Click+=(_,_)=>{
            try{Process.Start(new ProcessStartInfo("https://github.com/iyk2h/nearclip-releases#readme"){UseShellExecute=true});}
            catch{Log("Could not open the help page.");}
        };
        ui.Quit.Click+=(_,_)=>ExitApp();
        ui.Find.Click+=async(_,_)=>await Discover(true);
        ui.Licenses.Click+=(_,_)=>{
            using var reader=new StreamReader(typeof(Home).Assembly.GetManifestResourceStream("licenses")!);
            using var terms=new StreamReader(typeof(Home).Assembly.GetManifestResourceStream("nearclip-license")!);
            using var dialog=new Form{Text="NearClip and third-party licenses",Size=new(700,480)};
            dialog.Controls.Add(new TextBox{Multiline=true,ReadOnly=true,Dock=DockStyle.Fill,ScrollBars=ScrollBars.Vertical,Text=(terms.ReadToEnd()+"\nThird-party licenses\n\n"+reader.ReadToEnd()).ReplaceLineEndings()});
            dialog.ShowDialog(this);
        };
        ui.Session.Click+=async(_,_)=>await Toggle();
        ui.Pair.Click+=async(_,_)=>await Toggle();
        ui.Address.KeyDown+=async(_,e)=>{if(e.Key==W.Input.Key.Enter && running==null){e.Handled=true;await Toggle();}};
        ui.Forget.Click+=async(_,_)=>{
            if(running!=null){
                if(transfer?.Busy==true || AnyControl){Log("Finish the transfer or return control first.");return;}
                if(MessageBox.Show(this,"Disconnect this Mac? Other Macs will stay connected.","Disconnect",MessageBoxButtons.OKCancel)!=DialogResult.OK)return;
                running?.Cancel();return;
            }
            if(MessageBox.Show(this,"Forget this Mac on this PC?","NearClip",MessageBoxButtons.YesNo)!=DialogResult.Yes)return;
            try{
                if(peer==null || switching)return;
                SaveList(saved.Where(p=>p.Remote!=peer.Remote).ToArray());
                Save("ClipboardOn",0);Save("InputOn",0);
                peer=null;clock=lastStamp=0;lastDevice="";received=null;ui.Address.Clear();
                Idle();RefreshUI();await Discover();
            }catch{Log("Could not delete pairing.");}
        };
        ui.InputSwitch.Checked+=(_,_)=>{sharing?.Enable(true);if(!restoring&&wire!=null)Save("InputOn",1);};
        ui.InputSwitch.Unchecked+=(_,_)=>{sharing?.Enable(false);if(!restoring&&wire!=null)Save("InputOn",0);};
        ui.ClipboardSwitch.Checked+=(_,_)=>{seq=GetClipboardSequenceNumber();Log("Clipboard sync on. Copy a new item.");if(!restoring&&wire!=null)Save("ClipboardOn",1);};
        ui.ClipboardSwitch.Unchecked+=(_,_)=>{seq=GetClipboardSequenceNumber();Log("Clipboard sync off.");if(!restoring&&wire!=null)Save("ClipboardOn",0);};
        ui.SendNow.Click+=(_,_)=>{if(wire!=null && ui.ClipboardSwitch.IsChecked==true)Publish();};
        ui.ControlMac.Click+=(_,_)=>{if(AnyControl){sharing?.Stop();foreach(var c in companions.Values.ToArray())c.Input?.Stop();}else sharing?.Request();};
        ui.Swap.Click+=(_,_)=>{sharing?.SwapScreens();RefreshUI();};
        ui.Cancel.Click+=(_,_)=>{transfer?.Cancel();ui.FileNote.Text="Transfer canceled.";};
        ui.Send.Click+=(_,_)=>SendFile();
        WireDrop(ui.DropZone,false);WireDrop(ui.Place,true);
        ui.Received.PreviewMouseLeftButtonDown+=(_,e)=>{
            if(File.Exists(received))W.DragDrop.DoDragDrop(ui.Received,new W.DataObject(W.DataFormats.FileDrop,new[]{received}),W.DragDropEffects.Copy);
        };
        ui.Copy.Click+=(_,_)=>{try{Clipboard.SetText(ui.History.Text);seq=GetClipboardSequenceNumber();}catch{Log("Clipboard busy.");}};
        tray.Icon=Icon;tray.Text="NearClip";tray.ContextMenuStrip=menu;
        tray.DoubleClick+=(_,_)=>Reveal(false);
        menu.Opening+=(_,_)=>{
            menu.Items.Clear();
            menu.Items.Add(peer==null?"Not paired":state+" · "+peer.Name.Replace("&","&&")).Enabled=false;
            menu.Items.Add("Open NearClip",null,(_,_)=>Reveal(false));
            if(saved.Length>0){
                var devices=new ToolStripMenuItem("Switch Mac");
                foreach(var mac in saved){
                    var label=mac.Name.Replace("&","&&");
                    if(saved.Count(p=>p.Name==mac.Name)>1)label+=" · "+mac.Remote[..6];
                    var entry=new ToolStripMenuItem(label){Checked=peer?.Remote==mac.Remote};
                    entry.Click+=async(_,_)=>await SelectMac(mac);
                    devices.DropDownItems.Add(entry);
                }
                devices.DropDownItems.Add(new ToolStripSeparator());
                devices.DropDownItems.Add("Add Mac…",null,async(_,_)=>await SelectMac(null));
                devices.Enabled=!switching && transfer?.Busy!=true && !AnyControl && !(running!=null && peer==null);
                menu.Items.Add(devices);
            }
            if(peer!=null)menu.Items.Add(running==null?"Reconnect":"Disconnect",null,async(_,_)=>await Toggle());
            if(peer!=null && running==null)menu.Items.Add("Forget Mac…",null,(_,_)=>{Reveal(false);ui.Forget.RaiseEvent(new W.RoutedEventArgs(W.Controls.Button.ClickEvent));});
            if(transfer is {Busy:false})menu.Items.Add("Send File…",null,(_,_)=>{Reveal(false);SendFile();});
            menu.Items.Add("Preferences…",null,(_,_)=>Reveal(true));
            menu.Items.Add("Check for Updates",null,async(_,_)=>{Reveal(true);await UpdateApp();});
            menu.Items.Add("Quit NearClip",null,(_,_)=>ExitApp());
        };
        timer.Tick+=(_,_)=>{
            foreach(var other in companions.Values.ToArray()){
                other.Input?.Tick();
                if(Environment.TickCount64-ping>5000)other.Link?.Send(new(){["kind"]="ping"});
            }
            sharing?.Tick();RefreshUI();
            if(CanSearch() && !discovering && Environment.TickCount64-lastDiscoverAt>=1600)
                _=Discover(false);
            if(Environment.TickCount64-ping>5000){wire?.Send(new(){["kind"]="ping"});ping=Environment.TickCount64;}
            if(wire!=null && ui.ClipboardSwitch.IsChecked==true && seq!=GetClipboardSequenceNumber())Publish();
        };
        FormClosing+=(_,e)=>{
            if(!quit && e.CloseReason==CloseReason.UserClosing && ui.ToTray.IsChecked==true && tray.Visible){
                e.Cancel=true;Hide();return;
            }
            SystemEvents.UserPreferenceChanged-=ThemeChanged;
            timer.Stop();tray.Visible=false;lifetime.Cancel();sharing?.Stop();running?.Cancel();transfer?.Dispose();wire?.Dispose();
        };
        Disposed+=(_,_)=>{timer.Dispose();tray.Dispose();menu.Dispose();lifetime.Dispose();};
        Shown+=async(_,_)=>{
            ApplyTheme();SystemEvents.UserPreferenceChanged+=ThemeChanged;
            tray.Visible=true;timer.Start();
            if(File.Exists(path))try{
                var raw=ProtectedData.Unprotect(File.ReadAllBytes(path),null,DataProtectionScope.CurrentUser);
                saved=DecodePeers(raw);peer=saved.FirstOrDefault();
                if(raw.Length>0 && raw[0]!='[' && peer!=null){
                    foreach(var k in new[]{"ClipboardOn","InputOn"})
                        Save(k,(int?)Registry.GetValue(PrefsKey,k,0)??0);
                    SavePeer(peer);
                }
            }catch{storeUnreadable=true;Log("Could not load saved devices. Your pairing file has been kept.");}
            SyncOthers();Idle();RefreshUI();
            if(peer!=null)await Start();else await Discover(true);
        };
    }
    string Scope(string key)=>peer!=null && (key=="InputOn" || key=="ClipboardOn" || key=="Mapping") ? key+"."+peer.Local : key;
    void Save(string key,int value){
        try{Registry.SetValue(PrefsKey,Scope(key),value);}catch{Log("Could not save preferences.");}
    }
    int LoadPref(string key){
        try{return (int?)Registry.GetValue(PrefsKey,Scope(key),0)??0;}catch{return 0;}
    }
    void ThemeChanged(object sender,UserPreferenceChangedEventArgs e){
        if(IsHandleCreated && !IsDisposed)BeginInvoke(new Action(ApplyTheme));
    }
    void ApplyTheme(){
        int dark=appearance==0?((int?)Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize","AppsUseLightTheme",1)==0?1:0):appearance==2?1:0;
        ui.Theme.Content=new[]{"System","Light","Dark"}[appearance];
        ui.PaintTheme(dark!=0);
        BackColor=dark!=0?Color.FromArgb(48,48,50):Color.WhiteSmoke;
        DwmSetWindowAttribute(Handle,20,ref dark,4);
    }
    void Reveal(bool prefs){
        Show();WindowState=FormWindowState.Normal;Activate();ui.Preferences(prefs);RefreshUI();
    }
    void ExitApp(){quit=true;Close();}
    async Task Toggle(){
        if(running!=null){running.Cancel();return;}
        Dashboard.Show(ui.Notice,false);await Start();
    }
    void SendFile(){
        using var dialog=new System.Windows.Forms.OpenFileDialog();
        if(transfer is {Busy:false} && dialog.ShowDialog(this)==DialogResult.OK)transfer?.Offer(dialog.FileName);
    }
    void WireDrop(W.Controls.Border target,bool place){
        bool Ready()=>transfer is {Busy:false} && (!place || canPlace && sharing is {Ready:true,Active:false});
        target.DragOver+=(_,e)=>{
            var ok=Ready() && e.Data.GetDataPresent(W.DataFormats.FileDrop);
            e.Effects=ok?W.DragDropEffects.Copy:W.DragDropEffects.None;e.Handled=true;
            target.SetResourceReference(W.Controls.Border.BorderBrushProperty,ok?"Accent":"Edge");
        };
        target.DragLeave+=(_,_)=>target.SetResourceReference(W.Controls.Border.BorderBrushProperty,"Edge");
        target.Drop+=(_,e)=>{
            target.SetResourceReference(W.Controls.Border.BorderBrushProperty,"Edge");
            e.Handled=true;e.Effects=W.DragDropEffects.None;
            if(!Ready())return;
            if(e.Data.GetData(W.DataFormats.FileDrop) is not string[] {Length:1} items || !File.Exists(items[0]) ||
                Encoding.UTF8.GetByteCount(Path.GetFileName(items[0]))>255){
                ui.FileNote.Text="Choose one file with a shorter name.";return;
            }
            e.Effects=W.DragDropEffects.Copy;
            if(place){Activate();ui.ControlMac.Focus();sharing?.Request(items[0]);}
            else transfer?.Offer(items[0]);
        };
    }
    void RefreshUI(){
        DisplayMacs();
        if(peer==null && ui.Invitations.Children.Count>0){ui.Invitations.Children.Clear();lastFoundKey="";}
        ui.Invitations.IsEnabled=!AnyControl && !switching && transfer?.Busy!=true;
        bool online=wire!=null;
        if(Open(ui.Main))ui.Status.Text=state;
        ui.Mark.Text=online?"\uE73E":"\uE774";
        ui.SetPair(peer!=null,peer?.Name??"");
        ui.AddMac.IsEnabled=!AnyControl && !switching && transfer?.Busy!=true;
        ui.Mapping.IsEnabled=peer!=null && !AnyControl;
        if(mappingPeer!=peer?.Local){
            mappingPeer=peer?.Local;
            ui.MappingTitle.Text="Keyboard mapping"+(peer==null?"":" · "+peer.Name);
            bool previous=restoring;
            try{restoring=true;ui.Mapping.SelectedIndex=peer==null?-1:Math.Clamp(LoadPref("Mapping"),0,5);}
            finally{restoring=previous;}
        }
        ui.Forget.Content=running==null?"Forget Mac…":"Disconnect";
        ui.Forget.IsEnabled=peer!=null;
        ui.Forget.ToolTip=running==null?"Remove the saved pairing":"Disconnect this Mac";
        ui.Detail.Text=online?"Paired · Reconnects automatically":running==null?"Disconnected · Reconnect to share":"Waiting for your Mac";
        ui.Results.IsEnabled=running==null;
        ui.SendNow.IsEnabled=online && ui.ClipboardSwitch.IsChecked==true;
        ui.LayoutButton.IsEnabled=sharing!=null;
        if(sharing==null){Dashboard.Show(ui.Arrangement,false);ui.LayoutButton.Content="Screen Layout ▸";previousSide=null;}
        else if(previousSide!=sharing.MacLeft){previousSide=sharing.MacLeft;ui.Displays(sharing.MacLeft);}
        ui.Swap.IsEnabled=sharing?.CanSwap==true;
        bool active=AnyControl,ready=sharing?.Ready==true;
        ui.ControlMac.IsEnabled=ready || active;
        ui.ControlMac.Content=active?"Return control":"Control Mac";
        ui.InputState.Text=ready?"Ready":ui.InputSwitch.IsChecked==true?"Waiting":"Off";
        ui.InputState.SetResourceReference(W.Controls.TextBlock.ForegroundProperty,ready?"Ready":"Muted");
        ui.InputNote.Text=ready?"Press Esc to return from the Mac.":!online?"Connect to share your pointer and keyboard.":
            ui.InputSwitch.IsChecked==true?"Waiting for the Mac to allow input.":"Enable sharing on both devices.";
        ui.Send.IsEnabled=transfer is {Busy:false};
        Dashboard.Show(ui.Cancel,transfer?.Busy==true);
        Dashboard.Show(ui.Targets,online);
        ui.Place.Opacity=canPlace && ready?1:.48;
        Dashboard.Show(ui.Received,received!=null);
    }
    void ActivityNote(string text){
        if(text.StartsWith("Clipboard sync") || text.StartsWith("Received text") || text.StartsWith("Received image") || text.StartsWith("Queued "))
            ui.ClipNote.Text=text.StartsWith("Clipboard") ? text : text.TrimEnd('.')+" · "+DateTime.Now.ToString("HH:mm");
        if(text.StartsWith("Authenticated")){Dashboard.Show(ui.Notice,false);ui.FileNote.Text="Send one file at a time, up to 2 GiB.";}
        else if(wire==null || text.StartsWith("Finish") || text.Contains("failed") || text.StartsWith("Could not") || text.StartsWith("Skipped")){
            ui.Notice.Text=text;Dashboard.Show(ui.Notice,true);
        }
        if(Open(ui.LogPanel))ui.History.ScrollToEnd();
    }
    internal static bool SearchEligible(bool dashboard,bool paired,bool busy,bool session) =>
        dashboard && !busy && (paired || !session);
    bool CanSearch()=>SearchEligible(Visible && WindowState!=FormWindowState.Minimized && Open(ui.Main),
        peer!=null,AnyControl || switching || transfer?.Busy==true,running!=null);
    bool ConnectedTo(Guid id)=> (wire!=null && Guid.TryParse(peer?.Remote,out var active) && active==id)
        || companions.Any(c=>c.Value.Link!=null && Guid.TryParse(c.Key,out var other) && other==id);
    async Task Discover(bool manual=true){
        if(discovering || (manual && peer!=null))return;
        var existing=peer;
        if(manual)lastFoundKey="";
        var results=existing==null ? ui.Results : ui.Invitations;
        discovering=true;
        lastDiscoverAt=Environment.TickCount64;
        if(manual){
            ui.Find.IsEnabled=false;
            results.Children.Clear();
            ui.SearchNote.Text="Looking for Macs…";
        }
        try{
            var merged=new Dictionary<Guid,DiscoveredMac>();
            bool mdnsOk=true, zcOk=true;

            var mdnsTask=Task.Run(async ()=>{
                try{ return await MdnsBrowser.FindPairingMacsAsync(lifetime.Token); }
                catch(OperationCanceledException){ return []; }
                catch{ mdnsOk=false; return []; }
            });
            var zcTask=Task.Run(async ()=>{
                try{ return await Zeroconf.ZeroconfResolver.ResolveAsync("_nearclip._tcp.local.",TimeSpan.FromSeconds(2),1,0,null,lifetime.Token); }
                catch(OperationCanceledException){ return Array.Empty<Zeroconf.IZeroconfHost>(); }
                catch{ zcOk=false; return Array.Empty<Zeroconf.IZeroconfHost>(); }
            });

            var known=saved.Where(m=>!Guid.TryParse(m.Remote,out var id) || !ConnectedTo(id)).Select(m=>m.Host).ToArray();
            var lanTask=Task.Run(()=>LanSearch.Find(lifetime.Token,known));
            await Task.WhenAll(mdnsTask,zcTask,lanTask);
            if(IsDisposed || existing!=peer || (!manual && !CanSearch()))return;

            foreach(var mac in await mdnsTask)
                merged[mac.Device]=mac;

            foreach(var host in await zcTask){
                var ips=MdnsBrowser.RankAddresses(host.IPAddresses
                    .Select(s=>IPAddress.TryParse(s,out var ip)?ip:null)
                    .Where(ip=>ip!=null)!);
                var best=ips.FirstOrDefault()?.ToString();
                if(best==null)continue;
                foreach(var service in host.Services.Values){
                    var name=service.ServiceName.Split("._nearclip.")[0];
                    if(!name.StartsWith("pair-"))name=host.DisplayName;
                    int sep=name.LastIndexOf('#');
                    if(!name.StartsWith("pair-") || sep<=5 || service.Port is <1 or >65535 || !Guid.TryParse(name[(sep+1)..],out var expected))continue;
                    if(!merged.ContainsKey(expected))
                        merged[expected]=new DiscoveredMac(name[5..sep],best,service.Port,expected,host.DisplayName);
                }
            }

            // Prefer the responding interface over a VPN hostname or stale DNS record.
            var replies=await lanTask;
            foreach(var mac in replies)merged[mac.Device]=mac;
            // Bonjour can cross a Wi-Fi/Ethernet bridge that filters broadcasts.
            // Send the same presence probe directly, only to on-link advertised Macs.
            var missed=merged.Values.Where(m=>!replies.Any(r=>r.Device==m.Device))
                .Take(8).ToDictionary(m=>m.Device,m=>m.Host);
            int direct=0;
            if(missed.Count!=0){
                var extra=await Task.Run(()=>LanSearch.Find(lifetime.Token,missed.Values.ToArray(),false));
                if(IsDisposed || existing!=peer || (!manual && !CanSearch()))return;
                foreach(var mac in extra)
                    if(missed.TryGetValue(mac.Device,out var host) && host==mac.Host){
                        merged[mac.Device]=mac;direct++;
                    }
            }
            var report=$"Discovery: {merged.Count} Mac(s), {replies.Length+direct} LAN replies.";
            if(manual || lastDiscoveryReport!=report){
                lastDiscoveryReport=report;
                Log(report);
            }
            var found=merged.Values.Where(m=>!ConnectedTo(m.Device))
                .OrderBy(m=>m.Name,StringComparer.CurrentCultureIgnoreCase)
                .Take(6)
                .ToList();

            var key=existing?.Remote+"|"+string.Join("|",found.Select(m=>$"{m.Device}:{m.Host}:{m.Port}:{m.Name}"));
            if(manual || key!=lastFoundKey || results.Children.Count!=found.Count){
                lastFoundKey=key;
                results.Children.Clear();
                foreach(var mac in found){
                    string endpoint=MdnsBrowser.FormatEndpoint(mac.Host,mac.Port);
                    var button=new W.Controls.Button{Content="Pair with "+mac.Name,ToolTip=endpoint,Margin=new W.Thickness(0,8,0,0)};
                    button.Click+=async(_,_)=>{
                        if(existing?.Remote!=peer?.Remote || ConnectedTo(mac.Device) || !CanSearch())return;
                        if(existing!=null){await SelectMac(null,mac);return;}
                        ui.Address.Text=endpoint;
                        await Start(mac.Device);
                    };
                    results.Children.Add(button);
                }
                if(found.Count>0)
                    Log($"Found {found.Count} Mac(s) on LAN.");
                else if(manual)
                    Log(mdnsOk || zcOk
                        ? "No Macs found yet. Open NearClip on Mac → Add Device… or enter IP:port."
                        : "Discovery failed. Enter the Mac’s IPv4 address and port directly.");
            }

            if(found.Count==0 && !mdnsOk && !zcOk)
                ui.SearchNote.Text="Search unavailable. Enter your Mac’s address below.";
            else
                ui.SearchNote.Text=found.Count==0 ? "On the Mac, open NearClip and choose Add Device…" : "Choose a Mac, then compare the six digits.";
        }catch{if(!IsDisposed)ui.SearchNote.Text="Search unavailable. Enter your Mac’s address below.";}
        finally{
            discovering=false;
            lastDiscoverAt=Environment.TickCount64;
            if(!IsDisposed)ui.Find.IsEnabled=true;
        }
    }
}
