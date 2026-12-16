namespace NearClip;
static class Checks
{
    static void Require(bool ok){if(!ok)throw new InvalidDataException();}
    public static int Run(bool render)
    {
        try{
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
                Updates.Replace(original,stage,previous,sample,()=>{});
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
            if(render)ScreenChecks.Render();
            using var home=new Home();
            home.CreateControl();
            using var pad=new ControlPad();
            pad.CreateControl();
            return 0;
        }catch(Exception e){File.WriteAllText("smoke-error.txt",e.ToString());return 1;}
    }
}
