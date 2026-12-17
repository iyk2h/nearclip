using System.Buffers.Binary;

namespace NearClip;
static class Checks
{
    static void Require(bool ok){if(!ok)throw new InvalidDataException();}
    static void WriteRecord(MemoryStream ms,string name,ushort type,byte[] rdata)
    {
        ms.Write(MdnsBrowser.EncodeName(name));
        Span<byte> hdr=stackalloc byte[10];
        BinaryPrimitives.WriteUInt16BigEndian(hdr,type);
        BinaryPrimitives.WriteUInt16BigEndian(hdr[2..],1);
        BinaryPrimitives.WriteUInt32BigEndian(hdr[4..],120);
        BinaryPrimitives.WriteUInt16BigEndian(hdr[8..],(ushort)rdata.Length);
        ms.Write(hdr);
        ms.Write(rdata);
    }
    static byte[] BuildSrv(int port,string target)
    {
        var name=MdnsBrowser.EncodeName(target);
        var buf=new byte[6+name.Length];
        BinaryPrimitives.WriteUInt16BigEndian(buf.AsSpan(4,2),(ushort)port);
        name.CopyTo(buf,6);
        return buf;
    }
    public static int Run(bool render)
    {
        try{
            Require(!Home.UpdateBlocked(true,true,false,false,false));
            Require(!Home.UpdateBlocked(false,false,false,false,false));
            Require(Home.UpdateBlocked(true,false,false,false,false)
                && Home.UpdateBlocked(true,true,true,false,false)
                && Home.UpdateBlocked(true,true,false,true,false)
                && Home.UpdateBlocked(true,true,false,false,true));
            Require(Updates.RetryFeed(new IOException()) && Updates.RetryFeed(new TaskCanceledException())
                && !Updates.RetryFeed(new CryptographicException()) && !Updates.RetryFeed(new InvalidDataException()));
            Require(Home.SearchEligible(true,true,false,true) && Home.SearchEligible(true,false,false,false));
            Require(!Home.SearchEligible(false,true,false,true) && !Home.SearchEligible(true,true,true,true)
                && !Home.SearchEligible(true,false,false,true));
            Require(Sharing.CaptureKey(0,20,0x120000)==44 && Sharing.CaptureKey(0,21,0x120000)=='S'
                && Sharing.CaptureKey(0,23,0x130000)=='S');
            Require(Sharing.CaptureKey(0,20,0x160000)==0 && Sharing.CaptureKey(1,20,0x120000)==0
                && Sharing.CaptureKey(0,20,0x100000)==0 && Sharing.CaptureKey(0,22,0x120000)==0);
            foreach(int vk in new[]{44,(int)'S'}){
                var pressed=new HashSet<int>{17,16};
                int captures=0;
                Sharing.Capture(vk,true,true,(k,down)=>{
                    if(down && k==vk){
                        Require(pressed.SetEquals(vk==44 ? new[]{91} : new[]{16,91}));
                        captures++;
                    }
                    if(down)pressed.Add(k);else pressed.Remove(k);
                });
                Require(captures==1 && pressed.SetEquals(new[]{17,16}));
            }
            Require(Sharing.Map(0).SequenceEqual(new[]{17,18,91}));
            Require(Sharing.Map(-1)==Sharing.Map(0) && Sharing.Map(6)==Sharing.Map(0));
            Require(Sharing.Maps.Select(m=>string.Join(",",m)).Distinct().Count()==6);
            foreach(var map in Sharing.Maps)Require(map.Order().SequenceEqual(new[]{17,18,91}));
            var signature=Convert.FromBase64String("acFryKnsZA9CWd/AcXOZeYEu6t7MqKBrcD5TUu+jtWV3VRLzwb530zXKkjkzX1eY4AtF+FtYYPj2esplcTaaAQ==");
            Require(Updates.Signed("NearClip Windows x64 update v1"u8.ToArray(),signature));
            Require(!Updates.Signed("NearClip Windows x64 update v2"u8.ToArray(),signature));
            const string mac="한글 MacBook\u00a0Pro / 🖥 \\u00a0";
            Require(Encoding.UTF8.GetString(Codec.Canon(mac))=="\"한글 MacBook\u00a0Pro \\/ 🖥 \\\\u00a0\"");
            using var stream=typeof(Checks).Assembly.GetManifestResourceStream("vector")!;
            var v=JsonNode.Parse(stream)!;
            using var c=new Cipher(v.Bytes("key"),v["recipient"]!.Deserialize<Hello>()!,v["sender"]!.Deserialize<Hello>()!);
            var b=Convert.FromBase64String(v["frames"]![0]!.GetValue<string>())[4..];
            var bad=b.ToArray();bad[^1]^=1;
            try{c.Open(bad);return 2;}catch(CryptographicException){}
            Require(c.Open(b).Str("kind")=="ready");
            try{c.Open(b);return 3;}catch(InvalidDataException){}
            Require(!Transfer.Safe("../secret") && !Transfer.Safe("NUL.txt") && !Transfer.Safe("file:stream") && Transfer.Safe("사진.png"));
            var dir=Directory.CreateTempSubdirectory();
            try{
                var original=Path.Combine(dir.FullName,"app.exe");
                var stage=original+".download";
                var previous=original+".previous";
                File.WriteAllText(original,"old");
                var sample=new ReleaseInfo("nearclip-win-x64-v1","0.2.0",4,3,Convert.ToHexString(SHA256.HashData("new"u8)));
                File.WriteAllText(stage,"bad");
                try{Updates.Replace(original,stage,previous,sample,()=>{});return 4;}catch(CryptographicException){}
                Require(File.ReadAllText(original)=="old");
                File.WriteAllText(stage,"new");
                try{Updates.Replace(original,stage,previous,sample,()=>throw new IOException());return 5;}catch(IOException){}
                Require(File.ReadAllText(original)=="old");
                using var transientLock=File.Open(original,FileMode.Open,FileAccess.Read,FileShare.Read);
                var unlock=Task.Run(()=>{Thread.Sleep(120);transientLock.Dispose();});
                Updates.Replace(original,stage,previous,sample,()=>{});
                unlock.GetAwaiter().GetResult();
                Require(File.ReadAllText(original)=="new" && File.ReadAllText(previous)=="old");
                var src=Path.Combine(dir.FullName,"test.bin");
                var dest=src+".received";
                var data=RandomNumberGenerator.GetBytes(200003);
                File.WriteAllBytes(src,data);
                foreach(bool corrupt in new[]{true,false}){
                    bool saved=false;
                    var q=new Queue<(bool,JsonNode)>();
                    void Push(bool forward,object o)=>q.Enqueue((forward,JsonSerializer.SerializeToNode(o)!["file"]!));
                    using var a=new Transfer(o=>Push(true,o),_=>{},_=>{});
                    using var z=new Transfer(o=>Push(false,o),_=>{},_=>saved=true);
                    a.Offer(src);
                    while(q.TryDequeue(out var item)){
                        if(corrupt && item.Item2.Str("kind")=="finish")item.Item2["digest"]="AA==";
                        (item.Item1?z:a).Handle(item.Item2,_=>dest);
                    }
                    Require(!a.Busy && !z.Busy && saved!=corrupt && File.Exists(dest)==saved);
                    if(saved)Require(File.ReadAllBytes(dest).SequenceEqual(data));
                    Require(!Directory.EnumerateFiles(dir.FullName,"*.part").Any());
                }
            }finally{dir.Delete(true);}
            var key=RandomNumberGenerator.GetBytes(32);
            Require(ProtectedData.Unprotect(ProtectedData.Protect(key,null,DataProtectionScope.CurrentUser),null,DataProtectionScope.CurrentUser).SequenceEqual(key));
            Require(Desktop.CodeByKey[65]==0);
            Require(Desktop.KeysByCode[55]==91 && Desktop.CodeByKey[91]==55);
            Require(Desktop.KeysByCode[57]==20 && Desktop.CodeByKey[20]==57);
            Require(Desktop.KeysByCode[122]==112 && Desktop.CodeByKey[112]==122);
            Require(Desktop.KeysByCode[111]==123 && Desktop.CodeByKey[123]==111);
            Require(Codec.Group("00112233445566778899AABBCCDDEEFF")=="b81a21ad3033c702");
            var nicIP=IPAddress.Parse("192.168.1.15");var mask=IPAddress.Parse("255.255.255.0");
            Require(LanSearch.BroadcastFor(nicIP,mask)?.ToString()=="192.168.1.255"
                && LanSearch.BroadcastFor(nicIP,IPAddress.Parse("255.255.255.128"))?.ToString()=="192.168.1.127"
                && LanSearch.BroadcastFor(nicIP,IPAddress.Any)==null
                && LanSearch.BroadcastFor(nicIP,IPAddress.Parse("255.255.255.254"))==null
                && LanSearch.BroadcastFor(IPAddress.Loopback,mask)==null);
            Require(LanSearch.OnLink(nicIP,mask,IPAddress.Parse("192.168.1.18")));
            Require(!LanSearch.OnLink(nicIP,mask,nicIP) && !LanSearch.OnLink(nicIP,mask,IPAddress.Parse("192.168.2.18"))
                && !LanSearch.OnLink(nicIP,mask,IPAddress.IPv6Loopback));
            var ranked=MdnsBrowser.RankAddresses([
                IPAddress.Parse("fe80::1"),
                IPAddress.Parse("169.254.9.9"),
                IPAddress.Parse("127.0.0.1"),
                IPAddress.Parse("2001:db8::1"),
                IPAddress.Parse("172.20.10.2")
            ]);
            Require(ranked.Length==4 && ranked[0].Equals(IPAddress.Parse("172.20.10.2")) && ranked[^1].IsIPv6LinkLocal);
            Require(MdnsBrowser.FormatEndpoint("fe80::1",54321)=="[fe80::1]:54321");
            Require(MdnsBrowser.FormatEndpoint("192.168.1.10",54321)=="192.168.1.10:54321");
            byte[] cyclic=new byte[14];
            cyclic[12]=0xC0;cyclic[13]=0x0C;
            Require(MdnsBrowser.ReadName(cyclic,12,out _)==null);
            Require(MdnsBrowser.ReadName(cyclic,13,out _)==null);

            var cache=new DnsCache();
            var pkt=new MemoryStream();
            Span<byte> hdr=stackalloc byte[12];
            BinaryPrimitives.WriteUInt16BigEndian(hdr[2..],0x8400);
            BinaryPrimitives.WriteUInt16BigEndian(hdr[6..],2); // ANCOUNT
            BinaryPrimitives.WriteUInt16BigEndian(hdr[10..],5); // ARCOUNT
            pkt.Write(hdr);
            const string ncSvc="nc-b81a21ad3033c702-11111111-1111-1111-1111-111111111111._nearclip._tcp.local";
            const string pairSvc="pair-한글 MacBook#22222222-2222-2222-2222-222222222222._nearclip._tcp.local";
            WriteRecord(pkt,MdnsBrowser.ServiceType,12,MdnsBrowser.EncodeName(ncSvc));
            WriteRecord(pkt,MdnsBrowser.ServiceType,12,MdnsBrowser.EncodeName(pairSvc));
            WriteRecord(pkt,ncSvc,33,BuildSrv(50000,"MyMac.local"));
            WriteRecord(pkt,pairSvc,33,BuildSrv(54321,"MyMac.local"));
            WriteRecord(pkt,"MyMac.local",1,[169,254,10,20]);
            WriteRecord(pkt,"MyMac.local",1,[192,168,1,42]);
            WriteRecord(pkt,"MyMac.local",28,IPAddress.Parse("fe80::1").GetAddressBytes());
            MdnsBrowser.ParsePacket(pkt.ToArray(),cache);
            var macs=MdnsBrowser.ExtractPairingMacs(cache);
            Require(macs.Count==1 && macs[0].Name=="한글 MacBook" && macs[0].Host=="192.168.1.42" &&
                macs[0].Port==54321 && macs[0].Device==Guid.Parse("22222222-2222-2222-2222-222222222222"));

            var nonce=Guid.NewGuid();
            var sender=new IPEndPoint(IPAddress.Parse("192.168.1.42"),45873);
            byte[] Response(int port)=>Codec.Json(new{nearclip="pair-mac-v1",nonce,device=macs[0].Device,name="한글 MacBook",port});
            var discovered=LanSearch.Parse(Response(54321),sender,nonce);
            Require(discovered?.Device==macs[0].Device && discovered.Host==macs[0].Host && discovered.Port==54321);
            Require(LanSearch.Parse(Response(54321),sender,Guid.NewGuid())==null);
            Require(LanSearch.Parse(Response(0),sender,nonce)==null);
            Require(LanSearch.Parse(Response(65536),sender,nonce)==null);
            Require(LanSearch.Parse([1,2,3],sender,nonce)==null);

            var firstMac=new Peer("localhost",1234,Codec.Id(),Codec.Id(),"Mac",RandomNumberGenerator.GetBytes(32));
            using(var owner=new Form()){
                var packets=new List<JsonNode>();
                var control=new Sharing(owner,firstMac,frame=>packets.Add(JsonNode.Parse(Codec.Json(frame))!),_=>{});
                var desktop=new Rectangle(-1000,0,3000,800);
                var monitor=new Rectangle(-1000,0,1000,800);
                Require(Sharing.Entry(desktop,"left",.5,new Point(-70,92))==new Point(-70,92));
                Require(Sharing.Entry(desktop,"right",1,null)==new Point(1979,799));
                Require(Sharing.Frames([monitor,monitor,Rectangle.Empty]).Length==1);
                Require(Sharing.Frames([monitor])[0][0][0]==-1000);
                control.Enable(true);
                Require(packets.Last()["mouse"]!.Yes("switchAtPointer"));
                control.Receive(new JsonObject{["kind"]="layout",["layout"]=new JsonObject{
                    ["revision"]=1UL,["author"]=firstMac.Remote,["left"]=firstMac.Remote,["right"]=firstMac.Local}},false);
                Require(packets.Last()["mouse"]!["displayFrames"]!.AsArray().Count>0);
                control.Receive(new JsonObject{["kind"]="availability",["enabled"]=true,["keyboardEnabled"]=true},false);
                control.Request();
                foreach(var digit in "345"){
                    packets.Clear();
                    foreach(int vk in new int[]{17,16,digit})control.Key(Desktop.CodeByKey[vk],true);
                    foreach(int vk in new int[]{digit,16,17})control.Key(Desktop.CodeByKey[vk],false);
                    Require(packets.Count==6 && packets[0]["keyboard"]!.Int("keyCode")==59
                        && packets[1]["keyboard"]!.Int("keyCode")==56 && packets[2]["keyboard"]!.Int("flags")==0x60000
                        && packets[2]["keyboard"]!.Int("keyCode")== (digit=='3'?20:digit=='4'?21:23)
                        && packets[3]["keyboard"]!.Str("action")=="up" && packets[5]["keyboard"]!.Int("flags")==0);
                }
                control.Stop();
            }
            var secondMac=firstMac with { Remote=Codec.Id(),Local=Codec.Id(),Key=RandomNumberGenerator.GetBytes(32) };
            var multiple=Home.ReadPeers(Home.ProtectPeers([secondMac,firstMac]));
            Require(multiple.Length==2 && multiple[0].Remote==secondMac.Remote && multiple[1].Key.SequenceEqual(firstMac.Key));
            var legacy=ProtectedData.Protect(Codec.Json(firstMac),null,DataProtectionScope.CurrentUser);
            Require(Home.ReadPeers(legacy).Single().Remote==firstMac.Remote);
            var listener=new TcpListener(IPAddress.Loopback,0);
            listener.Start();
            int loopPort=((IPEndPoint)listener.LocalEndpoint).Port;
            try{
                using var w=new Wire();
                Task.Run(()=>w.Connect("127.0.0.1",loopPort,CancellationToken.None)).GetAwaiter().GetResult();
                Require(w.ConnectedHost=="127.0.0.1");
            }finally{listener.Stop();}
            bool refused=false;
            try{
                using var w2=new Wire();
                Task.Run(()=>w2.Connect("127.0.0.1",loopPort,CancellationToken.None)).GetAwaiter().GetResult();
            }catch(SocketException){refused=true;}
            Require(refused);

            if(render)ScreenChecks.Render();
            using var home=new Home();
            home.CreateControl();
            using var pad=new ControlPad();
            pad.CreateControl();
            return 0;
        }catch(Exception e){File.WriteAllText("smoke-error.txt",e.ToString());return 1;}
    }
}
