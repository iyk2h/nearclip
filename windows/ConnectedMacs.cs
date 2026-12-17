using Microsoft.Win32;
namespace NearClip;

sealed partial class Home
{
    sealed class Companion
    {
        public readonly CancellationTokenSource Stop=new();
        public Wire? Link;
        public Sharing? Input;
    }
    readonly Dictionary<string,Companion> companions=new();
    bool AnyControl => sharing?.Active==true || companions.Values.Any(c=>c.Input?.Active==true);
    bool AllClip=>ui.AllClip.IsChecked==true;
    int Pref(Peer mac,string key){
        try{return (int?)Registry.GetValue(PrefsKey,key+"."+mac.Local,0)??0;}catch{return 0;}
    }
    void StopOther(string id){
        if(!companions.Remove(id,out var c))return;
        c.Input?.Stop(false);c.Stop.Cancel();c.Stop.Dispose();
    }
    void SyncOthers(){
        if(IsDisposed || lifetime.IsCancellationRequested)return;
        foreach(var id in companions.Keys.ToArray())
            if(id==peer?.Remote || !saved.Any(p=>p.Remote==id))StopOther(id);
        foreach(var mac in saved){
            if(mac.Remote==peer?.Remote || companions.ContainsKey(mac.Remote))continue;
            var c=new Companion();companions.Add(mac.Remote,c);_=Maintain(mac,c);
        }
    }
    async Task Maintain(Peer mac,Companion c){
        using var stop=CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token,c.Stop.Token);
        var ct=stop.Token;
        var route=mac;
        try{
            while(!ct.IsCancellationRequested){
                using var link=new Wire();
                try{
                    await link.Connect(route.Host,route.Port,ct,MdnsBrowser.ResolveHostAsync);
                    using var limit=CancellationTokenSource.CreateLinkedTokenSource(ct);
                    limit.CancelAfter(10000);
                    var ready=await link.Authenticate(mac,clock,limit.Token);
                    ct.ThrowIfCancellationRequested();
                    clock=Math.Max(clock,ready["clock"]?.GetValue<ulong>()??0);
                    var features=ready["features"]!.AsArray().Select(x=>x!.GetValue<string>()).ToHashSet();
                    link.Start(ct);c.Link=link;
                    if(features.Contains("mouse-v1") && features.Contains("keyboard-v1")){
                        c.Input=new(this,mac,link.Feature,Log,features.Contains("remote-secure-keyboard-v1")){
                            Mapping=Pref(mac,"Mapping"),BusyElsewhere=()=>AnyControl || transfer?.Busy==true || switching || peer==null};
                        c.Input.Enable(Pref(mac,"InputOn")==1);
                    }
                    while(!ct.IsCancellationRequested){
                        var msg=await link.Next(ct);
                        ct.ThrowIfCancellationRequested();
                        if(msg.Str("kind")=="clip" && AllClip && Pref(mac,"ClipboardOn")==1)Receive(msg["clip"]!,mac);
                        if(msg.Str("kind")!="feature")continue;
                        var packet=JsonNode.Parse(msg.Bytes("data"))!;
                        if(packet["mouse"] is {} m)c.Input?.Receive(m,false);
                        if(packet["keyboard"] is {} k)c.Input?.Receive(k,true);
                        if(packet["file"] is {} f && f.Str("kind")=="offer")link.Feature(new{file=new{kind="cancel",id=f.Str("id")}});
                    }
                }catch(CryptographicException){Log("Could not authenticate a saved Mac. Check its pairing.");return;}
                catch(Exception)when(!ct.IsCancellationRequested){ }
                finally{c.Input?.Stop(false);c.Input=null;c.Link=null;}
                await Task.Delay(5000,ct);
                if(!string.IsNullOrEmpty(mac.Group)){
                    try{if(await MdnsBrowser.FindSyncRouteAsync(mac.Group,mac.Remote,ct) is var (host,port))
                        route=mac with {Host=host,Port=port};}catch(Exception)when(!ct.IsCancellationRequested){}
                }
            }
        }catch(Exception)when(ct.IsCancellationRequested){}
    }
    string listState="";
    void DisplayMacs(){
        var state=string.Join("|",saved.Select(m=>m.Remote+":"+m.Name+":"+(m.Remote==peer?.Remote?"selected":companions.GetValueOrDefault(m.Remote)?.Link!=null?"online":"waiting")));
        if(state==listState)return;
        listState=state;ui.OtherMacs.Children.Clear();
        foreach(var mac in saved.Where(m=>m.Remote!=peer?.Remote)){
            var online=companions.GetValueOrDefault(mac.Remote)?.Link!=null;
            var b=new System.Windows.Controls.Button{Content=mac.Name+(online?" · Connected":" · Reconnecting…"),Margin=new System.Windows.Thickness(0,0,0,6)};
            b.Click+=async(_,_)=>await SelectMac(mac);
            ui.OtherMacs.Children.Add(b);
        }
    }
}
