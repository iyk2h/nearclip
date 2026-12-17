using System.Runtime.InteropServices;
namespace NearClip;

static class Desktop
{
    [StructLayout(LayoutKind.Sequential)]
    struct Mouse { public int x,y,data,flags,time; public UIntPtr extra; }
    [StructLayout(LayoutKind.Sequential)]
    struct Key { public ushort vk,scan; public int flags,time; public UIntPtr extra; }
    [StructLayout(LayoutKind.Explicit)]
    struct Union { [FieldOffset(0)]public Mouse mouse; [FieldOffset(0)]public Key key; }
    [StructLayout(LayoutKind.Sequential)]
    struct Input { public int type; public Union data; }
    [DllImport("user32.dll")]static extern uint SendInput(uint n,ref Input input,int size);
    static bool Post(Input i)=>SendInput(1,ref i,Marshal.SizeOf<Input>())==1;
    public static bool Press(int key,bool down)=>Post(new(){type=1,data=new(){key=new(){
        vk=(ushort)key,flags=(down?0:2)|(key is >=33 and <=46 or 91 or 92?1:0)}}});
    public static bool MouseEvent(int flags,int data=0)=>Post(new(){data=new(){mouse=new(){flags=flags,data=data}}});
    public static readonly Dictionary<int,int> KeysByCode=new(){
        [0]='A',[1]='S',[2]='D',[3]='F',[4]='H',[5]='G',[6]='Z',[7]='X',[8]='C',[9]='V',
        [11]='B',[12]='Q',[13]='W',[14]='E',[15]='R',[16]='Y',[17]='T',[18]='1',[19]='2',
        [20]='3',[21]='4',[22]='6',[23]='5',[24]=187,[25]='9',[26]='7',[27]=189,[28]='8',
        [29]='0',[30]=221,[31]='O',[32]='U',[33]=219,[34]='I',[35]='P',[36]=13,[37]='L',
        [38]='J',[39]=222,[40]='K',[41]=186,[42]=220,[43]=188,[44]=191,[45]='N',[46]='M',
        [47]=190,[48]=9,[49]=32,[50]=192,[51]=8,[53]=27,
        [54]=92,[55]=91,[56]=16,[57]=20,[58]=18,[59]=17,
        [96]=116,[97]=117,[98]=118,[99]=114,[100]=119,[101]=120,[103]=122,[109]=121,[111]=123,
        [115]=36,[116]=33,[117]=46,[118]=115,[119]=35,[120]=113,[121]=34,[122]=112,
        [123]=37,[124]=39,[125]=40,[126]=38
    };
    public static readonly Dictionary<int,int> CodeByKey=KeysByCode.ToDictionary(x=>x.Value,x=>x.Key);
}

sealed class ControlPad : Form
{
    public Action<string,int,int,int>? Motion;
    public Action<int,bool>? Stroke;
    public bool Placing;
    readonly System.Windows.Forms.Timer moveTimer=new(){Interval=8};
    int pendingDx,pendingDy;
    long lastMoveSent;
    public ControlPad()
    {
        Text="Controlling Mac    ·    Esc to return";
        Size=new(500,200);StartPosition=FormStartPosition.CenterParent;
        BackColor=Color.FromArgb(23,43,50);ForeColor=Color.White;
        ShowInTaskbar=false;
        moveTimer.Tick+=(_,_)=>FlushMotion();
        Deactivate+=(_,_)=>Close();
        Shown+=(_,_)=>{Cursor.Hide();Cursor.Position=Center;};
        FormClosed+=(_,_)=>{moveTimer.Stop();moveTimer.Dispose();pendingDx=pendingDy=0;Cursor.Show();};
        MouseMove+=(_,e)=>{
            var c=Center;
            var pt=PointToScreen(e.Location);
            if(pt==c)return;
            pendingDx+=pt.X-c.X;pendingDy+=pt.Y-c.Y;
            if(Visible) Cursor.Position=c;
            if(Environment.TickCount64-lastMoveSent>=8) FlushMotion();
            else if(!moveTimer.Enabled) moveTimer.Start();
        };
        MouseDown+=(_,e)=>Button(e,"down");
        MouseUp+=(_,e)=>Button(e,"up");
        MouseWheel+=(_,e)=>{FlushMotion();Motion?.Invoke("scroll",0,e.Delta/2,0);};
    }
    void FlushMotion()
    {
        moveTimer.Stop();
        if(pendingDx==0 && pendingDy==0)return;
        int dx=pendingDx,dy=pendingDy;
        pendingDx=pendingDy=0;
        lastMoveSent=Environment.TickCount64;
        Motion?.Invoke("move",dx,dy,0);
    }
    void Button(MouseEventArgs e,string action){FlushMotion();Motion?.Invoke(action,0,0,e.Button==MouseButtons.Left?0:e.Button==MouseButtons.Right?1:2);}
    Point Center=>PointToScreen(new(ClientSize.Width/2,ClientSize.Height/2));
    protected override void OnPaint(PaintEventArgs e)=>TextRenderer.DrawText(e.Graphics,
        Placing?"Click once to drop on the Mac. Esc cancels.":"Controlling your Mac\r\nCtrl+Shift+3 / 4 / 5 captures the Mac screen with default keys.\r\nEsc returns to Windows.",Font,ClientRectangle,ForeColor,
        TextFormatFlags.HorizontalCenter|TextFormatFlags.VerticalCenter);
    protected override bool ProcessKeyPreview(ref Message m)=>ForwardKey(ref m)||base.ProcessKeyPreview(ref m);
    bool ForwardKey(ref Message m)
    {
        if(m.Msg is not (256 or 257 or 260 or 261))return false;
        int vk=(int)m.WParam;
        if(vk==27){Close();return true;}
        if(Desktop.CodeByKey.TryGetValue(vk,out var code)){FlushMotion();Stroke?.Invoke(code,m.Msg is 256 or 260);}
        return true;
    }
    protected override bool ProcessCmdKey(ref Message m,Keys keyData)=>ForwardKey(ref m)||base.ProcessCmdKey(ref m,keyData);
    protected override void WndProc(ref Message m){if(!ForwardKey(ref m))base.WndProc(ref m);}
}

