module net_test;

import ant_fibers;
import ant_uv;
import ant_uv.binding;
import antfarm.ring;
import antfarm.secure_allocation : secureAllocatorLinked, secureAllocatorName, secureForeignFrees,
    secureMimallocVersion, secureOwns;
import core.atomic;
import core.lifetime : move;
import core.thread : Thread;
import core.time;
import uv_common;

// A UDP socket pair on the loopback: stamped sends through a connected
// client to a server, replies to the datagram's sender, the window exhausted
// and counted, releases from another thread, truncation, a close with a
// datagram still held, the ring-capacity check, malformed sends, resolution
// into a slice, address text, and a socket left open at the loop's close.
void udpLoopback()
{
    auto loop = UvLoop.create(testOptions());
    auto ring = Ring.create(256);
    bool submitNow(UvRequest* r)
    {
        return loop.submit(r) == UvSubmit.accepted && waitUntil(() => r.finished);
    }
    UvDatagram* popped(ulong tag, string what)
    {
        RingElement e;
        check(ring.tryPop(e) && e.tag == tag, what);
        auto d = cast(UvDatagram*) cast(size_t) e.pointer;
        check((e.payload[0] & 0xFFFF_FFFF) == d.length && (e.payload[0] >> 32) == d.flags
            && e.payload[1] == cast(ulong) d.arrivalNanos && e.payload[2] == d.socket,
            "the element describes its datagram");
        return d;
    }
    long stampIn(const(ubyte)[] bytes)
    {
        long stamp;
        foreach (k; 0 .. 8) stamp |= cast(long) bytes[k] << (8 * k);
        return stamp;
    }

    UvUdpOptions serverOptions;
    serverOptions.bind = UvAddress.loopback4(0);
    serverOptions.completions = ring;
    serverOptions.tag = 1;
    serverOptions.window = 16;
    serverOptions.maxDatagram = 64;
    auto open = UvRequest.udpOpen(&serverOptions);
    check(submitNow(&open) && open.succeeded, "server open");
    immutable server = cast(int) open.result;
    immutable serverPort = cast(ushort) open.size;
    check(serverPort != 0, "the server's bound port");

    auto clientOptions = serverOptions;
    clientOptions.connect = UvAddress.loopback4(serverPort);
    clientOptions.tag = 2;
    open = UvRequest.udpOpen(&clientOptions);
    check(submitNow(&open) && open.succeeded, "client open");
    immutable client = cast(int) open.result;
    immutable clientPort = cast(ushort) open.size;
    check(client != server && clientPort != 0, "the client's id and port");

    // Eight stamped datagrams, delivered in order with the sender named.
    ubyte[32] packet;
    foreach (i; 0 .. 8)
    {
        packet[8] = cast(ubyte) i;
        packet[9 .. $] = cast(ubyte)(0x40 + i);
        auto send = UvRequest.udpSend(client, packet[]);
        send.stampAt = 0;
        immutable before = UvLoop.nanos();
        check(submitNow(&send) && send.succeeded && send.result == packet.length, "client send");
        immutable stamp = stampIn(packet[]);
        check(stamp >= before && stamp <= UvLoop.nanos(), "the transmit stamp");
    }
    check(waitUntil(() => loop.udpStats(server).received == 8), "the server received eight");
    UvAddress clientAddress;
    foreach (i; 0 .. 8)
    {
        auto d = popped(1, "an element per datagram");
        check(d.socket == server && d.length == packet.length && d.flags == 0, "the header");
        check(d.peer.family == UvFamily.ipv4 && d.peer.port == clientPort
            && d.peer.bytes[0 .. 4] == [cast(ubyte) 127, 0, 0, 1], "the sender");
        check(d.arrivalNanos >= stampIn(d.bytes) && d.arrivalNanos <= UvLoop.nanos(),
            "arrival after transmit");
        check(d.bytes[8] == i && d.bytes[9] == 0x40 + i && d.bytes.length == packet.length, "the data");
        clientAddress = d.peer;
        d.release();
    }
    {
        RingElement e;
        check(!ring.tryPop(e), "nothing more on the ring");
    }

    // A reply to the sender arrives on the client's tag.
    auto reply = UvRequest.udpSend(server, cast(const(ubyte)[]) "pong", clientAddress);
    check(submitNow(&reply) && reply.result == 4, "server reply");
    check(waitUntil(() => loop.udpStats(client).received == 1), "the client received the reply");
    {
        auto d = popped(2, "the reply's element");
        check(d.bytes == cast(const(ubyte)[]) "pong" && d.peer.port == serverPort, "the reply");
        check(secureOwns(d) == secureAllocatorLinked() && secureOwns(d.bytes.ptr) == secureAllocatorLinked(),
            "the receive window is network memory");
        d.release();
    }

    // Twenty-four sends into a window of sixteen that nobody releases: the
    // rest are read, dropped and counted, and the socket keeps working.
    foreach (i; 0 .. 24)
    {
        packet[8] = cast(ubyte) i;
        auto send = UvRequest.udpSend(client, packet[]);
        check(submitNow(&send) && send.succeeded, "burst send");
    }
    bool burstSettled()
    {
        auto s = loop.udpStats(server);
        return s.received + s.dropped == 32;
    }
    check(waitUntil(&burstSettled), "the burst delivered or dropped");
    auto stats = loop.udpStats(server);
    check(stats.received == 24 && stats.dropped == 8, "sixteen delivered, eight dropped");
    UvDatagram*[] held;
    {
        RingElement e;
        while (ring.tryPop(e)) held ~= cast(UvDatagram*) cast(size_t) e.pointer;
    }
    check(held.length == 16, "sixteen held");
    spawn({ foreach (d; held) d.release(); }).join();
    packet[8] = 99;
    {
        auto send = UvRequest.udpSend(client, packet[]);
        check(submitNow(&send) && send.succeeded, "send after the releases");
    }
    check(waitUntil(() => loop.udpStats(server).received == 25), "delivered after the releases");
    {
        auto d = popped(1, "the element after the releases");
        check(d.bytes[8] == 99, "the data after the releases");
        d.release();
    }

    // A datagram larger than maxDatagram is cut and flagged.
    auto big = pattern(5, 100);
    {
        auto send = UvRequest.udpSend(client, big);
        check(submitNow(&send) && send.result == 100, "a big send");
    }
    check(waitUntil(() => loop.udpStats(server).received == 26), "the big one delivered");
    {
        auto d = popped(1, "the big one's element");
        check(d.length == 64 && (d.flags & UvDatagramFlag.truncated) != 0 && d.bytes == big[0 .. 64],
            "truncated to maxDatagram");
        check(loop.udpStats(server).truncated == 1, "truncation counted");
        d.release();
    }

    // A datagram held across its socket's close stays readable; its release
    // frees the window. A second close is EBADF.
    packet[8] = 7;
    {
        auto send = UvRequest.udpSend(client, packet[]);
        check(submitNow(&send) && send.succeeded, "the last send to the server");
    }
    check(waitUntil(() => loop.udpStats(server).received == 27), "the last one delivered");
    {
        auto d = popped(1, "the last one's element");
        auto close = UvRequest.udpClose(server);
        check(submitNow(&close) && close.succeeded, "server close");
        check(d.bytes[8] == 7 && d.socket == server, "held across the close");
        d.release();
        close = UvRequest.udpClose(server);
        check(submitNow(&close) && close.result == UV_EBADF, "closing a closed socket");
    }

    // The ring's capacity is checked against the windows that share it: the
    // client holds 16 of 256.
    auto third = serverOptions;
    third.window = 241;
    open = UvRequest.udpOpen(&third);
    check(submitNow(&open) && open.result == UV_ENOBUFS, "a window the ring cannot hold");
    third.window = 240;
    open = UvRequest.udpOpen(&third);
    check(submitNow(&open) && open.succeeded, "a window that fills the ring exactly");
    {
        auto close = UvRequest.udpClose(cast(int) open.result);
        check(submitNow(&close) && close.succeeded, "third close");
    }

    // Malformed sends are refused at submit; an unopened socket at publication.
    {
        auto bad = UvRequest.udpSend(client, packet[]);
        bad.stampAt = packet.length - 4;
        check(loop.submit(&bad) == UvSubmit.invalid, "a stamp past the end");
        bad = UvRequest.udpSend(-1, packet[]);
        check(loop.submit(&bad) == UvSubmit.invalid, "no socket");
        bad = UvRequest.udpSend(200, packet[]);
        check(submitNow(&bad) && bad.result == UV_EBADF, "an unopened socket");
    }

    // Resolution on the pool, into a slice of one and of several.
    UvAddress[1] one;
    auto resolve = UvRequest.resolve("localhost", 7, one[]);
    check(submitNow(&resolve) && resolve.result == 1 && one[0].valid && one[0].port == 7,
        "localhost into one address");
    UvAddress[8] several;
    resolve = UvRequest.resolve("localhost", 7, several[]);
    check(submitNow(&resolve) && resolve.result >= 1 && resolve.result <= several.length,
        "localhost into several");
    char[64] text;
    check(UvAddress.loopback4(80).format(text[]) == "127.0.0.1:80", "IPv4 text");
    check(UvAddress.ipv6("::1", 80).format(text[]) == "[::1]:80", "IPv6 text");
    check(!UvAddress.ipv4("not an address", 1).valid, "a parse failure is unset");
    check(UvAddress.init.format(text[]) == "unset", "unset text");

    // The client is left open: the loop's close closes it.
    auto report = loop.close();
    check(report.loopClose == 0 && report.abandoned == 0 && report.failure is null, "UDP close report");
    ring.destroy();
    pass("UDP on the loopback: stamped sends, replies, a dropped burst, truncation, "
        ~ "holds across close, the ring check, and resolution");
}

