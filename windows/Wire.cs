global using System.Text;
global using System.Text.Json;
global using System.Text.Json.Nodes;
global using System.Security.Cryptography;
global using System.Net;
global using System.Net.Sockets;
using System.Buffers.Binary;
using System.Threading.Channels;
using Org.BouncyCastle.Crypto.Parameters;

namespace NearClip;

record Hello(string device, string name, byte[] nonce, int? syncPort = null, int version = 1)
{
    public static Hello New(string id) => new(id, Environment.MachineName, RandomNumberGenerator.GetBytes(32));
    public void Check(string local)
    {
        if (!Guid.TryParseExact(device,"D",out _) || device==local || version!=1 ||
            nonce.Length!=32 || string.IsNullOrWhiteSpace(name) || Encoding.UTF8.GetByteCount(name)>320)
            throw new InvalidDataException();
    }
}
record Reveal(Hello hello, byte[] publicKey);
record Peer(string Host, int Port, string Local, string Remote, string Name, byte[] Key, string? Group = null);

static class Codec
{
    // Swift JSONEncoder.sortedKeys also escapes slashes in base64 and host names.
    static readonly JsonSerializerOptions options = new() {
        Encoder=System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        DefaultIgnoreCondition=System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull
    };
    public static byte[] Json(object v) => JsonSerializer.SerializeToUtf8Bytes(v, options);
    public static byte[] Canon(object v)
    {
        // Foundation writes Unicode directly, even NBSP in "MacBook Pro".
        // Consume escaped backslashes first so literal \u sequences stay literal.
        var json=System.Text.RegularExpressions.Regex.Replace(JsonSerializer.Serialize(v,options),
            @"\\\\|\\u([0-9a-fA-F]{4})", m=>{
                if(!m.Groups[1].Success)return m.Value;
                var ch=(char)Convert.ToInt32(m.Groups[1].Value,16);
                return ch<' ' ? m.Value.ToLowerInvariant() : ch.ToString();
            });
        return Encoding.UTF8.GetBytes(json.Replace("/",@"\/"));
    }
    public static byte[] Derive(byte[] key,byte[] salt,string info,int n=32) =>
        HKDF.DeriveKey(HashAlgorithmName.SHA256,key,n,salt,Encoding.UTF8.GetBytes(info));
    public static string Group(string codeHex) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes("NearClip discovery v1:"+codeHex))[..8]).ToLowerInvariant();
    public static byte[] Salt(string label,Hello a,Hello b,object first,object second)
    {
        if (string.CompareOrdinal(a.device,b.device)>0) (first,second)=(second,first);
        return SHA256.HashData([.. Encoding.UTF8.GetBytes(label),.. Canon(first),.. Canon(second)]);
    }
    public static string Id() => Guid.NewGuid().ToString().ToUpperInvariant();
    public static string Str(this JsonNode n,string k) => n[k]?.GetValue<string>() ?? "";
    public static byte[] Bytes(this JsonNode n,string k) => Convert.FromBase64String(n.Str(k));
    public static bool Yes(this JsonNode n,string k) => n[k]?.GetValue<bool>()==true;
    public static int Int(this JsonNode n,string k) => n[k]?.GetValue<int>()??0;
}

sealed class Cipher : IDisposable
{
    readonly AesGcm tx,rx;
    ulong sent,received;
    public Cipher(byte[] key, Hello local, Hello remote)
    {
        remote.Check(local.device);
        var s=Codec.Salt("NearClip session v1",local,remote,local,remote);
        AesGcm For(Hello h) => new(Codec.Derive(key,s,"NearClip sender:"+h.device),16);
        tx=For(local); rx=For(remote);
    }
    public byte[] Seal(JsonObject msg)
    {
        msg["sequence"]=++sent;
        var plain=Codec.Json(msg);
        var b=new byte[plain.Length+28];
        RandomNumberGenerator.Fill(b.AsSpan(0,12));
        tx.Encrypt(b.AsSpan(0,12),plain,b.AsSpan(12,plain.Length),b.AsSpan(b.Length-16));
        return b;
    }
    public JsonNode Open(byte[] b)
    {
        if (b.Length<29) throw new InvalidDataException();
        byte[] plain=new byte[b.Length-28];
        rx.Decrypt(b.AsSpan(0,12),b.AsSpan(12,plain.Length),b.AsSpan(b.Length-16),plain);
        var msg=JsonNode.Parse(plain)!;
        if (msg["sequence"]?.GetValue<ulong>()!=received+1) throw new InvalidDataException();
        received++;
        return msg;
    }
    public void Dispose() { tx.Dispose(); rx.Dispose(); }
}

