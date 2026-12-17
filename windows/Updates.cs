using System.Diagnostics;
using System.Net.Http;
using Org.BouncyCastle.Crypto.Parameters;
using Org.BouncyCastle.Crypto.Signers;
namespace NearClip;

record ReleaseInfo(string platform,string version,int preview,long size,string sha256)
{
    public string Url=>$"https://github.com/iyk2h/nearclip-releases/releases/download/windows-v{version}-preview{preview}/NearClip.exe";
    public Version Number=>Version.Parse(version);
}

static class Updates
{
    const string Feed="https://raw.githubusercontent.com/iyk2h/nearclip-releases/main/updates/windows.json";
    const string PublicKey="5g0cyfm7/x6KC1mG9WvthMaH1oBQtcbH4G4G1nTrOdw=";
    static readonly HttpClient client=new(){Timeout=TimeSpan.FromMinutes(5)};
    public static readonly Version Current=typeof(Updates).Assembly.GetName().Version!;
    public static bool Signed(byte[] body,byte[] signature)
    {
        var verifier=new Ed25519Signer();
        verifier.Init(false,new Ed25519PublicKeyParameters(Convert.FromBase64String(PublicKey),0));
        verifier.BlockUpdate(body,0,body.Length);
        return signature.Length==64 && verifier.VerifySignature(signature);
    }
    public static ReleaseInfo Parse(byte[] bytes)
    {
        var envelope=JsonNode.Parse(bytes)!;
        var body=envelope.Bytes("payload");
        if(!Signed(body,envelope.Bytes("signature")))throw new CryptographicException();
        var release=JsonSerializer.Deserialize<ReleaseInfo>(body)!;
        if(release.platform!="nearclip-win-x64-v1" || release.Number.ToString(3)!=release.version ||
            release.preview<1 || release.size is <1 or >268435456 || Convert.FromHexString(release.sha256).Length!=32)
            throw new InvalidDataException();
        return release;
    }
    public static async Task<ReleaseInfo> Check()
    {
        for(int attempt=0;;attempt++){
            try{return await ReadFeed();}
            catch(Exception ex) when(attempt<2 && RetryFeed(ex)){
                await Task.Delay(500 << attempt);
            }
        }
    }
    internal static bool RetryFeed(Exception ex)=>ex is OperationCanceledException or IOException
        || ex is HttpRequestException h && (h.StatusCode==null || (int)h.StatusCode is 408 or 429 or >=500);
    static async Task<ReleaseInfo> ReadFeed()
    {
        using var timeout=new CancellationTokenSource(15000);
        using var r=await client.GetAsync(Feed+"?t="+DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            HttpCompletionOption.ResponseHeadersRead,timeout.Token);
        r.EnsureSuccessStatusCode();
        await r.Content.LoadIntoBufferAsync(16384).WaitAsync(timeout.Token);
        return Parse(await r.Content.ReadAsByteArrayAsync(timeout.Token));
    }
    public static async Task Download(ReleaseInfo release,string file,IProgress<int> progress)
    {
        if(release.Number<=Current)throw new InvalidOperationException();
        using var timeout=new CancellationTokenSource(TimeSpan.FromMinutes(5));
        var ct=timeout.Token;
        using var src=await client.GetStreamAsync(release.Url,ct);
        await using var dst=new FileStream(file,FileMode.CreateNew,FileAccess.Write,FileShare.None,65536,true);
        var block=new byte[65536];
        long total=0;
        int last=-1;
        for(int n;(n=await src.ReadAsync(block,ct))>0;){
            total+=n;
            if(total>release.size)throw new CryptographicException();
            await dst.WriteAsync(block.AsMemory(0,n),ct);
            int percent=(int)(total*100/release.size);
            if(percent!=last){last=percent;progress.Report(percent);}
        }
        if(total!=release.size)throw new CryptographicException();
    }
    // Keep the verified file open without write sharing through rename and launch.
    public static void Replace(string target,string staged,string backup,ReleaseInfo release,Action launch)
    {
        using var locked=File.Open(staged,FileMode.Open,FileAccess.Read,FileShare.Read|FileShare.Delete);
        if(locked.Length!=release.size || !CryptographicOperations.FixedTimeEquals(
            SHA256.HashData(locked),Convert.FromHexString(release.sha256)))throw new CryptographicException();
        MoveCurrent(target,backup);
        bool moved=false;
        try{
            File.Move(staged,target);moved=true;
            launch();
        }catch{
            if(moved)File.Move(target,staged);
            File.Move(backup,target);
            throw;
        }
    }
    // Only retry the initial rename. No backup exists and nothing has been launched yet.
    static void MoveCurrent(string exe,string backup)
    {
        for(int attempt=0;;attempt++){
            try { File.Move(exe,backup); return; }
            catch(IOException e) when((e.HResult & 0xffff)==32 && attempt<5){
                Thread.Sleep(100);
            }
        }
    }
    public static void Install(string staged,ReleaseInfo release)
    {
        if(release.Number<=Current)throw new InvalidOperationException();
        string exe=Environment.ProcessPath!;
        var id=Guid.NewGuid().ToString("N");
        Replace(exe,staged,exe+"."+id+".previous",release,()=>{
            using var child=Process.Start(new ProcessStartInfo(exe){UseShellExecute=false,ArgumentList={"--updated",id}})
                ?? throw new IOException();
        });
    }
    public static void Cleanup(string id)
    {
        if(!Guid.TryParseExact(id,"N",out _))return;
        try{File.Delete(Environment.ProcessPath+"."+id+".previous");}catch(IOException){}catch(UnauthorizedAccessException){}
    }
}
