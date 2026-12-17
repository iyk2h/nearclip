using NearClip;
using System.Diagnostics;

var dir = Directory.CreateTempSubdirectory();
using var timeout = new CancellationTokenSource(30000);
var ct = timeout.Token;
using var server = Process.Start(new ProcessStartInfo(args[0]) {
    RedirectStandardOutput = true, ArgumentList = { Path.Combine(dir.FullName,"swift.bin") }
})!;
async Task<int> Port() => int.Parse(await server.StandardOutput.ReadLineAsync(ct) ?? "");
try {
    const string host = "127.0.0.1";
    using var pairing = new Wire();
    var expectedPort = await Port();
    var mac = (await LanSearch.Probe(IPAddress.Loopback,IPAddress.Loopback,ct)).Single();
    if(mac.Port!=expectedPort || mac.Host!=host) throw new InvalidDataException("Discovery mismatch");
    await pairing.Connect(mac.Host,mac.Port,ct);
    var peer = await pairing.Pair(host,(_,digits)=>server.StandardOutput.ReadLine()==digits,ct,mac.Device);
    if(peer.Port!=12345) throw new InvalidDataException("Missing pairing route");
    var port = await Port();
    for(int attempt=0; attempt<2; attempt++){
        using var wire = new Wire();
        await wire.Connect(host,port,ct);
        await wire.Authenticate(peer,0,ct);
        wire.Start(ct);
        string token = Codec.Id();
        foreach(object item in new object[]{
            new{mouse=new{kind="enter",token,side="left",fraction=.5,dx=0,dy=0,flags=0,clicks=1,button=0}},
            new{keyboard=new{token,action="down",keyCode=1,flags=0,isRepeat=false}},
            new{mouse=new{kind="dropFile",token,dx=0,dy=0,flags=0,clicks=1,button=0}}
        }){
            wire.Feature(item);
            var packet = JsonNode.Parse((await wire.Next(ct)).Bytes("data"))!;
            if(!JsonNode.DeepEquals(packet,JsonSerializer.SerializeToNode(item)))throw new InvalidDataException("Input mismatch");
        }
        ulong counter=0;
        foreach(var (type,data) in new[]{
            ("public.utf8-plain-text",Encoding.UTF8.GetBytes("한글 / test")),
            ("public.png",Convert.FromBase64String("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        }){
            counter+=2;
            wire.Send(new(){["kind"]="clip",["clip"]=JsonSerializer.SerializeToNode(new{
                id=Codec.Id(),stamp=new{counter,device=peer.Local},payload=new{type,data}})});
            var result=(await wire.Next(ct))["clip"]!["payload"]!;
            if(result.Str("type")!=type || !data.SequenceEqual(result.Bytes("data")))throw new InvalidDataException("Clipboard mismatch");
        }
        Console.WriteLine($"Session {attempt+1}: input, text and image packets OK");
        if(attempt==0){wire.Dispose();await Task.Delay(500,ct);continue;}
        var bytes=RandomNumberGenerator.GetBytes(345678);
        var src=Path.Combine(dir.FullName,"한글 sample.bin");
        var dst=src+".received";
        File.WriteAllBytes(src,bytes);
        using var transfer=new Transfer(wire.Feature,Console.WriteLine,_=>{});
        transfer.Offer(src);
        while(!File.Exists(dst)){
            var msg=await wire.Next(ct);
            if(msg.Str("kind")=="feature")transfer.Handle(JsonNode.Parse(msg.Bytes("data"))!["file"]!,_=>dst);
        }
        if(!File.ReadAllBytes(dst).SequenceEqual(bytes) || await server.StandardOutput.ReadLineAsync(ct)!="verified")
            throw new InvalidDataException("File mismatch");
        Console.WriteLine("File round trip verified");
    }
}finally{
    if(!server.HasExited)server.Kill();
    server.WaitForExit();
    dir.Delete(true);
}
