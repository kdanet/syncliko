using System.Collections.Concurrent;
using System.Net;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading.Channels;
using Syncliko.Network;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.NetworkManagement.Dns;

namespace Syncliko.Agent;

/// <summary>Bonjour as Windows itself speaks it (dnsapi). The same service and entries as linux/crates/net/src/discovery.rs.</summary>
sealed class Bonjour : IDiscovery, IRefresh
{
    // Windows calls back with a number, not a pointer: a call that comes late, or twice, then finds nothing instead of freed memory.
    static readonly ConcurrentDictionary<nint, Action<uint, nint>> Calls = [];
    static long s_last;

    static nint Expect(Action<uint, nint> call)
    {
        var id = (nint)Interlocked.Increment(ref s_last);
        Calls[id] = call;
        return id;
    }

    /// <summary>A question to Windows. It has to be cancelled also after the answer, and nobody says when Windows is done with it, so what belongs to it stays in memory: a few hundred
    /// bytes. <see cref="Free"/> is only for one that Windows didn't take.</summary>
    sealed unsafe class Question(string name)
    {
        public nint Id;
        public readonly DNS_SERVICE_CANCEL* Cancel = Zeroed<DNS_SERVICE_CANCEL>();
        public readonly char* Name = (char*)Marshal.StringToHGlobalUni(name);
        public void* Request;
        /// <summary>Windows didn't take it: there is nothing to cancel.</summary>
        public bool IsRefused;

        public void Free() { Marshal.FreeHGlobal((nint)Name); NativeMemory.Free(Cancel); NativeMemory.Free(Request); }
    }

    static unsafe T* Zeroed<T>() where T : unmanaged => (T*)NativeMemory.AllocZeroed((nuint)sizeof(T));

    readonly Instances _instances = new(Clock.Running);
    readonly Dictionary<string, Question> _questions = [];
    readonly Channel<Announcement> _wanted = Channel.CreateBounded<Announcement>(new BoundedChannelOptions(1) { FullMode = BoundedChannelFullMode.DropOldest });
    readonly CancellationTokenSource _stop = new();
    readonly Timer _again;
    readonly Lock _lock = new();
    readonly Task _announcing;
    Action<Found> _found = _ => { };
    Action<string> _lost = _ => { };
    Question? _browsing;
    Announcement? _last;

    public Bonjour()
    {
        _again = new Timer(_ => { foreach (var name in _instances.Silent()) _lost(name); Refresh(50_000); }, null, 60_000, 60_000);
        _announcing = Task.Run(KeepAnnounced);
    }

    // ---- looking

    public void Browse(Action<Found> found, Action<string> lost)
    {
        (_found, _lost) = (found, lost);
        Browse();
    }

    unsafe void Browse()
    {
        Question? old;
        uint error;
        lock (_lock)
        {
            if (_stop.IsCancellationRequested) return;
            old = _browsing;
            if (old is not null) Calls.TryRemove(old.Id, out _);
            var q = _browsing = new Question(Protocol.Service + ".local") { Id = Expect(OnRecords) };
            var request = Zeroed<DNS_SERVICE_BROWSE_REQUEST>();
            q.Request = request;
            request->Version = (uint)DNS_QUERY_OPTIONS.DNS_QUERY_REQUEST_VERSION1;
            request->QueryName = q.Name;
            request->Anonymous.pBrowseCallback = &OnBrowse;
            request->pQueryContext = (void*)q.Id;
            error = (uint)PInvoke.DnsServiceBrowse(request, q.Cancel);
            if (error != PInvoke.DNS_REQUEST_PENDING)
            {
                Calls.TryRemove(q.Id, out _);
                _browsing = null;
            }
        }
        // Never under the lock: if Windows waits here for a call that is on its way, that one waits for the lock.
        if (old is not null) PInvoke.DnsServiceBrowseCancel(old.Cancel);
        if (error == PInvoke.DNS_REQUEST_PENDING) return;
        Console.Error.WriteLine($"syncliko: Windows can't look for devices on the network ({error})");
        Task.Delay(30_000, _stop.Token).ContinueWith(_ => { if (_browsing is null) Browse(); }, TaskContinuationOptions.OnlyOnRanToCompletion);
    }