// ---- the @safe surface --------------------------------------------------------
// The shapes @safe code uses over the loopback: an inbox and an outbox,
// datagrams as values released by destruction, by hand or by the next pop,
// the blocking submit, the slice address parsers and the string resolve.
// What stays @system here: the loop's creation and close, the inbox's
// destruction, and one forged element pushed to exercise the tag registry.

struct SafeSockets
{
    int server, client;
    ushort serverPort, clientPort;
}

SafeSockets safeOpen(UvLoop loop, UvInbox inbox) @safe
{
    SafeSockets s;
    auto serverOptions = inbox.options(1, 8, 64);
    auto clientOptions = inbox.options(2, 8, 64);
    serverOptions.bind = UvAddress.loopback4(0);
    auto open = UvRequest.udpOpen(serverOptions);
    check(loop.submitAndBlock(open) == UvSubmit.accepted && open.succeeded,
        "server open through the blocking submit");
    s.server = cast(int) open.result;
    s.serverPort = cast(ushort) open.size;

    clientOptions.bind = UvAddress.loopback4(0);
    clientOptions.connect = UvAddress.ipv4("127.0.0.1", s.serverPort);
    check(clientOptions.connect.valid && clientOptions.connect.port == s.serverPort,
        "an address parsed from a slice");
    check(!UvAddress.ipv4("300.1.1.1", 1).valid && !UvAddress.ipv6("not::an::address", 1).valid,
        "slice parse failures are unset");
    open = UvRequest.udpOpen(clientOptions);
    check(loop.submitAndBlock(open) == UvSubmit.accepted && open.succeeded,
        "client open through the blocking submit");
    s.client = cast(int) open.result;
    s.clientPort = cast(ushort) open.size;
    check(s.client != s.server && s.clientPort != 0, "the client's id and port");
    return s;
}

