global using System.IO;
using System.Runtime.InteropServices;
using System.Drawing.Imaging;
namespace NearClip;

static class Program
{
    [STAThread] static int Main(string[] args)
    {
        ApplicationConfiguration.Initialize();
        if(args.Contains("--self-test"))return Checks.Run(args.Contains("--render"));
        using var mutex=new Mutex(true,@"Local\NearClipWindows",out var first);
        if(!first && args is ["--updated",_]){
            try{first=mutex.WaitOne(15000);}catch(AbandonedMutexException){first=true;}
        }
        if(!first){ MessageBox.Show("NearClip is already running.");return 0; }
        if(args is ["--updated",var id]) Updates.Cleanup(id);
        Application.Run(new Home());return 0;
    }
}

sealed partial class Home : Form
{
    [DllImport("user32.dll")]static extern uint GetClipboardSequenceNumber();
    static readonly string path=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"NearClip","pair.dat");
    readonly Dashboard ui=new();
    readonly System.Windows.Forms.Timer timer=new(){Interval=100};
    Peer? peer;
    Wire? wire;
    Transfer? transfer;
    Sharing? sharing;
    CancellationTokenSource? running;
    ulong clock,lastStamp;
    string lastDevice="";
    uint seq;
    long ping;
    bool canPlace;
    string? received;
    void Idle()
    {
        state=peer==null?"Pair your Mac":"Disconnected";
        ui.Address.IsEnabled=peer==null;
        if(peer!=null)ui.Address.Text=MdnsBrowser.FormatEndpoint(peer.Host,peer.Port);
        ui.Forget.IsEnabled=peer!=null;ui.Session.Content="Reconnect";ui.Pair.Content="Pair";
        ui.ClipboardSwitch.IsEnabled=ui.InputSwitch.IsEnabled=ui.ControlMac.IsEnabled=ui.Send.IsEnabled=false;
    }
    void Log(string message)
    {
        if(IsDisposed)return;
        ActivityNote(message);
        if(ui.History.Text.Length>24000)ui.History.Clear();
        ui.History.AppendText($"{DateTime.Now:HH:mm:ss.fff}  {message}\r\n");
    }
    static string Explain(Exception e)=>e switch{
        CryptographicException=>"Authentication failed. Check the pairing.",
        SocketException {SocketErrorCode: SocketError.NoData or SocketError.HostNotFound or SocketError.TryAgain} =>
            "Windows cannot resolve this name. Enter the Mac’s IPv4 address and pairing port, e.g. 192.168.1.20:54321.",
        SocketException {SocketErrorCode: SocketError.ConnectionRefused} =>
            "Port closed. Open pairing on the Mac and check the latest port.",
        SocketException s=>"Network error · "+s.SocketErrorCode+". Check the address and LAN.",
        TimeoutException=>"Connection timed out. Use the Mac’s LAN IPv4 address and latest pairing port, and allow NearClip in Windows Firewall.",
        OperationCanceledException=>"Canceled.",
        IOException=>"Connection closed or file unavailable.",
        _=>"Stopped · "+e.GetType().Name
    };
    Peer[] saved=[];
    bool switching,storeUnreadable;
    static Peer[] DecodePeers(byte[] data)
    {
        var peers = data.Length>0 && data[0]=='[' ? JsonSerializer.Deserialize<Peer[]>(data)
            : new[]{JsonSerializer.Deserialize<Peer>(data)!};
        if(peers==null || peers.Length>64 || peers.Any(p=>p==null || !Guid.TryParse(p.Remote,out _) ||
            !Guid.TryParse(p.Local,out _) || p.Key.Length!=32 || p.Port is <1 or >65535) ||
            peers.Select(p=>p.Remote).Distinct(StringComparer.OrdinalIgnoreCase).Count()!=peers.Length)
            throw new InvalidDataException();
        return peers;
    }
    internal static Peer[] ReadPeers(byte[] data)=>DecodePeers(ProtectedData.Unprotect(data,null,DataProtectionScope.CurrentUser));
    internal static byte[] ProtectPeers(Peer[] peers)=>ProtectedData.Protect(Codec.Json(peers),null,DataProtectionScope.CurrentUser);
    void SavePeer(Peer value)=>SaveList([value,..saved.Where(p=>!string.Equals(p.Remote,value.Remote,StringComparison.OrdinalIgnoreCase))]);
    void SaveList(Peer[] values)
    {
        if(storeUnreadable || values.Length>64)throw new InvalidDataException();
        if(values.Length==0){File.Delete(path);saved=[];return;}
        var secret=ProtectPeers(values);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var tmp=path+"."+Guid.NewGuid().ToString("N")+".tmp";
        try {
            File.WriteAllBytes(tmp,secret);
            File.Move(tmp,path,true);
            saved=values;
        } finally {
            try { File.Delete(tmp); } catch(IOException){} catch(UnauthorizedAccessException){}
        }
    }
    async Task SelectMac(Peer? next, DiscoveredMac? invitation=null)
    {
        if(switching || transfer?.Busy==true || AnyControl || (running!=null && peer==null)){
            Log("Finish pairing or return control and finish transfers first.");return;
        }
        switching=true;
        try{
            var old=running;
            old?.Cancel();
            while(old!=null && running==old && !IsDisposed)await Task.Delay(20);
            if(IsDisposed || lifetime.IsCancellationRequested)return;
            if(next!=null)SavePeer(next);
            peer=next;SyncOthers();lastStamp=0;lastDevice="";received=null;
            seq=GetClipboardSequenceNumber();ui.Address.Clear();
            Idle();RefreshUI();
        }catch{Log("Could not change the selected Mac.");return;}
        finally{switching=false;}
        if(next==null){
            Reveal(false);
            if(invitation==null)await Discover(true);
            else{
                ui.Address.Text=MdnsBrowser.FormatEndpoint(invitation.Host,invitation.Port);
                await Start(invitation.Device);
            }
        }
        else await Start();
    }
    async Task Start(Guid? expected=null)
    {
        if(switching || running!=null)return;
        using var lifetime=new CancellationTokenSource();
        running=lifetime;var ct=lifetime.Token;
        ui.Forget.IsEnabled=ui.Address.IsEnabled=false;ui.Session.Content="Disconnect";ui.Pair.Content="Cancel";
        try{
            if(peer==null){
                if(storeUnreadable){Log("Cannot read saved devices. Restart NearClip before pairing.");return;}
                var raw=ui.Address.Text.Trim();
                if(raw.StartsWith("tcp://",StringComparison.OrdinalIgnoreCase)) raw=raw[6..];
                if(!Uri.TryCreate("tcp://"+raw,UriKind.Absolute,out var u) || u.Port is <1 or >65535 || u.UserInfo.Length>0){
                    Log("Use a host name or IP followed by the port, e.g. 192.168.1.20:54321.");return;
                }
                state="Pairing…";Log("Connecting to the pairing address…");
                using var first=new Wire();
                using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);limit.CancelAfter(120000);
                var host=u.DnsSafeHost;
                await first.Connect(host,u.Port,limit.Token,MdnsBrowser.ResolveHostAsync);
                Log("Verifying the Mac’s key…");
                var result=await first.Pair(host,(_,digits)=>{
                    Log("Compare both screens. Confirm only if the numbers match.");
                    return MessageBox.Show(this,$"Does the Mac show {digits[..3]}  {digits[3..]}?\n\nPair and enable mouse and keyboard sharing with this Mac? You can turn it off at any time.","Pair Mac",MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)==DialogResult.Yes;
                },limit.Token,expected);
                ct.ThrowIfCancellationRequested();
                SavePeer(result);
                peer=result;Save("InputOn",1);SyncOthers();Log("Paired. The key is protected by your Windows account.");
                await Task.Delay(900,ct);
            }
            Peer? candidate=null;
            int failures=0;
            while(!ct.IsCancellationRequested){
                using var link=new Wire();
                try{
                    state="Connecting…";Log("Opening encrypted session…");
                    var route=candidate??peer;
                    candidate=null;
                    await link.Connect(route.Host,route.Port,ct,MdnsBrowser.ResolveHostAsync);
                    using var timeout=CancellationTokenSource.CreateLinkedTokenSource(ct);timeout.CancelAfter(10000);
                    var ready=await link.Authenticate(peer,clock,timeout.Token);
                    clock=Math.Max(clock,ready["clock"]?.GetValue<ulong>()??0);
                    var features=ready["features"]!.AsArray().Select(x=>x!.GetValue<string>()).ToHashSet();
                    ct.ThrowIfCancellationRequested();
                    if(route!=peer){
                        // Discovery is only a hint. Commit it after authenticated ready.
                        SavePeer(route);
                        peer=route;
                        ui.Address.Text=MdnsBrowser.FormatEndpoint(peer.Host,peer.Port);
                        Log("Verified the Mac at its new address.");
                    }
                    link.Start(ct);wire=link;failures=0;
                    state="Connected";Log("Authenticated. Choose what to share.");
                    restoring=true;
                    try{
                        ui.ClipboardSwitch.IsEnabled=true;
                        if(LoadPref("ClipboardOn")==1)ui.ClipboardSwitch.IsChecked=true;
                        if(features.Contains("files-v1")){
                            transfer=new(link.Feature,message=>{ui.FileNote.Text=message;Log(message);},p=>received=p);ui.Send.IsEnabled=true;
                        }
                        if(features.Contains("mouse-v1") && features.Contains("keyboard-v1")){
                            sharing=new(this,peer,link.Feature,Log,features.Contains("remote-secure-keyboard-v1"));
                            canPlace=features.Contains("finder-drag-v1");
                            sharing.BusyElsewhere=()=>AnyControl;
                            sharing.Mapping=LoadPref("Mapping");
                            sharing.OnDrop=(file,id)=>transfer?.Offer(file,id);
                            ui.InputSwitch.IsEnabled=ui.ControlMac.IsEnabled=true;
                            if(LoadPref("InputOn")==1)ui.InputSwitch.IsChecked=true;
                            else sharing.Enable(false);
                        }
                    }finally{restoring=false;}
                    while(!ct.IsCancellationRequested){
                        var msg=await link.Next(ct);
                        ct.ThrowIfCancellationRequested();
                        if(msg.Str("kind")=="clip")Receive(msg["clip"]!,peer);
                        if(msg.Str("kind")!="feature")continue;
                        var packet=JsonNode.Parse(msg.Bytes("data"))!;
                        if(packet["file"] is {} f)transfer?.Handle(f,Choose);
                        if(packet["mouse"] is {} m)sharing?.Receive(m,false);
                        if(packet["keyboard"] is {} k)sharing?.Receive(k,true);
                    }
                }catch(Exception e)when(!ct.IsCancellationRequested){
                    Log(e is IOException ? "Mac connection closed. Reconnecting…" : Explain(e));
                    if(e is CryptographicException)break;
                    failures=Math.Min(5,failures+1);
                    if(e is SocketException or TimeoutException or IOException && !string.IsNullOrEmpty(peer.Group)){
                        try{
                            var updated=await MdnsBrowser.FindSyncRouteAsync(peer.Group,peer.Remote,ct);
                            if(updated is var (newHost,newPort) && (newHost!=peer.Host || newPort!=peer.Port)){
                                candidate=peer with {Host=newHost,Port=newPort};
                                Log("Checking a new address for the paired Mac…");
                            }
                        }catch(Exception ex)when(!ct.IsCancellationRequested){
                            Log("mDNS lookup error · "+ex.GetType().Name);
                        }
                    }
                }finally{
                    restoring=true;
                    try{
                        sharing?.Stop(false);sharing=null;transfer?.Dispose();transfer=null;wire=null;
                        ui.ClipboardSwitch.IsChecked=ui.InputSwitch.IsChecked=false;
                        ui.ClipboardSwitch.IsEnabled=ui.InputSwitch.IsEnabled=ui.ControlMac.IsEnabled=ui.Send.IsEnabled=false;
                    }finally{restoring=false;}
                }
                state="Reconnecting…";await Task.Delay(Math.Min(15000,500<<failures),ct);
            }
        }catch(Exception e){Log(ct.IsCancellationRequested?"Disconnected.":Explain(e));}
        finally{running=null;if(!IsDisposed){Idle();RefreshUI();}}
    }
    string? Choose(string name)
    {
        sharing?.Stop();
        using var dlg=new SaveFileDialog{FileName=name,Title="Receive from Mac · Choose a new filename",AddExtension=false};
        if(dlg.ShowDialog(this)!=DialogResult.OK)return null;
        if(!File.Exists(dlg.FileName))return dlg.FileName;
        Log("File already exists. Choose a new name.");return null;
    }
    readonly Queue<string> recent=new();
    bool Remember(string id){
        if(recent.Contains(id,StringComparer.OrdinalIgnoreCase))return false;
        if(recent.Count>=256)recent.Dequeue();
        recent.Enqueue(id);return true;
    }
    void Distribute(string id,string type,byte[] data,Peer? source){
        void Push(Peer target,Wire link){
            if(target.Remote==source?.Remote)return;
            link.Send(new(){["kind"]="clip",["clip"]=JsonSerializer.SerializeToNode(new{
                id,stamp=new{counter=clock,device=target.Local},payload=new{type,data}})});
        }
        if(peer!=null && wire!=null)Push(peer,wire);
        if(AllClip)foreach(var mac in saved)
            if(companions.GetValueOrDefault(mac.Remote)?.Link is Wire link && Pref(mac,"ClipboardOn")==1)Push(mac,link);
    }
    const int Limit=20*1024*1024;
    void Publish()
    {
        try{
            var n=GetClipboardSequenceNumber();
            var obj=Clipboard.GetDataObject();
            if(obj==null){seq=n;return;}
            if(obj.GetFormats().Any(k=>k is "FileDrop" or "ExcludeClipboardContentFromMonitorProcessing" or "CanIncludeInClipboardHistory" or "CanUploadToCloudClipboard" || k.Contains("Password",StringComparison.OrdinalIgnoreCase))){seq=n;return;}
            byte[] data;string type;
            if(Clipboard.ContainsImage()){
                using var image=Clipboard.GetImage();if(image==null)return;
                using var ms=new MemoryStream();image.Save(ms,ImageFormat.Png);data=ms.ToArray();type="public.png";
            }else if(Clipboard.ContainsText()){data=Encoding.UTF8.GetBytes(Clipboard.GetText());type="public.utf8-plain-text";}
            else{seq=n;return;}
            if(n!=GetClipboardSequenceNumber())return;
            seq=n;
            if(data.Length is 0 or >Limit){Log("Skipped clipboard item. Limit is 20 MiB.");return;}
            lastStamp=++clock;lastDevice=peer!.Local;
            var id=Codec.Id();Remember(id);Distribute(id,type,data,null);
            Log(type=="public.png"?"Queued image.":"Queued text.");
        }catch{seq=GetClipboardSequenceNumber();Log("Could not read the clipboard.");}
    }
    void Receive(JsonNode msg,Peer source)
    {
        var stamp=msg["stamp"]!;var device=stamp.Str("device");var count=stamp["counter"]!.GetValue<ulong>();
        if(device!=source.Remote || count>=long.MaxValue)throw new InvalidDataException();
        clock=Math.Max(clock,count);
        if(ui.ClipboardSwitch.IsChecked!=true || count<lastStamp || count==lastStamp && string.CompareOrdinal(device,lastDevice)<=0)return;
        var id=msg.Str("id");
        if(!Guid.TryParse(id,out _) || !Remember(id))return;
        var payload=msg["payload"]!;var data=payload.Bytes("data");
        if(data.Length is 0 or >Limit)return;
        try{
            if(payload.Str("type")=="public.utf8-plain-text")Clipboard.SetText(new UTF8Encoding(false,true).GetString(data));
            else if(payload.Str("type")=="public.png"){
                if(data.Length<24 || !data.AsSpan(0,8).SequenceEqual(new byte[]{137,80,78,71,13,10,26,10}) ||
                    (long)System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan(16))*
                    System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan(20)) is <=0 or >40000000)return;
                using var ms=new MemoryStream(data);using var image=new Bitmap(ms);Clipboard.SetImage(image);
            }else return;
            seq=GetClipboardSequenceNumber();lastStamp=count;lastDevice=device;
            if(AllClip)Distribute(id,payload.Str("type"),data,source);
            Log(payload.Str("type")=="public.png"?"Received image.":"Received text.");
        }catch{Log("Could not update the Windows clipboard.");}
    }
}
