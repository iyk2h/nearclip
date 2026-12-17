using System.Buffers.Binary;
using System.Net;
using System.Net.NetworkInformation;
using System.Text;

namespace NearClip;

record DiscoveredMac(string Name, string Host, int Port, Guid Device, string? RawHost = null);

sealed class DnsCache
{
    readonly object gate = new();
    readonly HashSet<string> ptrs = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, (string Target, int Port)> srvs = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, List<IPAddress>> addrs = new(StringComparer.OrdinalIgnoreCase);

    public void AddPtr(string service, string instance)
    {
        if (!service.Equals(MdnsBrowser.ServiceType, StringComparison.OrdinalIgnoreCase) || string.IsNullOrWhiteSpace(instance))
            return;
        lock (gate) ptrs.Add(instance);
    }

    public void SetSrv(string name, string target, int port)
    {
        if (string.IsNullOrWhiteSpace(name) || string.IsNullOrWhiteSpace(target) || port is < 1 or > 65535)
            return;
        lock (gate) srvs[name] = (target, port);
    }

    public void AddAddr(string host, IPAddress ip)
    {
        if (string.IsNullOrWhiteSpace(host))
            return;
        lock (gate)
        {
            if (!addrs.TryGetValue(host, out var list))
                addrs[host] = list = new();
            if (!list.Contains(ip))
                list.Add(ip);
        }
    }

    public List<string> GetPtrs() { lock (gate) return [.. ptrs]; }

    public bool TryGetSrv(string name, out (string Target, int Port) srv)
    {
        lock (gate) return srvs.TryGetValue(name, out srv);
    }

    public IPAddress[] GetAddrs(string host)
    {
        lock (gate) return addrs.TryGetValue(host, out var list) ? [.. list] : [];
    }
}

static class MdnsBrowser
{
    public const string ServiceType = "_nearclip._tcp.local";
    static readonly IPEndPoint MulticastEndpoint = new(IPAddress.Parse("224.0.0.251"), 5353);

    public static byte[] EncodeName(string name)
    {
        var trimmed = name.Trim().TrimEnd('.');
        if (trimmed.Length == 0)
            return [0];
        var ms = new MemoryStream();
        foreach (var label in trimmed.Split('.'))
        {
            var bytes = Encoding.UTF8.GetBytes(label);
            if (bytes.Length is 0 or > 63)
                throw new ArgumentException("Invalid DNS label", nameof(name));
            ms.WriteByte((byte)bytes.Length);
            ms.Write(bytes);
        }
        ms.WriteByte(0);
        return ms.ToArray();
    }

    public static byte[] BuildQuery(string name, ushort qtype, ushort id)
    {
        var qname = EncodeName(name);
        var buf = new byte[12 + qname.Length + 4];
        BinaryPrimitives.WriteUInt16BigEndian(buf.AsSpan(0, 2), id);
        BinaryPrimitives.WriteUInt16BigEndian(buf.AsSpan(4, 2), 1); // QDCOUNT = 1
        qname.CopyTo(buf, 12);
        var tail = 12 + qname.Length;
        BinaryPrimitives.WriteUInt16BigEndian(buf.AsSpan(tail, 2), qtype);
        BinaryPrimitives.WriteUInt16BigEndian(buf.AsSpan(tail + 2, 2), 1); // QCLASS = IN
        return buf;
    }

    public static string? ReadName(byte[] buf, int start, out int nextOffset)
    {
        nextOffset = start;
        if (start < 0 || start >= buf.Length)
            return null;

        var parts = new List<string>();
        int pos = start;
        bool jumped = false;
        int jumps = 0;

        while (true)
        {
            if (pos >= buf.Length)
                return null;
            byte len = buf[pos];
            if (len == 0)
            {
                if (!jumped)
                    nextOffset = pos + 1;
                return string.Join('.', parts);
            }
            if ((len & 0xC0) == 0xC0)
            {
                if (pos + 1 >= buf.Length || ++jumps > 32)
                    return null;
                int ptr = ((len & 0x3F) << 8) | buf[pos + 1];
                if (ptr < 12 || ptr >= buf.Length)
                    return null;
                if (!jumped)
                    nextOffset = pos + 2;
                jumped = true;
                pos = ptr;
                continue;
            }
            if ((len & 0xC0) != 0 || pos + 1 + len > buf.Length)
                return null;
            parts.Add(Encoding.UTF8.GetString(buf, pos + 1, len));
            pos += 1 + len;
        }
    }