// A loopback send publishes within microseconds; a full outbox waits for
// its oldest slot.
UvSubmit sendWhenFree(UvOutbox outbox, int socket, scope const(ubyte)[] packet,
    UvAddress peer = UvAddress.init, uint stampAt = uint.max) @safe
{
    immutable deadline = MonoTime.currTime + 10.seconds;
    for (;;)
    {
        immutable r = outbox.send(socket, packet, peer, stampAt);
        if (r != UvSubmit.full || MonoTime.currTime >= deadline) return r;
        Thread.sleep(10.usecs);
    }
}

void safeExchange(UvLoop loop, UvInbox inbox, UvOutbox outbox, SafeSockets s) @safe
{
    import std.bitmanip : Endian, peek;

    // Six stamped packets through four slots: a slot is reused once its
    // send published, and the stamp lands in the outbox's copy.
    ubyte[32] packet;
    foreach (i; 0 .. 6)
    {
        packet[8] = cast(ubyte) i;
        check(sendWhenFree(outbox, s.client, packet[], UvAddress.init, 0) == UvSubmit.accepted,
            "a stamped send through the outbox");
    }
    check(waitUntil(() => loop.udpStats(s.server).received == 6), "six received through the outbox");
    check(waitUntil(() => outbox.settle() == 0), "every send published");
    check(outbox.accepted == 6 && outbox.sent == 6 && outbox.failed == 0 && outbox.lastError == 0,
        "the outbox's counts");
    UvAddress sender;
    {
        UvReceived d;
        foreach (i; 0 .. 6)
        {
            check(inbox.tryPop(d) && d.held && d.tag == 1 && d.socket == s.server && d.flags == 0,
                "a datagram per send, with its header");
            auto bytes = d.bytes();
            check(bytes.length == packet.length && bytes[8] == i, "its data");
            immutable stamp = bytes.peek!(long, Endian.littleEndian)();
            check(stamp > 0 && stamp <= d.arrivalNanos, "stamped before arrival");
            sender = d.peer;
        }
        check(!inbox.tryPop(d) && !d.held, "the ring is empty, and the pop released the last one");
    }
    check(inbox.popped == 6 && sender.port == s.clientPort && sender.family == UvFamily.ipv4,
        "the sender");

    // A reply reaches the client's tag. The value is moved out of its scope;
    // the source holds nothing, the destination reads the datagram and
    // releases it by hand, idempotently.
    UvReceived kept;
    {
        UvReceived d;
        check(sendWhenFree(outbox, s.server, cast(const(ubyte)[]) "pong", sender) == UvSubmit.accepted,
            "a reply through the outbox");
        check(waitUntil(() => loop.udpStats(s.client).received == 1), "the reply arrived");
        check(inbox.tryPop(d) && d.tag == 2 && d.bytes == cast(const(ubyte)[]) "pong", "the reply");
        kept = move(d);
        check(!d.held && kept.held && kept.bytes.length == 4, "moved out: the source holds nothing");
    }
    check(kept.bytes == cast(const(ubyte)[]) "pong" && kept.peer.port == s.serverPort,
        "the moved value reads its datagram");
    kept.release();
    check(!kept.held && kept.bytes.length == 0, "released by hand: empty");
    kept.release();

    // Eight datagrams on the ring exhaust a window of eight and the ninth is
    // dropped; values hold them past the pop; destroying the values frees
    // the window and the next one arrives.
    {
        UvReceived[8] held;
        foreach (i; 0 .. 9)
        {
            packet[8] = cast(ubyte)(10 + i);
            check(sendWhenFree(outbox, s.client, packet[]) == UvSubmit.accepted, "a burst send");
        }
        check(waitUntil(() {
            auto st = loop.udpStats(s.server);
            return st.received + st.dropped == 15;
        }), "the burst delivered or dropped");
        check(loop.udpStats(s.server).received == 14 && loop.udpStats(s.server).dropped == 1,
            "eight delivered, one dropped");
        foreach (i; 0 .. 8)
            check(inbox.tryPop(held[i]) && held[i].held && held[i].bytes[8] == 10 + i,
                "eight held in values, in order");
        UvReceived none;
        check(!inbox.tryPop(none), "nothing more on the ring");
        packet[8] = 99;
        check(sendWhenFree(outbox, s.client, packet[]) == UvSubmit.accepted,
            "a send while the values hold the window");
        check(waitUntil(() => loop.udpStats(s.server).dropped == 2), "dropped while held");
    }
    packet[8] = 100;
    check(sendWhenFree(outbox, s.client, packet[]) == UvSubmit.accepted,
        "a send after the values were destroyed");
    check(waitUntil(() => loop.udpStats(s.server).received == 15),
        "delivered once destruction released the window");
    {
        UvReceived d;
        check(inbox.tryPop(d) && d.bytes[8] == 100, "the datagram after the release");
    }

    // Resolution from a string; the blocking submit's refusal of a callback;
    // the clock and the formatter from @safe.
    UvAddress[4] found;
    auto resolve = UvRequest.resolve("localhost", 7, found[]);
    check(loop.submitAndBlock(resolve) == UvSubmit.accepted && resolve.result >= 1
        && found[0].valid && found[0].port == 7, "localhost resolved from a string");
    auto nop = UvRequest.nop();
    nop.callback = &noopCallback;
    check(loop.submitAndBlock(nop) == UvSubmit.invalid, "the blocking submit refuses a callback");
    nop = UvRequest.nop();
    check(loop.submitAndBlock(nop) == UvSubmit.accepted && nop.done, "a nop through the blocking submit");
    check(UvLoop.nanos() > 0, "the clock from @safe");
    char[64] text;
    check(UvAddress.ipv6("::1", 80).format(text[]) == "[::1]:80", "formatting from @safe");
}