sealed class Sharing(Form owner,Peer peer,Action<object> send,Action<string> log,bool allowSecureKeyboard=false)
{
    bool enabled,remote,receiving,secure;
    public Func<bool>? BusyElsewhere;
    public int Mapping {get;set;}
    // Incoming Command, Option and Control. Keep each destination unique.
    public static readonly int[][] Maps=[[17,18,91],[91,18,17],[17,91,18],[91,17,18],[18,91,17],[18,17,91]];
    public static int[] Map(int index)=>Maps[index>=0 && index<Maps.Length?index:0];
    readonly HashSet<int> captureKeys=new();
    internal static int CaptureKey(int mapping,int code,int modifiers) =>
        mapping==0 && (modifiers & 0x1e0000)==0x120000
            ? code switch {20=>44,21 or 23=>'S',_=>0} : 0;
    internal static void Capture(int vk,bool ctrl,bool shift,Action<int,bool> set){
        // Command is already held as Ctrl. Restore the actual held state after the Windows chord.
        set(17,false);set(16,vk=='S');
        set(91,true);set(vk,true);set(vk,false);set(91,false);
        set(16,shift);set(17,ctrl);
    }
    string? token,placing;
    public Action<string,string>? OnDrop;
    bool waitingDrop,fromMac;
    long pendingSince;
    string edge="left",macSide="left";
    ulong? layoutRevision;
    public bool MacLeft=>macSide=="left";
    public bool Ready=>enabled && remote && !secure;
    public bool CanSwap=>!Active && layoutRevision < ulong.MaxValue-101;
    internal static int[][][] Frames(IEnumerable<Rectangle> screens) => screens
        .Where(r=>r.Width is >=16 and <=65536 && r.Height is >=16 and <=65536 &&
            Math.Abs((long)r.X)<=524288 && Math.Abs((long)r.Y)<=524288)
        .Distinct().Take(16).Select(r=>new[]{new[]{r.X,r.Y},new[]{r.Width,r.Height}}).ToArray();
    void PublishDisplays(object layout){
        var frames=Frames(Screen.AllScreens.Select(s=>s.Bounds));
        if(frames.Length>0)send(new{mouse=new{kind="layout",dx=0,dy=0,button=0,clicks=1,flags=0,layout,displayFrames=frames}});
    }
    internal static Point Entry(Rectangle r,string side,double fraction,Point? cursor){
        if(cursor.HasValue && r.Contains(cursor.Value))return cursor.Value;
        return new Point(side=="left"?r.Left+20:r.Right-21,r.Top+(int)(Math.Clamp(fraction,0,1)*Math.Max(1,r.Height-1)));
    }
    public void SwapScreens(){
        if(!CanSwap)return;
        macSide=MacLeft?"right":"left";
        layoutRevision++;
        var layout=new {revision=layoutRevision,author=peer.Local,left=MacLeft?peer.Remote:peer.Local,
            right=MacLeft?peer.Local:peer.Remote};
        PublishDisplays(layout);
    }
    long heard,beat;
    double x,y,scrollX,scrollY;
    ControlPad? pad;
    readonly HashSet<int> held=new(),buttons=new(),outKeys=new();
    int flags;
    public bool Active=>token!=null;
    public void Enable(bool on)
    {
        if(!on)Stop();
        enabled=on;
        Mouse("availability");
        log(on?"Input enabled for this connection.":"Input off.");
    }
    void Mouse(string kind,string? action=null,int dx=0,int dy=0,int button=0,string? session=null)
    {
        var m=new JsonObject{["kind"]=kind,["token"]=session??token,["dx"]=Math.Clamp(dx,-4096,4096),
            ["dy"]=Math.Clamp(dy,-4096,4096),["button"]=button,["clicks"]=1,["flags"]=flags,["action"]=action};
        if(kind=="availability"){m["enabled"]=enabled;m["keyboardEnabled"]=enabled;m["switchAtPointer"]=true;}
        if(kind=="enter"){m["side"]=macSide=="right"?"left":"right";m["fraction"]=0.5;if(placing!=null)m["draggedFileName"]=Path.GetFileName(placing);}
        send(new{mouse=m});
    }
    public void Request(string? path=null)
    {
        if(BusyElsewhere?.Invoke()==true || !enabled || !remote || secure){log("Enable Mouse & Keyboard on both devices and exit secure input.");return;}
        if(Active)return;
        heard=Environment.TickCount64;
        placing=path;token=Codec.Id();Mouse("enter");log("Requesting Mac control…");
    }
    public void Stop(bool notify=true)
    {
        if(!Active)return;
        if(notify)Mouse("leave");
        token=placing=null;receiving=fromMac=waitingDrop=false;
        scrollX=scrollY=0;
        foreach(int k in held) Desktop.Press(k,false);
        foreach(int b in buttons) Desktop.MouseEvent(4<<(2*b));
        held.Clear();captureKeys.Clear();buttons.Clear();outKeys.Clear();flags=0;
        var p=pad;pad=null;
        if(p?.Visible==true)p.Close();
        log("Control returned.");
    }
    public void Tick()
    {
        if(!Active)return;
        var now=Environment.TickCount64;
        if(waitingDrop && now-pendingSince>4000){log("No drop confirmation. Retry with Send file.");Stop();return;}
        if(now-heard>2400){log("Input heartbeat timed out.");Stop();}
        else if(now-beat>400){beat=now;Mouse("heartbeat");}
    }
    internal void Key(int code,bool down)
    {
        if(!Active || receiving || secure || placing!=null)return;
        var repeat=down && !outKeys.Add(code);
        if(!down && !outKeys.Remove(code))return;
        int mask=code switch{54 or 55=>0x100000,56 or 60=>0x20000,57=>0x10000,58 or 61=>0x80000,59 or 62=>0x40000,_=>0};
        flags=down?flags|mask:flags&~mask;
        if(mask!=0 && repeat)return;
        send(new{keyboard=new{token,keyCode=code,action=mask!=0?"modifiers":down?"down":"up",flags,isRepeat=repeat}});
    }
    public void Receive(JsonNode p,bool key)
    {
        var kind=p.Str("kind");
        if(!key && kind=="layout"){
            var map=p["layout"];
            if(map==null || map["revision"]?.GetValue<ulong>() is not ulong revision || revision<layoutRevision)return;
            var left=map.Str("left");var right=map.Str("right");
            if(!(left==peer.Remote && right==peer.Local || left==peer.Local && right==peer.Remote))return;
            if(revision>=ulong.MaxValue-100 || (map.Str("author")!=peer.Local && map.Str("author")!=peer.Remote))return;
            layoutRevision=revision;macSide=left==peer.Remote?"left":"right";
            PublishDisplays(new {revision,author=map.Str("author"),left,right});return;
        }
        if(!key && kind=="availability"){
            bool activeSecure=p.Yes("secureInputActive");
            remote=p.Yes("enabled") && p.Yes("keyboardEnabled");
            secure=activeSecure && !(allowSecureKeyboard || p.Yes("acceptsBrowserKeyboard"));
            if(!remote || secure)Stop();
            log(secure?"Mac secure input active.":activeSecure?"Mac secure input active (remote typing allowed).":remote?"Mac input ready.":"Mac input off.");return;
        }
        string t=p.Str("token");
        if(!Guid.TryParseExact(t,"D",out _))return;
        if(!key && kind=="enter"){
            if(Active || BusyElsewhere?.Invoke()==true || !enabled || !remote || secure){
                Mouse("deny",session:t);return;
            }
            fromMac=p["draggedFileName"]!=null;
            if(fromMac)log("Finder file at pointer. Release to choose where to save.");
            token=t;receiving=true;heard=Environment.TickCount64;
            edge=p.Str("side");
            var r=SystemInformation.VirtualScreen;
            var atPointer=p.Yes("switchAtPointer") && !fromMac;
            var point=Entry(r,edge,p["fraction"]?.GetValue<double>()??.5,atPointer?Cursor.Position:null);
            x=point.X;y=point.Y;
            Cursor.Position=new((int)x,(int)y);
            Mouse("accepted");log("Mac controls Windows. Move back through the entry edge to return.");return;
        }
        if(t!=token || !enabled)return;
        heard=Environment.TickCount64;
        if(kind is "leave" or "deny"){Stop(false);return;}
        if(kind=="accepted" && !receiving && pad==null){
            if(!owner.ContainsFocus){Stop();return;}
            pad=new(){Placing=placing!=null,Motion=(a,u,v,b)=>{
                if(waitingDrop)return;
                if(placing==null || a=="move"){Mouse("input",a,u,v,b);return;}
                if(a=="up" && b==0){
                    waitingDrop=true;pendingSince=Environment.TickCount64;
                    Mouse("dropFile");log("Checking Mac drop target…");
                }
            },Stroke=Key};
            pad.FormClosed+=(_,_)=>{pad=null;Stop();};
            pad.Show(owner);log("Controlling Mac. Esc returns control.");return;
        }
        if(kind=="dropFile" && receiving && fromMac){
            fromMac=false;Mouse("dropReady");return;
        }
        if(kind=="dropReady" && !receiving && waitingDrop && placing!=null){
            OnDrop?.Invoke(placing,t);
            placing=null;waitingDrop=false;
            if(pad!=null){pad.Placing=false;pad.Invalidate();}
            return;
        }
        if(!receiving)return;
        if(key){
            int c=p.Int("keyCode"),f=p.Int("flags");
            if(captureKeys.Contains(c)){
                if(p.Str("action")=="up")captureKeys.Remove(c);
                return;
            }
            int capture=CaptureKey(Mapping,c,f);
            if(capture!=0 && p.Str("action")=="down" && !p.Yes("isRepeat") && !held.Contains(capture)
                && !held.Contains(91) && !held.Contains(18)){
                captureKeys.Add(c);Capture(capture,held.Contains(17),held.Contains(16),Set);return;
            }
            if(p.Str("action")=="modifiers"){
                var map=Map(Mapping);
                Set(16,(f&0x20000)!=0);Set(map[0],(f&0x100000)!=0);Set(map[1],(f&0x80000)!=0);
                Set(map[2],(f&0x40000)!=0);Set(20,(f&0x10000)!=0);
            }else if(Desktop.KeysByCode.TryGetValue(c,out int vk) && vk is not (16 or 17 or 18 or 20 or 91 or 92))
                Set(vk,p.Str("action")=="down");
            return;
        }
        if(kind!="input")return;
        double dx=p["dx"]!.GetValue<double>(),dy=p["dy"]!.GetValue<double>();
        int b=p.Int("button");
        if(b is <0 or >2 || Math.Abs(dx)>4096 || Math.Abs(dy)>4096)return;
        switch(p.Str("action")){
            case "move":
                var r=SystemInformation.VirtualScreen;
                x=Math.Clamp(x+dx,r.Left,r.Right-1);y=Math.Clamp(y+dy,r.Top,r.Bottom-1);
                Cursor.Position=new((int)x,(int)y);
                if(buttons.Count==0 && (edge=="left"?x<=r.Left && dx<0:x>=r.Right-1 && dx>0))Stop();
                break;
            case "down": if(buttons.Add(b))Desktop.MouseEvent(2<<(2*b));break;
            case "up": if(buttons.Remove(b))Desktop.MouseEvent(4<<(2*b));break;
            case "scroll":
                scrollY+=dy*12.0;
                int wy=(int)Math.Truncate(scrollY);
                if(wy!=0){scrollY-=wy;Desktop.MouseEvent(2048,wy);}
                scrollX+=dx*12.0;
                int wx=(int)Math.Truncate(scrollX);
                if(wx!=0){scrollX-=wx;Desktop.MouseEvent(4096,wx);}
                break;
        }
    }
    void Set(int k,bool down)
    {
        if(!Active)return;
        if(down){if(!held.Add(k) && k is 16 or 17 or 18 or 20 or 91)return;}
        else if(!held.Remove(k))return;
        if(!Desktop.Press(k,down)){log("Windows rejected input.");Stop();}
    }
}