    unsafe void OnRecords(uint status, nint list)
    {
        if (status != 0) return;
        for (var r = (DNS_RECORDW*)list; r is not null; r = r->pNext)
        {
            if (r->wType != (ushort)PInvoke.DNS_TYPE_PTR || Instances.NameOf(r->Data.PTR.pNameHost.ToString()) is not { } name) continue;
            if (r->dwTtl == 0) { if (_instances.Lost(name)) _lost(name); }
            else if (_instances.Seen(name)) Ask(name);
        }
    }

    /// <summary>Somebody looks at the list of devices nearby, perhaps twice a second.</summary>
    public void Refresh() => Refresh(2_000);

    void Refresh(long age) { foreach (var name in _instances.Due(age)) Ask(name); }

    /// <summary>For address, port and entries.</summary>
    unsafe void Ask(string name)
    {
        Question? old;
        lock (_lock)
        {
            if (_stop.IsCancellationRequested) return;
            if (_questions.Remove(name, out old)) Calls.TryRemove(old.Id, out _);
            var q = _questions[name] = new Question(Instances.FullName(name));
            q.Id = Expect((status, answer) =>
            {
                if (status != 0 || answer == 0) return;
                _instances.Answered(name);
                Tell(name, (DNS_SERVICE_INSTANCE*)answer);
            });
            var request = Zeroed<DNS_SERVICE_RESOLVE_REQUEST>();
            q.Request = request;
            request->Version = (uint)DNS_QUERY_OPTIONS.DNS_QUERY_REQUEST_VERSION1;
            request->QueryName = q.Name;
            request->pResolveCompletionCallback = &OnInstance;
            request->pQueryContext = (void*)q.Id;
            if (PInvoke.DnsServiceResolve(request, q.Cancel) != PInvoke.DNS_REQUEST_PENDING) q.IsRefused = true;
        }
        if (old is null) return;
        if (old.IsRefused) old.Free(); else PInvoke.DnsServiceResolveCancel(old.Cancel);
    }

    unsafe void Tell(string name, DNS_SERVICE_INSTANCE* i)
    {
        var text = new Dictionary<string, string>();
        for (var n = 0; n < i->dwPropertyCount; n++) if (i->keys[n].ToString() is { Length: > 0 } key) text.TryAdd(key, i->values[n].ToString() ?? "");
        var addresses = new List<IPAddress>();
        if (i->ip4Address is not null) addresses.Add(new IPAddress(new ReadOnlySpan<byte>(i->ip4Address, 4)));
        if (i->ip6Address is not null) addresses.Add(new IPAddress(new ReadOnlySpan<byte>(i->ip6Address, 16)));
        var found = new Found(name, addresses, i->wPort, text);
        _found(found);
        if (i->pszHostName.ToString() is { Length: > 0 } host) _ = TellMore(found, host);
    }

    /// <summary>That was one address of each kind at most; a computer with cable and Wi-Fi has more.</summary>
    async Task TellMore(Found f, string host)
    {
        try
        {
            IPAddress[] all = [.. f.Addresses.Union(await Dns.GetHostAddressesAsync(host, _stop.Token).ConfigureAwait(false))];
            if (all.Length > f.Addresses.Count) _found(f with { Addresses = all });
        }
        catch (Exception e) when (e is System.Net.Sockets.SocketException or OperationCanceledException or ArgumentException) { }
    }

    // ---- being found

    public void Announce(Announcement a) => _wanted.Writer.TryWrite(a);

    /// <summary>The network changed: other neighbours, other addresses.</summary>
    public void Restart()
    {
        Browse();
        if (_last is { } a) Announce(a);
    }