sealed class Wire : IDisposable
{
    TcpClient tcp=new(){NoDelay=true};
    readonly Channel<JsonObject> queue=Channel.CreateBounded<JsonObject>(256);
    Cipher? cipher;
    Task? writer;
    public string? ConnectedHost { get; private set; }
    static Task<IPAddress[]> DefaultResolve(string host,CancellationToken ct) =>
        Dns.GetHostAddressesAsync(host,ct);
    public async Task Connect(string host,int port,CancellationToken ct,Func<string,CancellationToken,Task<IPAddress[]>>? resolve=null)
    {
        ct.ThrowIfCancellationRequested();
        using var timer=CancellationTokenSource.CreateLinkedTokenSource(ct);
        timer.CancelAfter(8000);
        var clean=host.Trim().Trim('[',']');
        IPAddress[] list;
        if(IPAddress.TryParse(clean,out var literal))
            list=[literal.IsIPv4MappedToIPv6 ? literal.MapToIPv4() : literal];
        else
            list=await (resolve ?? DefaultResolve)(clean,timer.Token).ConfigureAwait(false);
        list=list.Select(a=>a.IsIPv4MappedToIPv6 ? a.MapToIPv4() : a)
            .OrderBy(a=>a.AddressFamily==AddressFamily.InterNetwork?0:a.IsIPv6LinkLocal?2:1)
            .Distinct()
            .Take(6)
            .ToArray();
        if(list.Length==0)
            throw new SocketException((int)SocketError.HostNotFound);

        using var race=CancellationTokenSource.CreateLinkedTokenSource(timer.Token);
        var tcs=new TaskCompletionSource<(TcpClient Client,IPAddress Addr)>(TaskCreationOptions.RunContinuationsAsynchronously);
        var errors=new List<SocketException>();
        int remaining=list.Length;
        var attempts=new List<Task>(list.Length);
        for(int i=0;i<list.Length;i++)
        {
            int index=i;
            var ip=list[index];
            attempts.Add(Task.Run(async ()=>{
                TcpClient? candidate=null;
                try{
                    if(index>0) await Task.Delay(index*250,race.Token).ConfigureAwait(false);
                    candidate=new TcpClient(ip.AddressFamily){NoDelay=true};
                    await candidate.ConnectAsync(ip,port,race.Token).ConfigureAwait(false);
                    if(tcs.TrySetResult((candidate,ip))){
                        candidate=null;
                        race.Cancel();
                    }
                }catch(SocketException se){
                    lock(errors) errors.Add(se);
                }catch(OperationCanceledException){
                }catch(ObjectDisposedException){
                }finally{
                    if(candidate!=null) try{candidate.Dispose();}catch{}
                    if(Interlocked.Decrement(ref remaining)==0 && !tcs.Task.IsCompleted)
                        tcs.TrySetCanceled();
                }
            }));
        }

        (TcpClient Client,IPAddress Addr)? winner=null;
        try{
            winner=await tcs.Task.ConfigureAwait(false);
        }catch(TaskCanceledException){
        }finally{
            await Task.WhenAll(attempts).ConfigureAwait(false);
        }

        if(winner is not {} hit){
            ct.ThrowIfCancellationRequested();
            if(errors.Count>0 && !timer.IsCancellationRequested){
                throw errors.FirstOrDefault(e=>e.SocketErrorCode==SocketError.ConnectionRefused) ?? errors[0];
            }
            if(timer.IsCancellationRequested)
                throw new TimeoutException($"Connection to {clean}:{port} timed out.");
            throw new SocketException((int)SocketError.HostNotFound);
        }

        var old=tcp;
        tcp=hit.Client;
        old.Dispose();
        ConnectedHost=hit.Addr.ToString();
    }
    async Task Write(byte[] body,CancellationToken ct)
    {
        if(body.Length<=4096){
            var frame=new byte[4+body.Length];
            BinaryPrimitives.WriteInt32BigEndian(frame,body.Length);
            body.CopyTo(frame,4);
            await tcp.GetStream().WriteAsync(frame,ct).ConfigureAwait(false);
            return;
        }
        var header=new byte[4];
        BinaryPrimitives.WriteInt32BigEndian(header,body.Length);
        await tcp.GetStream().WriteAsync(header,ct).ConfigureAwait(false);
        await tcp.GetStream().WriteAsync(body,ct).ConfigureAwait(false);
    }
    async Task<byte[]> Read(CancellationToken ct,int max=4096)
    {
        var header=new byte[4];
        await tcp.GetStream().ReadExactlyAsync(header,ct).ConfigureAwait(false);
        var n=BinaryPrimitives.ReadInt32BigEndian(header);
        if(n<1 || n>max) throw new InvalidDataException();
        var b=new byte[n];
        await tcp.GetStream().ReadExactlyAsync(b,ct).ConfigureAwait(false);
        return b;
    }
    public async Task<Peer> Pair(string host,Func<string,string,bool> confirm,CancellationToken ct,Guid? expected=null)
    {
        var key=new X25519PrivateKeyParameters(new Org.BouncyCastle.Security.SecureRandom());
        var a=new Reveal(Hello.New(Codec.Id()),key.GeneratePublicKey().GetEncoded());
        var raw=Codec.Canon(a);
        await Write(Codec.Json(new{version=1,hash=SHA256.HashData(raw)}),ct);
        var commit=JsonNode.Parse(await Read(ct))!;
        if(commit.Int("version")!=1) throw new InvalidDataException();
        await Write(raw,ct);
        var b=JsonSerializer.Deserialize<Reveal>(await Read(ct))!;
        b.hello.Check(a.hello.device);
        if(expected.HasValue && Guid.Parse(b.hello.device)!=expected.Value)throw new CryptographicException();
        if(b.publicKey.Length!=32 || !CryptographicOperations.FixedTimeEquals(
            commit.Bytes("hash"),SHA256.HashData(Codec.Canon(b)))) throw new CryptographicException();
        if(b.hello.syncPort is not (>=1 and <=65535)) throw new InvalidDataException("No transfer port");
        var shared=new byte[32];
        key.GenerateSecret(new X25519PublicKeyParameters(b.publicKey,0),shared,0);
        var salt=Codec.Salt("NearClip numeric pairing v1",a.hello,b.hello,a,b);
        var digits=BinaryPrimitives.ReadUInt32BigEndian(Codec.Derive(shared,salt,"human comparison only",4))%1000000;
        var codeHex=Convert.ToHexString(Codec.Derive(shared,salt,"persistent pairing secret",16));
        var secret=SHA256.HashData(Encoding.UTF8.GetBytes("NearClip pairing v1:"+codeHex));
        CryptographicOperations.ZeroMemory(shared);
        if(!confirm(b.hello.name,digits.ToString("D6"))) throw new OperationCanceledException();
        using var c=new Cipher(secret,a.hello,b.hello);
        await Write(c.Seal(new(){["kind"]="pair-confirm"}),ct);
        if(c.Open(await Read(ct)).Str("kind")!="pair-confirm") throw new InvalidDataException();
        return new(ConnectedHost??host,b.hello.syncPort.Value,a.hello.device,b.hello.device,b.hello.name,secret,Codec.Group(codeHex));
    }
    public async Task<JsonNode> Authenticate(Peer peer,ulong clock,CancellationToken ct)
    {
        var me=Hello.New(peer.Local);
        await Write(Codec.Json(me),ct);
        var other=JsonSerializer.Deserialize<Hello>(await Read(ct))!;
        if(other.device!=peer.Remote) throw new CryptographicException();
        cipher=new(peer.Key,me,other);
        await Write(cipher.Seal(new(){["kind"]="ready",["clock"]=clock,
            ["features"]=new JsonArray("windows-keys-v1","files-v1","mouse-v1","keyboard-v1","finder-drag-v1","browser-keyboard-v1","remote-secure-keyboard-v1")}),ct);
        var ready=cipher.Open(await Read(ct,16384));
        if(ready.Str("kind")!="ready") throw new InvalidDataException();
        return ready;
    }
    public void Start(CancellationToken ct) => writer=Task.Run(async ()=>{
        try {
            await foreach(var msg in queue.Reader.ReadAllAsync(ct)) await Write(cipher!.Seal(msg),ct);
        } catch { tcp.Dispose(); }
    });
    public void Send(JsonObject msg)
    {
        if(!queue.Writer.TryWrite(msg)) tcp.Dispose();
    }
    public void Feature(object packet) => Send(new(){["kind"]="feature",["data"]=Convert.ToBase64String(Codec.Json(packet))});
    public async Task<JsonNode> Next(CancellationToken ct)
    {
        using var timeout=CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(35000);
        var b=await Read(timeout.Token,30*1024*1024).ConfigureAwait(false);
        return cipher!.Open(b);
    }
    public void Dispose()
    {
        queue.Writer.TryComplete();
        tcp.Dispose();
        if(writer==null) cipher?.Dispose();
        else _=writer.ContinueWith(_=>cipher?.Dispose());
    }
}