void safeAfterForgery(UvLoop loop, UvInbox inbox, UvOutbox outbox, SafeSockets s) @safe
{
    ubyte[16] packet;
    packet[0] = 42;
    check(sendWhenFree(outbox, s.client, packet[]) == UvSubmit.accepted, "a send behind the forged element");
    check(waitUntil(() => loop.udpStats(s.server).received == 16), "it arrived");
    {
        UvReceived d;
        check(inbox.tryPop(d) && d.bytes.length == 16 && d.bytes[0] == 42,
            "the pop skipped the forged element to the datagram");
        check(inbox.unexpected == 1, "the forged element counted as unexpected");
    }
    auto close = UvRequest.udpClose(s.client);
    check(loop.submitAndBlock(close) == UvSubmit.accepted && close.succeeded, "client close from @safe");
    close = UvRequest.udpClose(s.server);
    check(loop.submitAndBlock(close) == UvSubmit.accepted && close.succeeded, "server close from @safe");
    outbox.close();
    check(outbox.send(s.client, packet[]) == UvSubmit.invalid, "a closed outbox refuses");
}

// DIP1000 is on when @safe code may take a local's address into a scope
// pointer; no version identifier says so.
enum dip1000Enabled = __traits(compiles, () @safe { int x; scope int* p = &x; });