    async Task KeepAnnounced()
    {
        try
        {
            await foreach (var a in _wanted.Reader.ReadAllAsync(_stop.Token).ConfigureAwait(false))
            {
                // Windows can't change an announcement, only take it back and make another.
                if (_last is { } old) await Register(old, false).ConfigureAwait(false);
                _last = a;
                if (await Register(a, true).ConfigureAwait(false) is not 0 and var error) Console.Error.WriteLine($"syncliko: Windows can't announce this device on the network ({error})");
            }
        }
        catch (OperationCanceledException) { }
        if (_last is { } last) await Register(last, false).ConfigureAwait(false);
    }

    /// <summary>Makes an announcement, or takes it back.</summary>
    /// <returns>0 or the error of Windows</returns>
    static async Task<uint> Register(Announcement a, bool on)
    {
        var answer = new TaskCompletionSource<uint>(TaskCreationOptions.RunContinuationsAsynchronously);
        var id = Expect((status, _) => answer.TrySetResult(status));
        var free = Register(a, on, id, out var error);
        if (error != 0) { Calls.TryRemove(id, out _); free(); return error; }
        if (await Task.WhenAny(answer.Task, Task.Delay(10_000)).ConfigureAwait(false) != answer.Task) return 1460; // ERROR_TIMEOUT; Windows may still use the memory
        free();
        return await answer.Task.ConfigureAwait(false);
    }

    static unsafe Action Register(Announcement a, bool on, nint id, out uint error)
    {
        // Under the name of the computer: Windows answers for that one on all its networks and addresses. For another name we'd have to give one address and keep it right.
        var host = Dns.GetHostName().Split('.')[0] + ".local";
        string[] keys = [.. a.Text.Select(t => t.Key)], values = [.. a.Text.Select(t => t.Value)];
        var instance = PInvoke.DnsServiceConstructInstance(Instances.FullName(a.Instance), host, null, null, (ushort)a.Port, 0, 0, keys, values);
        if (instance is null) { error = 87; return () => { }; } // ERROR_INVALID_PARAMETER
        var request = (DNS_SERVICE_REGISTER_REQUEST*)NativeMemory.AllocZeroed((nuint)sizeof(DNS_SERVICE_REGISTER_REQUEST));
        request->Version = (uint)DNS_QUERY_OPTIONS.DNS_QUERY_REQUEST_VERSION1;
        request->pServiceInstance = instance;
        request->pRegisterCompletionCallback = &OnInstance;
        request->pQueryContext = (void*)id;
        var result = on ? PInvoke.DnsServiceRegister(request, null) : PInvoke.DnsServiceDeRegister(request, null);
        error = result == PInvoke.DNS_REQUEST_PENDING ? 0 : result == 0 ? 87 : result;
        return () => { PInvoke.DnsServiceFreeInstance(instance); NativeMemory.Free(request); };
    }

    // ---- what Windows calls, on its own threads

    static unsafe void Call(uint status, void* context, nint data)
    {
        try { if (Calls.TryGetValue((nint)context, out var call)) call(status, data); }
        catch (Exception e) { Console.Error.WriteLine($"syncliko: {e.Message}"); }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    static unsafe void OnBrowse(uint status, void* context, DNS_RECORDW* records)
    {
        Call(status, context, (nint)records);
        if (records is not null) PInvoke.DnsFree(records, DNS_FREE_TYPE.DnsFreeRecordList);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    static unsafe void OnInstance(uint status, void* context, DNS_SERVICE_INSTANCE* instance)
    {
        Call(status, context, (nint)instance);
        if (instance is not null) PInvoke.DnsServiceFreeInstance(instance);
    }

    public unsafe void Dispose()
    {
        lock (_lock)
        {
            if (_stop.IsCancellationRequested) return;
            _stop.Cancel();
        }
        // Nothing is added any more.
        if (_browsing is { } b) { Calls.TryRemove(b.Id, out _); PInvoke.DnsServiceBrowseCancel(b.Cancel); }
        foreach (var q in _questions.Values) if (Calls.TryRemove(q.Id, out _) && !q.IsRefused) PInvoke.DnsServiceResolveCancel(q.Cancel);
        _again.Dispose();
        // The goodbye, so that nobody calls a device that has gone.
        _announcing.Wait(1_000);
    }
}