    public static void ParsePacket(byte[] buf, DnsCache cache)
    {
        if (buf.Length < 12)
            return;
        ushort flags = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(2, 2));
        if ((flags & 0x8000) == 0) // Ignore queries echoed back on LAN.
            return;

        int qd = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(4, 2));
        int an = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(6, 2));
        int ns = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(8, 2));
        int ar = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(10, 2));
        int pos = 12;

        for (int i = 0; i < qd; i++)
        {
            if (ReadName(buf, pos, out pos) == null || pos + 4 > buf.Length)
                return;
            pos += 4;
        }

        int total = an + ns + ar;
        for (int i = 0; i < total; i++)
        {
            var rrName = ReadName(buf, pos, out pos);
            if (rrName == null || pos + 10 > buf.Length)
                return;

            ushort type = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(pos, 2));
            ushort rrClass = (ushort)(BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(pos + 2, 2)) & 0x7FFF);
            uint ttl = BinaryPrimitives.ReadUInt32BigEndian(buf.AsSpan(pos + 4, 4));
            ushort rdlen = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(pos + 8, 2));
            pos += 10;

            if (pos + rdlen > buf.Length)
                return;
            int rdata = pos;
            pos += rdlen;

            if (ttl == 0 || rrClass != 1)
                continue;

            switch (type)
            {
                case 12: // PTR
                    var instance = ReadName(buf, rdata, out _);
                    if (!string.IsNullOrEmpty(instance))
                        cache.AddPtr(rrName, instance);
                    break;
                case 33 when rdlen >= 7: // SRV
                    int port = BinaryPrimitives.ReadUInt16BigEndian(buf.AsSpan(rdata + 4, 2));
                    var target = ReadName(buf, rdata + 6, out _);
                    if (port > 0 && !string.IsNullOrEmpty(target))
                        cache.SetSrv(rrName, target, port);
                    break;
                case 1 when rdlen == 4: // A
                    cache.AddAddr(rrName, new IPAddress(buf.AsSpan(rdata, 4)));
                    break;
                case 28 when rdlen == 16: // AAAA
                    cache.AddAddr(rrName, new IPAddress(buf.AsSpan(rdata, 16)));
                    break;
            }
        }
    }

    public static IPAddress[] RankAddresses(IEnumerable<IPAddress> addresses, bool includeLoopback = false)
    {
        var bestTier = new Dictionary<IPAddress, int>();
        foreach (var raw in addresses)
        {
            var ip = raw.IsIPv4MappedToIPv6 ? raw.MapToIPv4() : raw;
            if ((!includeLoopback && IPAddress.IsLoopback(ip)) || ip.Equals(IPAddress.Any) || ip.Equals(IPAddress.IPv6Any) ||
                ip.Equals(IPAddress.None) || ip.IsIPv6Multicast)
                continue;
            int tier = Tier(ip);
            if (!bestTier.TryGetValue(ip, out int existing) || tier < existing)
                bestTier[ip] = tier;
        }
        return bestTier
            .OrderBy(kv => kv.Value)
            .ThenBy(kv => kv.Key.AddressFamily == AddressFamily.InterNetwork ? 0 : 1)
            .Select(kv => kv.Key)
            .ToArray();
    }

    static int Tier(IPAddress ip)
    {
        if (ip.AddressFamily == AddressFamily.InterNetwork)
        {
            var b = ip.GetAddressBytes();
            if (b[0] == 169 && b[1] == 254)
                return 3; // APIPA
            if (b[0] == 10 || (b[0] == 172 && b[1] is >= 16 and <= 31) || (b[0] == 192 && b[1] == 168))
                return 0; // RFC1918 LAN IPv4
            return 1;
        }
        return ip.IsIPv6LinkLocal ? 4 : 2;
    }

    public static string FormatEndpoint(string host, int port) =>
        IPAddress.TryParse(host, out var ip) && ip.AddressFamily == AddressFamily.InterNetworkV6 && !host.StartsWith('[')
            ? $"[{ip}]:{port}"
            : $"{host}:{port}";

    public static List<IPAddress> ActiveIPv4Interfaces()
    {
        var preferred = new List<IPAddress>();
        var apipa = new List<IPAddress>();
        try
        {
            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up ||
                    nic.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel ||
                    !nic.Supports(NetworkInterfaceComponent.IPv4) || !nic.SupportsMulticast)
                    continue;
                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    var ip = ua.Address;
                    if (ip.AddressFamily != AddressFamily.InterNetwork || IPAddress.IsLoopback(ip))
                        continue;
                    var b = ip.GetAddressBytes();
                    if (b[0] == 169 && b[1] == 254) apipa.Add(ip);
                    else preferred.Add(ip);
                }
            }
        }
        catch { }

        if (preferred.Count > 0) return preferred;
        if (apipa.Count > 0) return apipa;
        return [IPAddress.Any];
    }

    static async Task QueryAsync(
        IReadOnlyList<(string Name, ushort Type)> questions,
        TimeSpan wait,
        DnsCache cache,
        CancellationToken ct,
        Func<DnsCache, bool>? done = null)
    {
        if (questions.Count == 0)
            return;

        var clients = new List<(UdpClient Client, IPAddress LocalIP)>();
        try
        {
            foreach (var ip in ActiveIPv4Interfaces())
            {
                try
                {
                    var udp = new UdpClient(new IPEndPoint(ip, 0));
                    if (!ip.Equals(IPAddress.Any))
                        udp.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastInterface, ip.GetAddressBytes());
                    udp.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.MulticastTimeToLive, 255);
                    clients.Add((udp, ip));
                }
                catch { }
            }

            if (clients.Count == 0)
                return;

            var packets = questions
                .Select(q => BuildQuery(q.Name, q.Type, (ushort)RandomNumberGenerator.GetInt32(1, 65535)))
                .ToList();

            async Task BroadcastBurstsAsync(CancellationToken burstCt)
            {
                for (int round = 0; round < 2; round++)
                {
                    foreach (var (udp, _) in clients)
                    {
                        foreach (var pkt in packets)
                        {
                            try { await udp.SendAsync(pkt, MulticastEndpoint, burstCt).ConfigureAwait(false); }
                            catch { }
                        }
                    }
                    if (round == 0)
                        await Task.Delay(350, burstCt).ConfigureAwait(false);
                }
            }

            using var window = CancellationTokenSource.CreateLinkedTokenSource(ct);
            window.CancelAfter(wait);

            var tasks = new List<Task> { BroadcastBurstsAsync(window.Token) };
            foreach (var (udp, _) in clients)
            {
                tasks.Add(Task.Run(async () =>
                {
                    try
                    {
                        while (!window.IsCancellationRequested)
                        {
                            var res = await udp.ReceiveAsync(window.Token).ConfigureAwait(false);
                            try { ParsePacket(res.Buffer, cache); } catch { }
                            if (done?.Invoke(cache) == true)
                                window.Cancel();
                        }
                    }
                    catch (OperationCanceledException) { }
                    catch (ObjectDisposedException) { }
                    catch (SocketException) { }
                }, window.Token));
            }

            try { await Task.WhenAll(tasks).ConfigureAwait(false); }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested) { }
        }
        finally
        {
            foreach (var (udp, _) in clients)
                try { udp.Dispose(); } catch { }
        }
    }

    public static List<DiscoveredMac> ExtractPairingMacs(DnsCache cache, Func<string, IPAddress[]>? extraResolve = null)
    {
        var results = new Dictionary<Guid, DiscoveredMac>();
        var suffix = "." + ServiceType;

        foreach (var full in cache.GetPtrs())
        {
            if (!full.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
                continue;
            var instance = full[..^suffix.Length];
            int sep = instance.LastIndexOf('#');
            if (!instance.StartsWith("pair-", StringComparison.Ordinal) || sep <= 5 ||
                !Guid.TryParse(instance[(sep + 1)..], out var device))
                continue;

            if (!cache.TryGetSrv(full, out var srv))
                continue;

            var merged = new List<IPAddress>(cache.GetAddrs(srv.Target));
            if (merged.Count == 0 && extraResolve != null)
            {
                try { merged.AddRange(extraResolve(srv.Target)); } catch { }
            }

            var ranked = RankAddresses(merged);
            var host = ranked.FirstOrDefault()?.ToString() ?? srv.Target;
            results[device] = new DiscoveredMac(instance[5..sep], host, srv.Port, device, srv.Target);
        }

        return results.Values
            .OrderBy(m => m.Name, StringComparer.CurrentCultureIgnoreCase)
            .ToList();
    }

    static IPAddress[] SystemResolveSafe(string host)
    {
        try { return Dns.GetHostAddresses(host); }
        catch { return []; }
    }

    public static async Task<List<DiscoveredMac>> FindPairingMacsAsync(CancellationToken ct)
    {
        var cache = new DnsCache();
        await QueryAsync([(ServiceType, 12)], TimeSpan.FromMilliseconds(1400), cache, ct).ConfigureAwait(false);

        var services = cache.GetPtrs().Where(n => n.StartsWith("pair-", StringComparison.Ordinal)
            && n.EndsWith("." + ServiceType, StringComparison.OrdinalIgnoreCase)).Take(24).ToArray();
        var missing = services.Where(n => !cache.TryGetSrv(n, out _))
            .Select(n => (n, (ushort)33)).ToArray();
        await QueryAsync(missing, TimeSpan.FromMilliseconds(600), cache, ct).ConfigureAwait(false);

        // PTR, SRV and address records can arrive in separate responses.
        var addresses = new List<(string, ushort)>();
        foreach (var full in services)
            if (cache.TryGetSrv(full, out var srv) && cache.GetAddrs(srv.Target).Length == 0) {
                addresses.Add((srv.Target, 1));
                addresses.Add((srv.Target, 28));
            }
        await QueryAsync(addresses, TimeSpan.FromMilliseconds(600), cache, ct).ConfigureAwait(false);
        return ExtractPairingMacs(cache);
    }

    public static async Task<(string Host, int Port)?> FindSyncRouteAsync(string group, string remoteDevice, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(group) || string.IsNullOrWhiteSpace(remoteDevice))
            return null;

        var serviceName = $"nc-{group}-{remoteDevice}.{ServiceType}";
        var cache = new DnsCache();

        bool HasCompleteRoute(DnsCache c)
        {
            if (!c.TryGetSrv(serviceName, out var s))
                return false;
            var ranked = RankAddresses(c.GetAddrs(s.Target));
            return ranked.Any(a => a.AddressFamily == AddressFamily.InterNetwork);
        }

        await QueryAsync([(serviceName, 33), (ServiceType, 12)], TimeSpan.FromMilliseconds(1200), cache, ct, HasCompleteRoute).ConfigureAwait(false);

        if (!cache.TryGetSrv(serviceName, out var srv))
            return null;

        if (!HasCompleteRoute(cache))
            await QueryAsync([(srv.Target, 1), (srv.Target, 28)], TimeSpan.FromMilliseconds(800), cache, ct, HasCompleteRoute).ConfigureAwait(false);

        var addrs = new List<IPAddress>(cache.GetAddrs(srv.Target));
        if (addrs.Count == 0)
            addrs.AddRange(SystemResolveSafe(srv.Target));

        var best = RankAddresses(addrs).FirstOrDefault();
        return best == null ? null : (best.ToString(), srv.Port);
    }

    public static async Task<IPAddress[]> ResolveHostAsync(string host, CancellationToken ct)
    {
        var trimmed = host.Trim().Trim('[', ']');
        if (IPAddress.TryParse(trimmed, out var literal))
            return [literal.IsIPv4MappedToIPv6 ? literal.MapToIPv4() : literal];

        var bag = new List<IPAddress>();
        var mdnsCache = new DnsCache();

        var dnsTask = Task.Run(async () =>
        {
            try { return await Dns.GetHostAddressesAsync(trimmed, ct).ConfigureAwait(false); }
            catch { return Array.Empty<IPAddress>(); }
        }, ct);

        bool wantsMdns = trimmed.EndsWith(".local", StringComparison.OrdinalIgnoreCase) || !trimmed.Contains('.');
        var mdnsName = trimmed.EndsWith(".local", StringComparison.OrdinalIgnoreCase) ? trimmed : trimmed + ".local";
        var mdnsTask = wantsMdns
            ? QueryAsync(
                [(mdnsName, 1), (mdnsName, 28)],
                TimeSpan.FromMilliseconds(1500),
                mdnsCache,
                ct,
                c => RankAddresses(c.GetAddrs(mdnsName)).Any(ip => ip.AddressFamily == AddressFamily.InterNetwork))
            : Task.CompletedTask;

        await Task.WhenAll(dnsTask, mdnsTask).ConfigureAwait(false);
        bag.AddRange(await dnsTask.ConfigureAwait(false));
        bag.AddRange(mdnsCache.GetAddrs(mdnsName));
        return RankAddresses(bag, includeLoopback: trimmed.Equals("localhost", StringComparison.OrdinalIgnoreCase));
    }
}