static if (dip1000Enabled)
{
    // Under DIP1000 a datagram's bytes cannot leave the value holding them,
    // neither returned nor assigned to a longer-lived slice, while reading
    // them in place is fine. (A nested function with a `ref` parameter
    // would have `return` inferred for it, so the checks use locals.)
    static assert(!__traits(compiles, {
        static const(ubyte)[] leak() @safe { UvReceived d; return d.bytes(); }
    }));
    static assert(!__traits(compiles, {
        static const(ubyte)[] leak() @safe
        {
            const(ubyte)[] outer;
            {
                UvReceived d;
                outer = d.bytes();
            }
            return outer;
        }
    }));
    static assert(__traits(compiles, {
        static size_t fine() @safe
        {
            UvReceived d;
            auto bytes = d.bytes();
            return bytes.length;
        }
    }));
}

void safeUdpLoopback()
{
    auto loop = UvLoop.create(testOptions());
    auto inbox = new UvInbox(64);
    check(inbox.capacity == 64, "the inbox's ring");
    auto sockets = safeOpen(loop, inbox);
    auto outbox = new UvOutbox(loop, 4, 64);
    check(outbox.slots == 4 && outbox.capacity == 64, "the outbox's shape");
    safeExchange(loop, inbox, outbox, sockets);
    // An element from anywhere but the loop is discarded by tag, never read
    // as a datagram.
    {
        RingElement forged;
        forged.tag = 77;
        forged.pointer = 0xDEAD;
        check(inbox.ring.tryPush(forged) == RingPush.pushed, "a forged element pushed by @system code");
    }
    safeAfterForgery(loop, inbox, outbox, sockets);
    // The registry's refusals: windows beyond the ring, and a zero window.
    bool threw;
    try inbox.options(3, 64);
    catch (Exception) threw = true;
    check(threw, "windows beyond the ring's capacity are refused");
    threw = false;
    try inbox.options(1, 0);
    catch (Exception) threw = true;
    check(threw, "a zero window is refused");
    auto report = loop.close();
    check(report.loopClose == 0 && report.abandoned == 0 && report.failure is null,
        "close report after the @safe surface");
    inbox.destroy();
    pass("the @safe surface on the loopback: inbox and outbox, values released by destruction, "
        ~ "by hand and by the next pop, a moved value, the held window, the blocking submit, "
        ~ "parsers from slices, a forged element discarded");
}

// Network memory (antfarm.secure_allocation): with AntfarmMimallocSecure,
// libuv allocates from the secure instance (installed before main), and by
// the end of the suite neither libuv nor ant_uv has freed memory the secure
// instance did not own: every allocation and free stayed paired. Without
// it, both are the C runtime and nothing is counted. udpLoopback checks
// that a receive window lies in the secure instance.
void networkMemory()
{
    check(uvAllocatorIsSecure() == secureAllocatorLinked(), "libuv's allocator follows the build");
    version (AntfarmMimallocSecure)
        check(secureMimallocVersion() == 30_700, "the secure instance is the pinned mimalloc");
    check(secureForeignFrees() == 0, "no foreign memory reached the secure allocator");
    pass("network memory: " ~ secureAllocatorName() ~ (uvAllocatorIsSecure() ? ", libuv included" : ""));
}

