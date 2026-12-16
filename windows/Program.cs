using System.Runtime.InteropServices;
using System.Drawing.Imaging;
namespace NearClip;

static class Program
{
    [STAThread] static int Main(string[] args)
    {
        ApplicationConfiguration.Initialize();
        if(args.Contains("--self-test"))return Checks.Run();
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
    readonly TextBox address=new(){Width=290,PlaceholderText="192.168.1.20:54321"};
    readonly Button connect=ButtonFor("Pair"),forget=ButtonFor("Forget"),control=ButtonFor("Control Mac"),send=ButtonFor("Send file…"),cancel=ButtonFor("Cancel transfer");
    readonly CheckBox clipboard=new(){Text="Sync new text and images",AutoSize=true},input=new(){Text="Allow mouse and keyboard control",AutoSize=true};
    readonly Label status=new(){Text="Pair your Mac",AutoSize=true,Font=new("Segoe UI",16,FontStyle.Bold)};
    readonly Label drop=new(){Text="Drop one file here to send it to your Mac",Dock=DockStyle.Fill,TextAlign=ContentAlignment.MiddleCenter,
        BackColor=Color.FromArgb(225,244,244),ForeColor=Color.FromArgb(7,87,93),AllowDrop=true};
    readonly TextBox log=new(){ReadOnly=true,Multiline=true,Dock=DockStyle.Fill,Font=new("Consolas",10),ScrollBars=ScrollBars.Vertical,BackColor=Color.FromArgb(26,37,45),ForeColor=Color.LightCyan};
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
    static Button ButtonFor(string name)=>new(){AutoSize=true,Text=name,Padding=new(5,1,5,1)};
    static FlowLayoutPanel Row(params Control[] items)
    {
        var row=new FlowLayoutPanel{AutoSize=true,Dock=DockStyle.Fill};
        row.Controls.AddRange(items);return row;
    }
    public Home()
    {
        Text="NearClip   /   Windows preview 3";
        Font=new("Segoe UI",10);BackColor=Color.White;
        ClientSize=new(740,660);MinimumSize=new(640,600);StartPosition=FormStartPosition.CenterScreen;
        AutoScaleMode=AutoScaleMode.Dpi;
        var box=new TableLayoutPanel{Dock=DockStyle.Fill,Padding=new(18),ColumnCount=1,AutoScroll=true};
        box.ColumnStyles.Add(new(SizeType.Percent,100));
        void Add(Control c,SizeType size=SizeType.AutoSize,float height=0){
            int row=box.RowCount++;box.RowStyles.Add(new(size,height));box.Controls.Add(c,0,row);
        }
        Add(Row(status,update)); update.Click+=async(_,_)=>await UpdateApp();
        Add(new Label{AutoSize=true,Padding=new(0,8,0,8),Text="Mac → Pair Another Mac… → Can't see your Mac?  Use its IP and port.\r\nConfirm the same six digits on both screens. This replaces the Mac’s current pairing."});
        Add(Row(address,connect,forget));
        Add(Row(clipboard,input));
        Add(Row(control,send,cancel));
        var place=new Label{Text="Drop here, then click a target on Mac",Dock=DockStyle.Fill,AllowDrop=true,
            TextAlign=ContentAlignment.MiddleCenter,BackColor=Color.AliceBlue,ForeColor=Color.MidnightBlue};
        var zones=new TableLayoutPanel{ColumnCount=2,Dock=DockStyle.Fill};
        zones.ColumnStyles.Add(new(SizeType.Percent,50));zones.ColumnStyles.Add(new(SizeType.Percent,50));
        zones.Controls.Add(drop);zones.Controls.Add(place);
        Add(zones,SizeType.Absolute,76);
        place.DragEnter+=(_,e)=>e.Effect=canPlace && input.Checked && transfer is {Busy:false} &&
            sharing is {Active:false} && e.Data?.GetDataPresent(DataFormats.FileDrop)==true?DragDropEffects.Copy:DragDropEffects.None;
        place.DragDrop+=(_,e)=>{
            if(e.Data?.GetData(DataFormats.FileDrop) is string[] {Length:1} items && File.Exists(items[0]) &&
                Encoding.UTF8.GetByteCount(Path.GetFileName(items[0]))<=255 && transfer is {Busy:false}){
                Activate();control.Focus();sharing?.Request(items[0]);
            }else Log("Choose one file with a shorter name.");
        };
        var file=ButtonFor("Drag received file from here");file.Enabled=false;
        var copy=ButtonFor("Copy log");
        var notices=ButtonFor("Licenses");
        notices.Click+=(_,_)=>{
            using var reader=new StreamReader(typeof(Home).Assembly.GetManifestResourceStream("licenses")!);
            using var dialog=new Form{Text="Third-party licenses",Size=new(700,480)};
            dialog.Controls.Add(new TextBox{Multiline=true,ReadOnly=true,Dock=DockStyle.Fill,ScrollBars=ScrollBars.Vertical,Text=reader.ReadToEnd()});
            dialog.ShowDialog(this);
        };
        Add(Row(file,copy,notices));
        Add(log,SizeType.Percent,100);
        Controls.Add(box);
        connect.Click+=async(_,_)=>{if(running!=null)running.Cancel();else await Start();};
        forget.Click+=(_,_)=>{
            if(running!=null || MessageBox.Show("Forget the Mac on this PC?","NearClip",MessageBoxButtons.YesNo)!=DialogResult.Yes)return;
            try{File.Delete(path);peer=null;clock=lastStamp=0;address.Clear();Idle();}catch{Log("Could not delete pairing.");}
        };
        input.CheckedChanged+=(_,_)=>sharing?.Enable(input.Checked);
        clipboard.CheckedChanged+=(_,_)=>{seq=GetClipboardSequenceNumber();Log(clipboard.Checked?"Clipboard sync on. Copy a new item.":"Clipboard sync off.");};
        control.Click+=(_,_)=>{if(sharing?.Active==true)sharing.Stop();else sharing?.Request();};
        cancel.Click+=(_,_)=>transfer?.Cancel();
        send.Click+=(_,_)=>{
            using var dialog=new OpenFileDialog();
            if(dialog.ShowDialog(this)==DialogResult.OK)transfer?.Offer(dialog.FileName);
        };
        drop.DragEnter+=(_,e)=>e.Effect=transfer is {Busy:false} && e.Data?.GetDataPresent(DataFormats.FileDrop)==true?DragDropEffects.Copy:DragDropEffects.None;
        drop.DragDrop+=(_,e)=>{
            if(e.Data?.GetData(DataFormats.FileDrop) is string[] {Length:1} files)transfer?.Offer(files[0]);
            else Log("Drop one file at a time.");
        };
        file.MouseDown+=(_,e)=>{if(e.Button==MouseButtons.Left && File.Exists(received))
            file.DoDragDrop(new DataObject(DataFormats.FileDrop,new[]{received}),DragDropEffects.Copy);};
        copy.Click+=(_,_)=>{try{Clipboard.SetText(log.Text);seq=GetClipboardSequenceNumber();}catch{Log("Clipboard busy.");}};
        timer.Tick+=(_,_)=>{
            file.Enabled=File.Exists(received);
            cancel.Enabled=transfer?.Busy==true;
            control.Text=sharing?.Active==true?"Return control":"Control Mac";
            sharing?.Tick();
            if(wire==null)return;
            if(Environment.TickCount64-ping>5000){wire.Send(new(){["kind"]="ping"});ping=Environment.TickCount64;}
            if(clipboard.Checked && seq!=GetClipboardSequenceNumber())Publish();
        };
        FormClosing+=(_,_)=>{timer.Stop();sharing?.Stop();running?.Cancel();transfer?.Dispose();wire?.Dispose();};
        Shown+=async(_,_)=>{
            timer.Start();
            if(File.Exists(path))try{
                peer=JsonSerializer.Deserialize<Peer>(ProtectedData.Unprotect(File.ReadAllBytes(path),null,DataProtectionScope.CurrentUser));
            }catch{Log("Cannot read saved pairing. Pair again.");}
            Idle();
            if(peer!=null)await Start();else Log("Ready. Enter the address shown on your Mac. Invitations expire after two minutes.");
        };
    }
    void Idle()
    {
        status.Text=peer==null?"Pair your Mac":"Disconnected";
        address.Enabled=peer==null;
        if(peer!=null)address.Text=$"{peer.Host}:{peer.Port}";
        forget.Enabled=peer!=null;connect.Text=peer==null?"Pair":"Reconnect";
        clipboard.Enabled=input.Enabled=control.Enabled=send.Enabled=false;
    }
    void Log(string message)
    {
        if(IsDisposed)return;
        if(log.TextLength>24000)log.Clear();
        log.AppendText($"{DateTime.Now:HH:mm:ss.fff}  {message}\r\n");
    }
    static string Explain(Exception e)=>e switch{
        CryptographicException=>"Authentication failed. Check the pairing.",
        SocketException {SocketErrorCode: SocketError.NoData or SocketError.HostNotFound or SocketError.TryAgain} =>
            "Windows cannot resolve this name. Enter the Mac’s IPv4 address and pairing port, e.g. 192.168.1.20:54321.",
        SocketException {SocketErrorCode: SocketError.ConnectionRefused} =>
            "Port closed. Open pairing on the Mac and check the latest port.",
        SocketException s=>"Network error · "+s.SocketErrorCode+". Check the address and LAN.",
        OperationCanceledException=>"Canceled or timed out.",
        IOException=>"Connection closed or file unavailable.",
        _=>"Stopped · "+e.GetType().Name
    };
    async Task Start()
    {
        using var lifetime=new CancellationTokenSource();
        running=lifetime;var ct=lifetime.Token;
        forget.Enabled=address.Enabled=false;connect.Text="Disconnect";
        try{
            if(peer==null){
                if(!Uri.TryCreate("tcp://"+address.Text.Trim(),UriKind.Absolute,out var u) || u.Port is <1 or >65535 || u.UserInfo.Length>0){
                    Log("Use a host name or IP followed by the port, e.g. 192.168.1.20:54321.");return;
                }
                status.Text="Pairing…";Log("Connecting to the pairing address…");
                using var first=new Wire();
                using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);limit.CancelAfter(120000);
                var host=u.DnsSafeHost;
                await first.Connect(host,u.Port,limit.Token);
                Log("Verifying the Mac’s key…");
                var result=await first.Pair(host,(_,digits)=>{
                    Log("Compare both screens. Confirm only if the numbers match.");
                    return MessageBox.Show(this,$"Does the Mac show {digits[..3]}  {digits[3..]}?\n\nConfirm on both devices.","Pair Mac",MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)==DialogResult.Yes;
                },limit.Token);
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                File.WriteAllBytes(path,ProtectedData.Protect(Codec.Json(result),null,DataProtectionScope.CurrentUser));
                peer=result;Log("Paired. The key is protected by your Windows account.");
                await Task.Delay(900,ct);
            }
            int failures=0;
            while(!ct.IsCancellationRequested){
                using var link=new Wire();
                try{
                    status.Text="Connecting…";Log("Opening encrypted session…");
                    await link.Connect(peer.Host,peer.Port,ct);
                    using var timeout=CancellationTokenSource.CreateLinkedTokenSource(ct);timeout.CancelAfter(10000);
                    var ready=await link.Authenticate(peer,clock,timeout.Token);
                    clock=Math.Max(clock,ready["clock"]?.GetValue<ulong>()??0);
                    var features=ready["features"]!.AsArray().Select(x=>x!.GetValue<string>()).ToHashSet();
                    link.Start(ct);wire=link;failures=0;
                    status.Text="Connected  ·  "+peer.Name;Log("Authenticated. Choose what to share.");
                    clipboard.Enabled=true;
                    if(features.Contains("files-v1")){
                        transfer=new(link.Feature,Log,p=>received=p);send.Enabled=true;
                    }
                    if(features.Contains("mouse-v1") && features.Contains("keyboard-v1")){
                        sharing=new(this,peer,link.Feature,Log);
                        canPlace=features.Contains("finder-drag-v1");
                        sharing.OnDrop=(file,id)=>transfer?.Offer(file,id);
                        input.Enabled=control.Enabled=true;sharing.Enable(false);
                    }
                    while(!ct.IsCancellationRequested){
                        var msg=await link.Next(ct);
                        ct.ThrowIfCancellationRequested();
                        if(msg.Str("kind")=="clip")Receive(msg["clip"]!);
                        if(msg.Str("kind")!="feature")continue;
                        var packet=JsonNode.Parse(msg.Bytes("data"))!;
                        if(packet["file"] is {} f)transfer?.Handle(f,Choose);
                        if(packet["mouse"] is {} m)sharing?.Receive(m,false);
                        if(packet["keyboard"] is {} k)sharing?.Receive(k,true);
                    }
                }catch(Exception e)when(!ct.IsCancellationRequested){
                    Log(Explain(e));if(e is CryptographicException || ++failures>=5)break;
                }finally{
                    sharing?.Stop(false);sharing=null;transfer?.Dispose();transfer=null;wire=null;
                    clipboard.Checked=input.Checked=false;
                    clipboard.Enabled=input.Enabled=control.Enabled=send.Enabled=false;
                }
                status.Text="Reconnecting…";await Task.Delay(2000,ct);
            }
        }catch(Exception e){Log(ct.IsCancellationRequested?"Disconnected.":Explain(e));}
        finally{running=null;if(!IsDisposed)Idle();}
    }
    string? Choose(string name)
    {
        sharing?.Stop();
        using var dlg=new SaveFileDialog{FileName=name,Title="Receive from Mac · Choose a new filename",AddExtension=false};
        if(dlg.ShowDialog(this)!=DialogResult.OK)return null;
        if(!File.Exists(dlg.FileName))return dlg.FileName;
        Log("File already exists. Choose a new name.");return null;
    }
    const int Limit=20*1024*1024;
    void Publish()
    {
        try{
            var n=GetClipboardSequenceNumber();
            var obj=Clipboard.GetDataObject();
            if(obj==null)return;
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
            wire!.Send(new(){["kind"]="clip",["clip"]=JsonSerializer.SerializeToNode(new{
                id=Codec.Id(),stamp=new{counter=clock,device=lastDevice},payload=new{type,data}})});
            Log(type=="public.png"?"Queued image.":"Queued text.");
        }catch{seq=GetClipboardSequenceNumber();Log("Could not read the clipboard.");}
    }
    void Receive(JsonNode msg)
    {
        var stamp=msg["stamp"]!;var device=stamp.Str("device");var count=stamp["counter"]!.GetValue<ulong>();
        if(device!=peer!.Remote || count>=long.MaxValue)throw new InvalidDataException();
        clock=Math.Max(clock,count);
        if(!clipboard.Checked || count<lastStamp || count==lastStamp && string.CompareOrdinal(device,lastDevice)<=0)return;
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
            Log(payload.Str("type")=="public.png"?"Received image.":"Received text.");
        }catch{Log("Could not update the Windows clipboard.");}
    }
}