// TCP pairing always starts on the PC. Only trust the UDP source for
// routing, and still check the device ID and six digits over TCP.
static class LanSearch
{
    const int Port = 45873;
    static readonly Guid Session = Guid.NewGuid();
    record Reply(string nearclip, Guid nonce, Guid device, string name, int port);

    internal static DiscoveredMac? Parse(byte[] data, IPEndPoint sender, Guid nonce)
    {
        if (data.Length > 1024 || sender.Port != Port) return null;
        try {
            var r = JsonSerializer.Deserialize<Reply>(data);
            if (r == null || r.nearclip != "pair-mac-v1" || r.nonce != nonce ||
                r.device == Guid.Empty || r.port is < 1 or > 65535 ||
                string.IsNullOrWhiteSpace(r.name) || r.name.Length > 320 || r.name.Any(char.IsControl)) return null;
            return new(r.name, sender.Address.ToString(), r.port, r.device);
        } catch (JsonException) { return null; }
    }

    internal static async Task<List<DiscoveredMac>> Probe(IPAddress local, IPAddress destination, CancellationToken ct)
    {
        var results = new Dictionary<Guid,DiscoveredMac>();
        var nonce = Guid.NewGuid();
        var packet = JsonSerializer.SerializeToUtf8Bytes(new {
            nearclip = "find-pc-v1", session = Session, nonce, name = Environment.MachineName
        });
        try {
            using var udp = new UdpClient(new IPEndPoint(local,0)) { EnableBroadcast = true };
            udp.Ttl = 1;
            for (int pass = 0; pass < 2; pass++) {
                using var window = CancellationTokenSource.CreateLinkedTokenSource(ct);
                window.CancelAfter(400);
                try {
                    await udp.SendAsync(packet,new IPEndPoint(destination,Port),window.Token).ConfigureAwait(false);
                    while (results.Count < 16) {
                        var response = await udp.ReceiveAsync(window.Token).ConfigureAwait(false);
                        var mac = Parse(response.Buffer,response.RemoteEndPoint,nonce);
                        if (mac != null) results[mac.Device] = mac;
                    }
                } catch (OperationCanceledException) when (!ct.IsCancellationRequested) { }
            }
        } catch (SocketException) { }
        return [.. results.Values];
    }

