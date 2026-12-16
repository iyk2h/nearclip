namespace NearClip;

sealed class Transfer(Action<object> send, Action<string> log, Action<string> saved) : IDisposable
{
    const long Limit=2L*1024*1024*1024;
    FileStream? stream;
    string? partial,destination,id;
    long size,offset;
    int last=-1,window=1;
    bool outgoing,accepted,finished;
    IncrementalHash? hash;
    readonly Queue<long> pending=new();
    public bool Busy=>id!=null;
    public void Offer(string path,string? dropId=null)
    {
        if(Busy){ log("A transfer is already active."); return; }
        try{
            stream=File.OpenRead(path);
            size=stream.Length;
            if(size>Limit || Encoding.UTF8.GetByteCount(Path.GetFileName(path))>255) throw new InvalidDataException();
            outgoing=true;
            id=dropId??Codec.Id();
            hash=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            send(new{file=new{kind="offer",id,name=Path.GetFileName(path),size}});
            log("Waiting for the Mac to accept the file.");
        }catch{ Dispose(); log("Choose a readable file up to 2 GiB."); }
    }
    void Progress()
    {
        int tenth=(int)(offset*10/Math.Max(size,1));
        if(tenth!=last){last=tenth; log($"{(outgoing?"Sent":"Received")} {10*tenth}%");}
    }
    void Pump()
    {
        while(stream!.Position<size && pending.Count<window){
            long pos=stream.Position;
            var bytes=new byte[Math.Min(49152,size-pos)];
            stream.ReadExactly(bytes);
            hash!.AppendData(bytes);
            pending.Enqueue(stream.Position);
            send(new{file=new{kind="chunk",id,offset=pos,bytes}});
        }
        if(pending.Count==0 && !finished){
            finished=true;
            send(new{file=new{kind="finish",id,digest=hash!.GetHashAndReset()}});
        }
    }
    public void Handle(JsonNode f,Func<string,string?> choose)
    {
        var key=f.Str("id");
        if(!Guid.TryParseExact(key,"D",out _)) throw new InvalidDataException();
        var kind=f.Str("kind");
        if(kind=="offer" && Busy){send(new{file=new{kind="cancel",id=key}});return;}
        if(kind!="offer" && key!=id)return;
        try{
            switch(kind){
                case "offer":
                    id=key;
                    size=f["size"]!.GetValue<long>();
                    var name=f.Str("name");
                    if(size<0 || size>Limit || !Safe(name))throw new InvalidDataException();
                    destination=choose(name);
                    if(destination==null){Cancel();return;}
                    partial=Path.Combine(Path.GetDirectoryName(destination)!,Guid.NewGuid()+".part");
                    stream=new(partial,FileMode.CreateNew,FileAccess.Write,FileShare.None);
                    hash=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
                    send(new{file=new{kind="accept",id,chunkWindow=3}});
                    break;
                case "accept" when outgoing && !accepted:
                    window=Math.Clamp(f.Int("chunkWindow"),1,3);accepted=true;Pump();break;
                case "ack" when outgoing && pending.Count>0:
                    offset=pending.Dequeue();
                    if(f["offset"]!.GetValue<long>()!=offset)throw new InvalidDataException();
                    Progress();Pump();break;
                case "chunk" when !outgoing:
                    var bytes=f.Bytes("bytes");
                    if(f["offset"]!.GetValue<long>()!=offset || bytes.Length is <1 or >49152 ||
                        offset+bytes.Length>size)throw new InvalidDataException();
                    stream!.Write(bytes);hash!.AppendData(bytes);offset+=bytes.Length;
                    send(new{file=new{kind="ack",id,offset}});Progress();break;
                case "finish" when !outgoing:
                    if(offset!=size || !hash!.GetHashAndReset().SequenceEqual(f.Bytes("digest")))throw new InvalidDataException();
                    stream!.Dispose();
                    try{ File.WriteAllText(partial!+":Zone.Identifier","[ZoneTransfer]\r\nZoneId=3\r\n"); }catch{}
                    File.Move(partial!,destination!,false);
                    partial=null;
                    send(new{file=new{kind="complete",id}});
                    saved(destination!);
                    log("SHA-256 verified. File saved.");Dispose();break;
                case "complete" when outgoing && finished:
                    log("The Mac verified and saved the file.");Dispose();break;
                case "cancel": Dispose();log("The Mac canceled the transfer.");break;
                default: throw new InvalidDataException();
            }
        }catch{ Cancel();log("Transfer failed. Check the destination and available space."); }
    }
    public static bool Safe(string n)=>n.Length is >0 and <=240 && n.IndexOfAny(Path.GetInvalidFileNameChars())<0 &&
        !n.Any(char.IsControl) && n.TrimEnd(' ','.')==n && !n.Any(c=>c is >= '\u202a' and <= '\u202e') &&
        !System.Text.RegularExpressions.Regex.IsMatch(n,@"^(CON|NUL|PRN|AUX|COM\d|LPT\d) *(\.|$)",System.Text.RegularExpressions.RegexOptions.IgnoreCase);
    public void Cancel()
    {
        if(Busy)send(new{file=new{kind="cancel",id}});
        Dispose();
    }
    public void Dispose()
    {
        stream?.Dispose();stream=null;
        if(partial!=null)try{File.Delete(partial);}catch{}
        hash?.Dispose();hash=null;id=partial=destination=null;
        outgoing=accepted=finished=false;offset=0;last=-1;pending.Clear();
    }
}