// ---- TCP streams --------------------------------------------------------------

UvSubmit writeWhenFree(UvOutbox outbox, int socket, scope const(ubyte)[] bytes) @safe
{
    immutable deadline = MonoTime.currTime + 10.seconds;
    for (;;)
    {
        immutable r = outbox.write(socket, bytes);
        if (r != UvSubmit.full || MonoTime.currTime >= deadline) return r;
        Thread.sleep(10.usecs);
    }
}

// Pop the next element within `timeout`, false when none comes.
bool popWithin(UvInbox inbox, ref UvReceived into, Duration timeout = 10.seconds) @safe
{
    immutable deadline = MonoTime.currTime + timeout;
    while (!inbox.tryPop(into))
    {
        if (MonoTime.currTime >= deadline) return false;
        Thread.sleep(100.usecs);
    }
    return true;
}

void tcpExercise(UvLoop loop, UvInbox inbox) @safe
{
    // A listener on any port.
    auto listenOptions = inbox.listenOptions(10, 8);
    listenOptions.bind = UvAddress.loopback4(0);
    auto listen = UvRequest.tcpListen(listenOptions);
    check(loop.submitAndBlock(listen) == UvSubmit.accepted && listen.succeeded, "listen");
    immutable listener = cast(int) listen.result;
    immutable port = cast(ushort) listen.size;
    check(port != 0, "the listener's port");

    // A connect, and the accept event naming the server-side stream and the
    // client's port. The accepted stream reads nothing until it is started;
    // a second start is refused.
    auto clientOptions = inbox.streamOptions(11, 4, 64);
    clientOptions.connect = UvAddress.loopback4(port);
    auto connect = UvRequest.tcpConnect(clientOptions);
    check(loop.submitAndBlock(connect) == UvSubmit.accepted && connect.succeeded, "connect");
    immutable client = cast(int) connect.result;
    immutable clientPort = cast(ushort) connect.size;
    check(client != listener && clientPort != 0, "the client's id and port");
    int server;
    {
        UvReceived d;
        check(popWithin(inbox, d) && !d.held && d.tag == 10
            && d.flags == UvDatagramFlag.accepted, "the accept event");
        check(d.peer.family == UvFamily.ipv4 && d.peer.port == clientPort, "the accepted peer");
        server = cast(int) d.socket;
        check(server != client && server != listener, "the accepted stream's id");
        check(loop.socketStats(listener).received == 1, "the listener counted it");
        check(!inbox.tryPop(d), "nothing else yet");
    }
    auto serverOptions = inbox.streamOptions(12, 4, 64);
    auto start = UvRequest.tcpStart(server, serverOptions);
    check(loop.submitAndBlock(start) == UvSubmit.accepted && start.result == server, "tcpStart");
    start = UvRequest.tcpStart(server, serverOptions);
    check(loop.submitAndBlock(start) == UvSubmit.accepted && start.result == UV_EINVAL,
        "a second start is refused");

    // Chunks both ways through the outbox, each naming its peer.
    auto outbox = new UvOutbox(loop, 4, 2048);
    check(outbox.write(client, cast(const(ubyte)[]) "hello") == UvSubmit.accepted, "client write");
    {
        UvReceived d;
        check(popWithin(inbox, d) && d.held && d.tag == 12 && d.socket == server, "the chunk's header");
        check(d.bytes == cast(const(ubyte)[]) "hello" && d.peer.port == clientPort,
            "the chunk and its peer");
        check(d.arrivalNanos > 0 && d.arrivalNanos <= UvLoop.nanos(), "stamped on arrival");
    }
    check(outbox.write(server, cast(const(ubyte)[]) "world") == UvSubmit.accepted, "server write");
    {
        UvReceived d;
        check(popWithin(inbox, d) && d.tag == 11 && d.bytes == cast(const(ubyte)[]) "world"
            && d.peer.port == port, "the reply chunk and the server's port");
    }

    // Back pressure: a kibibyte into a window of four chunks of 64 bytes.
    // Four chunks fill the window and the reader pauses; the values hold
    // them and nothing more arrives; destroying the values resumes the read
    // and the rest arrives, in order, nothing lost.
    auto big = pattern(7, 1024);
    check(writeWhenFree(outbox, client, big) == UvSubmit.accepted, "a kibibyte written");
    check(waitUntil(() => loop.socketStats(server).paused >= 1), "the reader paused");
    size_t got;
    {
        UvReceived[4] held;
        foreach (i; 0 .. 4)
        {
            check(popWithin(inbox, held[i]) && held[i].held && held[i].tag == 12, "a chunk held");
            check(held[i].bytes == big[got .. got + held[i].bytes.length], "the chunk in order");
            got += held[i].bytes.length;
        }
        check(got > 0 && got <= 4 * 64, "at most the window's bytes before the pause");
        Thread.sleep(5.msecs);
        UvReceived none;
        check(!inbox.tryPop(none), "nothing more while the values hold the window");
    }
    immutable deadline = MonoTime.currTime + 10.seconds;
    while (got < big.length)
    {
        UvReceived d;
        check(popWithin(inbox, d) && d.held, "a chunk after the release");
        check(d.bytes == big[got .. got + d.bytes.length], "the chunk in order after the release");
        got += d.bytes.length;
        check(MonoTime.currTime < deadline, "the rest arrived in time");
    }
    check(got == big.length, "every byte arrived");
    check(waitUntil(() => outbox.settle() == 0), "the writes published");
    check(outbox.failed == 0, "no write failed");

    // The client ends its side: the server sees the end of the stream and
    // can still write; a write on the shut side fails.
    auto shut = UvRequest.tcpShutdown(client);
    check(loop.submitAndBlock(shut) == UvSubmit.accepted && shut.succeeded, "client shutdown");
    {
        UvReceived d;
        check(popWithin(inbox, d) && !d.held && d.flags == UvDatagramFlag.endOfStream
            && d.socket == server && d.tag == 12, "end of stream on the server side");
    }
    check(outbox.write(server, cast(const(ubyte)[]) "after") == UvSubmit.accepted,
        "a write after the peer's shutdown");
    {
        UvReceived d;
        check(popWithin(inbox, d) && d.tag == 11 && d.bytes == cast(const(ubyte)[]) "after",
            "received after the shutdown of the other side");
    }
    {
        auto late = UvRequest.tcpWrite(client, cast(const(ubyte)[]) "late");
        check(loop.submitAndBlock(late) == UvSubmit.accepted && late.result < 0,
            "a write on the shut side fails");
    }

    // Closing the server's stream ends the client's; a write to a closed
    // stream is EBADF; udpClose refuses a stream.
    auto close = UvRequest.tcpClose(server);
    check(loop.submitAndBlock(close) == UvSubmit.accepted && close.succeeded, "server stream close");
    {
        UvReceived d;
        check(popWithin(inbox, d) && !d.held && d.flags == UvDatagramFlag.endOfStream
            && d.socket == client && d.tag == 11, "end of stream on the client after the close");
    }
    {
        auto w = UvRequest.tcpWrite(server, cast(const(ubyte)[]) "x");
        check(loop.submitAndBlock(w) == UvSubmit.accepted && w.result == UV_EBADF,
            "a write to a closed stream");
        auto wrong = UvRequest.udpClose(client);
        check(loop.submitAndBlock(wrong) == UvSubmit.accepted && wrong.result == UV_EINVAL,
            "udpClose refuses a stream");
    }
    close = UvRequest.tcpClose(client);
    check(loop.submitAndBlock(close) == UvSubmit.accepted && close.succeeded, "client close");

    // With the listener closed, a connect to its port fails and leaves the
    // table clean: a new listen takes a slot.
    close = UvRequest.tcpClose(listener);
    check(loop.submitAndBlock(close) == UvSubmit.accepted && close.succeeded, "listener close");
    auto refusedOptions = inbox.streamOptions(13, 4, 64);
    refusedOptions.connect = UvAddress.loopback4(port);
    auto refused = UvRequest.tcpConnect(refusedOptions);
    check(loop.submitAndBlock(refused) == UvSubmit.accepted && refused.result < 0,
        "a connect with no listener fails");
    listen = UvRequest.tcpListen(listenOptions);
    check(loop.submitAndBlock(listen) == UvSubmit.accepted && listen.succeeded,
        "listen again after the failures");
    close = UvRequest.tcpClose(cast(int) listen.result);
    check(loop.submitAndBlock(close) == UvSubmit.accepted && close.succeeded, "second listener close");
    outbox.close();
    check(inbox.unexpected == 0, "no unexpected elements");
}