    internal static bool OnLink(IPAddress local,IPAddress mask,IPAddress target)
    {
        if(local.Equals(target) || target.AddressFamily!=AddressFamily.InterNetwork || mask.Equals(IPAddress.Any))return false;
        var a=local.GetAddressBytes();var b=target.GetAddressBytes();var m=mask.GetAddressBytes();
        return b[0] is >0 and <224 && b[0]!=127 && Enumerable.Range(0,4).All(i=>(a[i]&m[i])==(b[i]&m[i]));
    }

    internal static IPAddress? BroadcastFor(IPAddress local,IPAddress mask)
    {
        if(local.AddressFamily!=AddressFamily.InterNetwork || mask.AddressFamily!=AddressFamily.InterNetwork
            || IPAddress.IsLoopback(local) || local.Equals(IPAddress.Any))return null;
        var bits=BinaryPrimitives.ReadUInt32BigEndian(mask.GetAddressBytes());
        var host=~bits;
        if(bits==0 || host<3 || (host & (host+1))!=0)return null;
        var bytes=local.GetAddressBytes();
        BinaryPrimitives.WriteUInt32BigEndian(bytes,BinaryPrimitives.ReadUInt32BigEndian(bytes)|host);
        return new IPAddress(bytes);
    }

    public static async Task<DiscoveredMac[]> Find(CancellationToken ct,string[] known,bool broadcast=true)
    {
        var hosts=known.Select(h=>IPAddress.TryParse(h,out var ip)?ip:null).OfType<IPAddress>().Distinct().Take(64).ToArray();
        var locals=MdnsBrowser.ActiveIPv4Interfaces().ToHashSet();
        var routes=new HashSet<(IPAddress local,IPAddress destination)>();
        if(broadcast)foreach(var ip in locals)routes.Add((ip,IPAddress.Broadcast));
        // A VPN can own the default broadcast route. Address each LAN separately too.
        try{
            foreach(var nic in NetworkInterface.GetAllNetworkInterfaces()){
                if(nic.OperationalStatus!=OperationalStatus.Up ||
                    nic.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel)continue;
                foreach(var addr in nic.GetIPProperties().UnicastAddresses){
                    if(!locals.Contains(addr.Address))continue;
                    var mask=addr.IPv4Mask;
                    if(broadcast && BroadcastFor(addr.Address,mask) is {} subnet)
                        routes.Add((addr.Address,subnet));
                    foreach(var host in hosts)
                        if(OnLink(addr.Address,mask,host))routes.Add((addr.Address,host));
                }
            }
        }catch(NetworkInformationException){}
        var tasks=routes.Select(route=>Probe(route.local,route.destination,ct));
        return (await Task.WhenAll(tasks).ConfigureAwait(false)).SelectMany(x=>x).DistinctBy(m=>m.Device).ToArray();
    }
}