void tcpLoopback()
{
    auto loop = UvLoop.create(testOptions());
    auto inbox = new UvInbox(64);
    tcpExercise(loop, inbox);
    auto report = loop.close();
    check(report.loopClose == 0 && report.abandoned == 0 && report.failure is null, "TCP close report");
    inbox.destroy();
    pass("TCP streams on the loopback: listen, the accept event, connect, chunks both ways with "
        ~ "their peers, the held window pausing and resuming the read, end of stream after a "
        ~ "shutdown and after a close, the refusals");
}

// A loop-thread Fiber served by the sockets' trigger: one trigger counts
// the listener's accept and the stream's chunk, and the Fiber waits on it
// instead of polling the inbox.
void tcpFiberTrigger()
{
    UvFibers fibers;
    UvInbox inbox;
    shared int finished;
    UvLoopOptions options = testOptions();
    options.start = () {
        auto loop = UvLoop.current;
        fibers = new UvFibers(loop);
        fibers.spawn(() @safe {
            auto domain = fibers.domain;
            auto trigger = new FiberGenerationTrigger(domain);
            inbox = new UvInbox(32);
            auto listenOptions = inbox.listenOptions(20, 4);
            listenOptions.bind = UvAddress.loopback4(0);
            listenOptions.trigger = trigger;
            auto listen = UvRequest.tcpListen(listenOptions);
            listen.event = new FiberEvent(domain);
            check(submitAndWait(loop, listen) == UvSubmit.accepted && listen.succeeded, "listen (Fiber)");
            auto clientOptions = inbox.streamOptions(21, 4, 64);
            clientOptions.connect = UvAddress.loopback4(cast(ushort) listen.size);
            auto connect = UvRequest.tcpConnect(clientOptions);
            connect.event = new FiberEvent(domain);
            check(submitAndWait(loop, connect) == UvSubmit.accepted && connect.succeeded, "connect (Fiber)");
            trigger.waitNext();
            UvReceived d;
            check(inbox.tryPop(d) && d.flags == UvDatagramFlag.accepted && d.tag == 20,
                "the accept woke the Fiber");
            immutable server = cast(int) d.socket;
            auto serverOptions = inbox.streamOptions(22, 4, 64);
            serverOptions.trigger = trigger;
            auto start = UvRequest.tcpStart(server, serverOptions);
            start.event = new FiberEvent(domain);
            check(submitAndWait(loop, start) == UvSubmit.accepted && start.result == server, "start (Fiber)");
            ubyte[5] hello = [104, 101, 108, 108, 111];
            auto write = UvRequest.tcpWrite(cast(int) connect.result, hello[]);
            write.event = new FiberEvent(domain);
            check(submitAndWait(loop, write) == UvSubmit.accepted && write.result == 5, "write (Fiber)");
            trigger.waitNext();
            check(inbox.tryPop(d) && d.held && d.tag == 22 && d.bytes == hello[], "the chunk woke the Fiber");
            d.release();
            foreach (socket; [server, cast(int) connect.result, cast(int) listen.result])
            {
                auto close = UvRequest.tcpClose(socket);
                close.event = new FiberEvent(domain);
                check(submitAndWait(loop, close) == UvSubmit.accepted && close.succeeded, "close (Fiber)");
            }
            atomicStore(finished, 1);
        });
    };
    options.step = () => fibers.step();
    options.stop = () { fibers.shutdown(); };
    auto loop = UvLoop.create(options);
    check(waitUntil(() => atomicLoad(finished) == 1), "the trigger-driven Fiber finished");
    auto report = loop.close();
    check(report.failure is null && report.loopClose == 0, "close after the trigger-driven Fiber");
    inbox.destroy();
    pass("a loop-thread Fiber woken by a listener's and a stream's trigger: accept, start, write, chunk");
}

void runNetTests()
{
    udpLoopback();
    safeUdpLoopback();
    tcpLoopback();
    tcpFiberTrigger();
}
