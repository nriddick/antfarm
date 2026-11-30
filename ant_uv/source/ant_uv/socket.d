/++
 + UDP and TCP sockets, receive windows, datagram/stream delivery, and DNS
 + resolution for `ant_uv`.
 +/
module ant_uv.socket;

import ant_fibers.scheduler : FiberGenerationTrigger;
import ant_uv.address : fromSockaddr, packAddress, toSockaddr, UvAddress;
import ant_uv.binding;
import ant_uv.loop : alreadyPublished, OpSlot, reqTrampoline, UvLoop;
import ant_uv.request : UvRequest;
import antfarm.ring : RingElement, RingPush, SlotRing;
import antfarm.secure_allocation : secureAllocateAligned64, secureCalloc, secureFree,
    secureFreeAligned64, secureMalloc;
import core.atomic;
import threadpool.hybrid : monoNanos;

/// How `udpOpen` opens a socket. The record is the caller's until the open
/// publishes; the ring and the strings must outlive the socket.
struct UvUdpOptions
{
    /// The local address. Port 0 takes any, and the open publishes the one
    /// bound as `size`.
    UvAddress bind;
    /// Optional peer: sends then omit the address, and errors the network
    /// reports about the peer reach the socket.
    UvAddress connect;
    /// The ring every datagram goes to, one element each. Its capacity must
    /// cover the windows of every socket that shares it.
    SlotRing!RingElement* completions;
    /// The element tag that names this socket on the ring.
    ulong tag;
    /// Receive buffers, fixed for the socket's life. A datagram arriving
    /// while every buffer is held is dropped and counted.
    uint window = 64;
    /// Data bytes per buffer. A larger datagram is cut to this and flagged.
    uint maxDatagram = 1472;
    /// `SO_REUSEADDR` at bind.
    bool reuseAddress;
    /// Allow broadcast sends.
    bool broadcast;
    /// An IPv6 bind takes no IPv4-mapped traffic.
    bool ipv6Only;
    /// Time to live; 0 leaves the OS default.
    int ttl;
    /// The kernel's receive buffer; 0 leaves the OS default.
    int receiveBufferSize;
    /// The kernel's send buffer; 0 leaves the OS default.
    int sendBufferSize;
    /// A multicast group to join, as text, or null.
    const(char)* multicastGroup;
    /// The interface address for the group, or null for the OS's choice.
    const(char)* multicastInterface;
    /// Advanced once per element the socket pushes on the ring, so a Fiber
    /// can `waitNext` and then pop; null for none. Kept alive by its owner.
    FiberGenerationTrigger trigger;
}

/// How `tcpListen`, `tcpConnect` and `tcpStart` set a socket up. The record
/// is the caller's until the request publishes; the ring must outlive the
/// socket.
struct UvTcpOptions
{
    /// `tcpListen`: the local address, port 0 for any. `tcpConnect`: an
    /// optional local address to bind first.
    UvAddress bind;
    /// `tcpConnect`: the peer.
    UvAddress connect;
    /// The ring the socket delivers to: one element per accepted connection
    /// for a listener; one per chunk or stream event for a stream.
    SlotRing!RingElement* completions;
    /// The element tag that names this socket on the ring.
    ulong tag;
    /// A stream's receive buffers, fixed for its life. When every buffer is
    /// held the loop stops reading, and resumes within about a millisecond
    /// of a release; nothing is dropped. A listener reserves `backlog` ring
    /// slots instead.
    uint window = 16;
    /// Data bytes per receive buffer: the most one chunk carries.
    uint chunkBytes = 4096;
    /// `tcpListen`: pending connections the kernel queues.
    int backlog = 128;
    /// Disable Nagle's algorithm so a write goes out at once. On by
    /// default: the streams carry control traffic that waits on nothing.
    bool noDelay = true;
    /// TCP keep-alive probes after this many idle seconds; 0 leaves them off.
    uint keepAliveSeconds;
    /// An IPv6 bind takes no IPv4-mapped traffic.
    bool ipv6Only;
    /// The kernel's receive buffer; 0 leaves the OS default.
    int receiveBufferSize;
    /// The kernel's send buffer; 0 leaves the OS default.
    int sendBufferSize;
    /// Advanced once per element the socket pushes on the ring, so a Fiber
    /// can `waitNext` and then pop; null for none. Kept alive by its owner.
    FiberGenerationTrigger trigger;
}

/// `UvDatagram.flags` bits, and the kinds of stream event. A stream event is
/// an element with `pointer` 0 and no buffer: `payload[0]` holds the socket
/// id in its low 32 bits and the kind above them, `payload[1]` the libuv
/// status of an error, and `payload[1 .. 4]` the peer of an accepted
/// connection (`unpackAddress`). `UvReceived` presents them by value.
enum UvDatagramFlag : uint
{
    /// The OS cut the datagram to the socket's `maxDatagram`.
    truncated = 1,
    /// A stream event: the peer ended its side. Reading stopped; the stream
    /// may still be written to until it is closed.
    endOfStream = 2,
    /// A stream event: reading failed with the libuv code in `status`, and
    /// stopped.
    streamError = 4,
    /// A listener's event: a connection was accepted as the stream named
    /// by `socket`, from `peer`. It reads nothing until `tcpStart`.
    accepted = 8,
}

/// The kind of a stream event, in bits 32 and up of its element's
/// `payload[0]`.
enum StreamEvent : uint
{
    /// A listener accepted a connection: the new stream's id and its peer.
    accepted = 1,
    /// The peer ended its side of the stream.
    endOfStream = 2,
    /// Reading failed with the libuv code in `payload[1]`.
    error = 3,
}

/// A received datagram: the first 64 bytes of one of its socket's receive
/// buffers, with the data at offset 64. The consumer's from the pop until
/// `release`. A stream's chunks use the same header, with `peer` the
/// stream's peer. `@safe` code never sees this type: it pops `UvReceived`
/// from a `UvInbox` (`ant_uv.safe`), which carries the same header by value
/// and releases the buffer once.
struct UvDatagram
{
    union
    {
        /// The loop's clock when libuv delivered it (`UvLoop.nanos`).
        long arrivalNanos;
        private UvDatagram* next_; // while on the window's free or return list
    }
    /// Data bytes, at most the socket's `maxDatagram`.
    uint length;
    /// `UvDatagramFlag` bits.
    uint flags;
    /// The sender.
    UvAddress peer;
    /// The socket id it arrived on.
    uint socket;
    private uint reserved_;
    private ReceiveWindow* window_;

    /// The data.
    inout(ubyte)[] bytes() inout nothrow @nogc
    {
        return (cast(inout(ubyte)*) &this)[UvDatagram.sizeof .. UvDatagram.sizeof + length];
    }

    /// Return the buffer to its socket's window, from any thread, once.
    void release() nothrow @nogc
    {
        if (window_ !is null) window_.release(&this);
    }
}

static assert(UvDatagram.sizeof == 64);

/// A socket's counters, read with `UvLoop.socketStats`.
struct UvSocketStats
{
    /// Elements delivered to the ring: datagrams, chunks and stream events,
    /// or a listener's accepted connections.
    ulong received;
    /// Datagrams lost to an exhausted window or a full ring; connections a
    /// listener refused because the table or its ring was full; stream
    /// elements a closed ring refused.
    ulong dropped;
    /// Delivered datagrams the OS cut to `maxDatagram`.
    ulong truncated;
    /// Receive and accept errors libuv reported.
    ulong errors;
    /// Sends and writes that succeeded.
    ulong sent;
    /// Sends and writes that failed.
    ulong sendErrors;
    /// Times a stream's reading paused on an exhausted window.
    ulong paused;
}

/// ditto
alias UvUdpStats = UvSocketStats;

package enum uint maxSockets = 256; // open sockets per loop, of every kind
package enum long pausedPollMs = 1; // how often a paused stream's window is rechecked
package enum size_t maxRingCommits = 64; // distinct rings sockets may deliver to

// A socket's receive window, for datagrams and for a stream's chunks, in
// network memory (antfarm.secure_allocation):
// `count` buffers of `stride` bytes, each a UvDatagram header and
// `maxDatagram` data bytes. The loop thread takes buffers from the free
// list; any thread returns them through the atomic list; the last reference
// frees the memory, so datagrams outlive a close.
package struct ReceiveWindow
{
    void* memory_;
    size_t stride_;
    uint count_;
    UvDatagram* free_;     // loop thread only
    UvDatagram* spare_;    // read into and discarded while the window is exhausted
    shared size_t remote_; // UvDatagram*, released from any thread
    shared uint refs_;     // datagrams held outside the window, plus one for the socket

    static ReceiveWindow* create(uint count, uint maxDatagram) nothrow @nogc
    {
        auto w = cast(ReceiveWindow*) secureCalloc(1, ReceiveWindow.sizeof);
        if (w is null) return null;
        w.stride_ = (UvDatagram.sizeof + maxDatagram + 63) & ~cast(size_t) 63;
        w.count_ = count;
        w.memory_ = secureAllocateAligned64(w.stride_ * (count + 1));
        if (w.memory_ is null)
        {
            secureFree(w);
            return null;
        }
        foreach_reverse (i; 0 .. count + 1)
        {
            auto d = cast(UvDatagram*)(cast(ubyte*) w.memory_ + i * w.stride_);
            *d = UvDatagram.init;
            d.window_ = w;
            if (i == count)
            {
                w.spare_ = d;
                continue;
            }
            d.next_ = w.free_;
            w.free_ = d;
        }
        atomicStore(w.refs_, 1u);
        return w;
    }

    // Loop thread: a free buffer, or null when the window is exhausted.
    UvDatagram* take() nothrow @nogc
    {
        if (free_ is null) collectReturned();
        auto d = free_;
        if (d !is null) free_ = d.next_;
        return d;
    }

    // Loop thread: true when no buffer is free, after collecting the ones
    // other threads returned.
    bool exhausted() nothrow @nogc
    {
        if (free_ is null) collectReturned();
        return free_ is null;
    }

    void collectReturned() nothrow @nogc
    {
        auto returned = cast(UvDatagram*) atomicExchange!(MemoryOrder.acq_rel)(&remote_, size_t(0));
        while (returned !is null)
        {
            auto next = returned.next_;
            returned.next_ = free_;
            free_ = returned;
            returned = next;
        }
    }

    // Loop thread: a buffer back without a datagram.
    void giveBack(UvDatagram* d) nothrow @nogc
    {
        d.next_ = free_;
        free_ = d;
    }

    // Any thread: a held datagram comes back.
    void release(UvDatagram* d) nothrow @nogc
    {
        for (;;)
        {
            immutable head = atomicLoad!(MemoryOrder.acq)(remote_);
            d.next_ = cast(UvDatagram*) head;
            if (cas(&remote_, head, cast(size_t) d)) break;
        }
        drop();
    }

    // One reference fewer; the last frees the window.
    void drop() nothrow @nogc
    {
        if (atomicFetchSub!(MemoryOrder.acq_rel)(refs_, 1u) == 1)
        {
            secureFreeAligned64(memory_);
            secureFree(&this);
        }
    }
}

package alias UdpWindow = ReceiveWindow;

package enum SocketKind : ubyte { udp, tcpListener, tcpStream }

// One entry of the loop's socket table: a UDP socket, a TCP listener or a
// TCP stream. `handle` is a uv_udp_t or a uv_tcp_t.
package struct Socket
{
    uv_handle_t* handle;
    ReceiveWindow* window;      // UDP, and a stream once it reads
    SlotRing!RingElement* ring;
    FiberGenerationTrigger trigger;
    UvLoop owner;
    UvRequest* closeRequest;
    OpSlot* connectSlot;        // a tcpConnect in flight
    UvAddress peer;             // a stream's peer, copied into each chunk
    ulong tag;
    ulong sequence;
    uint id;
    uint maxDatagram;           // a stream's chunkBytes
    uint committed;             // ring slots reserved: the window, or a listener's backlog
    SocketKind kind;
    bool inUse;
    bool closing;
    bool connected;             // UDP: a peer was connected; stream: the connection is up
    bool reading;               // stream: uv_read_start done
    bool paused;                // stream: reading stopped on an exhausted window
    bool ended;                 // stream: end of stream or an error was delivered
    shared UvSocketStats stats;

    uv_udp_t* udp() nothrow @nogc { return cast(uv_udp_t*) handle; }
    uv_tcp_t* tcp() nothrow @nogc { return cast(uv_tcp_t*) handle; }
    uv_stream_t* stream() nothrow @nogc { return cast(uv_stream_t*) handle; }
}

// Windows reserved on one ring by the sockets that share it.
package struct RingCommit
{
    SlotRing!RingElement* ring;
    uint committed;
}

// ---- shared socket helpers -------------------------------------------------

package Socket* socketAt(UvLoop loop, int id) nothrow @nogc
{
    if (id < 0 || id >= maxSockets) return null;
    auto s = &loop.sockets_[id];
    return s.inUse ? s : null;
}

// A fresh table entry, not yet in use, or null when the table is full.
package Socket* allocateSocket(UvLoop loop, SocketKind kind) nothrow @nogc
{
    foreach (i; 0 .. maxSockets)
    {
        auto s = &loop.sockets_[i];
        if (s.inUse) continue;
        *s = Socket.init;
        s.owner = loop;
        s.id = i;
        s.kind = kind;
        return s;
    }
    return null;
}

// Reserve `window` elements of `ring` for a socket: false when the ring
// could not hold the windows that would share it, or the table is full.
package bool commitRing(UvLoop loop, SlotRing!RingElement* ring, uint window) nothrow @nogc
{
    RingCommit* entry = null;
    foreach (ref c; loop.ringCommits_)
        if (c.ring is ring)
        {
            entry = &c;
            break;
        }
    if (entry is null)
        foreach (ref c; loop.ringCommits_)
            if (c.ring is null)
            {
                entry = &c;
                break;
            }
    if (entry is null) return false;
    immutable total = cast(ulong) entry.committed + window;
    if (total > ring.capacity) return false;
    entry.ring = ring;
    entry.committed = cast(uint) total;
    return true;
}

package void uncommitRing(UvLoop loop, SlotRing!RingElement* ring, uint window) nothrow @nogc
{
    foreach (ref c; loop.ringCommits_)
        if (c.ring is ring)
        {
            c.committed -= window;
            if (c.committed == 0) c.ring = null;
            return;
        }
}

// Allocate a socket entry and reserve `reserve` slots on `completions`,
// rolling back on failure.
package int acquireRingSocket(UvLoop loop, SocketKind kind,
    const(SlotRing!RingElement)* completions, ulong tag,
    const(FiberGenerationTrigger) trigger, uint reserve, out Socket* s) nothrow @nogc
{
    s = allocateSocket(loop, kind);
    if (s is null) return UV_EMFILE;
    // The options record is read-only; the ring and trigger it names belong to the application.
    auto ring = cast(SlotRing!RingElement*) completions;
    if (!commitRing(loop, ring, reserve))
    {
        *s = Socket.init;
        s = null;
        return UV_ENOBUFS;
    }
    s.ring = ring;
    s.tag = tag;
    s.trigger = cast(FiberGenerationTrigger) trigger;
    s.committed = reserve;
    return 0;
}

// Apply optional kernel receive/send buffer sizes to any libuv socket handle.
package int applySocketBufferSizes(uv_handle_t* handle, int receiveBufferSize, int sendBufferSize)
    nothrow @nogc
{
    int rc = 0;
    if (receiveBufferSize != 0)
    {
        int value = receiveBufferSize;
        rc = uv_recv_buffer_size(handle, &value);
    }
    if (rc == 0 && sendBufferSize != 0)
    {
        int value = sendBufferSize;
        rc = uv_send_buffer_size(handle, &value);
    }
    return rc;
}

// Undo a setup that failed before the entry was in use: an initialized
// handle is closed and freed by libuv; the window and the ring
// reservation go now.
package void discardSocket(UvLoop loop, Socket* s) nothrow @nogc
{
    if (s.handle !is null)
    {
        uv_handle_set_data(s.handle, null);
        uv_close(s.handle, &onHandleFreed);
        s.handle = null;
    }
    if (s.window !is null)
    {
        s.window.drop();
        s.window = null;
    }
    if (s.ring !is null && s.committed != 0) uncommitRing(loop, s.ring, s.committed);
    *s = Socket.init;
}

// udpClose and tcpClose: the request publishes from the close callback.
package void closeSocket(UvLoop loop, UvRequest* request, bool stream) nothrow @nogc
{
    auto s = socketAt(loop, request.file);
    if (s is null || s.closing)
    {
        loop.publish(request, UV_EBADF, 0);
        return;
    }
    if ((s.kind == SocketKind.udp) == stream)
    {
        loop.publish(request, UV_EINVAL, 0);
        return;
    }
    s.closeRequest = request;
    beginSocketClose(loop, s);
}

package void beginSocketClose(UvLoop loop, Socket* s) nothrow @nogc
{
    s.closing = true;
    ++loop.socketsClosing_;
    if (s.kind == SocketKind.udp)
        uv_udp_recv_stop(s.udp);
    else if (s.reading)
    {
        uv_read_stop(s.stream);
        s.reading = false;
    }
    if (s.paused)
    {
        s.paused = false;
        --loop.pausedStreams_;
    }
    uv_close(s.handle, &socketTrampoline!(uv_handle_t, socketClosed));
}

// libuv's close callback: the handle is gone; a window goes with the
// last buffer the application returns.
package void socketClosed(Socket* s) nothrow @nogc
{
    auto loop = s.owner;
    secureFree(s.handle);
    s.handle = null;
    if (s.ring !is null && s.committed != 0) uncommitRing(loop, s.ring, s.committed);
    if (s.window !is null)
    {
        s.window.drop();
        s.window = null;
    }
    auto request = s.closeRequest;
    s.closeRequest = null;
    s.inUse = false;
    s.closing = false;
    --loop.socketsClosing_;
    if (request !is null) loop.publish(request, 0, 0);
}

package void closeAllSockets(UvLoop loop) nothrow @nogc
{
    if (loop.sockets_ is null) return;
    foreach (i; 0 .. maxSockets)
    {
        auto s = &loop.sockets_[i];
        if (s.inUse && !s.closing) beginSocketClose(loop, s);
    }
}

private UvDatagram* bufferFromUvBuf(const(uv_buf_t)* buf) nothrow @nogc
{
    return buf !is null && buf.base !is null
        ? cast(UvDatagram*)(buf.base - UvDatagram.sizeof) : null;
}

// Populate a received buffer's header, pack its RingElement, acquire a window
// reference, and push to the socket's ring (directly for UDP, or through
// `deliver` for TCP streams), rolling back and giving the buffer back if
// delivery fails.
package void pushReceivedBuffer(Socket* s, UvDatagram* d, uint length, uint flags,
    ref const UvAddress peer, bool deferWhenFull) nothrow @nogc
{
    d.arrivalNanos = monoNanos();
    d.length = length;
    d.flags = flags;
    d.peer = peer;
    d.socket = s.id;
    RingElement e;
    e.tag = s.tag;
    e.generation = ++s.sequence;
    e.pointer = cast(ulong) cast(size_t) d;
    e.payload[0] = d.length | (cast(ulong) d.flags << 32);
    e.payload[1] = cast(ulong) d.arrivalNanos;
    e.payload[2] = s.id;
    atomicFetchAdd!(MemoryOrder.acq_rel)(s.window.refs_, 1u);
    bool delivered;
    if (deferWhenFull)
        delivered = s.owner.deliver(s.ring, e, s.trigger);
    else if (s.ring.tryPush(e) == RingPush.pushed)
    {
        if (s.trigger !is null) s.trigger.advance();
        delivered = true;
    }
    if (delivered)
    {
        atomicOp!"+="(s.stats.received, 1);
        if (flags & UvDatagramFlag.truncated) atomicOp!"+="(s.stats.truncated, 1);
        return;
    }
    // Never the last reference: the socket holds one while open.
    atomicFetchSub!(MemoryOrder.acq_rel)(s.window.refs_, 1u);
    s.window.giveBack(d);
    atomicOp!"+="(s.stats.dropped, 1);
}

// Shared completion for async `uv_udp_send` and `uv_write` operations.
package void finishSocketSend(UvLoop loop, OpSlot* slot, int status) nothrow @nogc
{
    auto s = socketAt(loop, slot.file);
    if (s !is null)
    {
        if (status < 0) atomicOp!"+="(s.stats.sendErrors, 1);
        else atomicOp!"+="(s.stats.sent, 1);
    }
    auto request = slot.request;
    slot.request = null;
    loop.releaseSlot(slot);
    if (request !is null) loop.publish(request, status < 0 ? status : cast(long) request.length, 0);
}

// ---- UDP sockets -----------------------------------------------------------

// On the loop thread, inside libuv's receive callback: deliver one datagram,
// hand back an empty buffer, or count an error.
package void deliverDatagram(Socket* s, ptrdiff_t nread, const(uv_buf_t)* buf,
    const(sockaddr)* addr, uint flags) nothrow @nogc
{
    auto d = bufferFromUvBuf(buf);
    immutable spare = d !is null && d is s.window.spare_;
    if (nread == 0 && addr is null)
    {
        if (d !is null && !spare) s.window.giveBack(d);
        return;
    }
    if (nread < 0)
    {
        if (d !is null && !spare) s.window.giveBack(d);
        atomicOp!"+="(s.stats.errors, 1);
        return;
    }
    if (d is null) return;
    if (spare)
    {
        // The window was exhausted: the datagram was read so the socket moves
        // on, and is discarded.
        atomicOp!"+="(s.stats.dropped, 1);
        return;
    }
    immutable peer = fromSockaddr(addr);
    immutable dflags = (flags & UV_UDP_PARTIAL) != 0 ? UvDatagramFlag.truncated : 0;
    pushReceivedBuffer(s, d, cast(uint) nread, dflags, peer, false);
}

// udpOpen is synchronous on the loop thread: it publishes before it returns.
package void openUdp(UvLoop loop, UvRequest* request) nothrow @nogc
{
    auto o = request.udpOptions;
    Socket* s;
    int rc = acquireRingSocket(loop, SocketKind.udp, o.completions, o.tag, o.trigger, o.window, s);
    if (rc < 0)
    {
        loop.publish(request, rc, 0);
        return;
    }
    s.maxDatagram = o.maxDatagram;
    s.handle = cast(uv_handle_t*) secureMalloc(uv_handle_size(uv_handle_type.UV_UDP));
    s.window = ReceiveWindow.create(o.window, o.maxDatagram);
    rc = s.handle is null || s.window is null ? UV_ENOMEM : uv_udp_init(loop.loop_, s.udp);
    if (rc < 0)
    {
        secureFree(s.handle); // not initialized: nothing in libuv refers to it
        s.handle = null;
        discardSocket(loop, s);
        loop.publish(request, rc, 0);
        return;
    }
    uv_handle_set_data(s.handle, s);
    ushort port;
    rc = configureUdp(s, o, port);
    if (rc < 0)
    {
        discardSocket(loop, s);
        loop.publish(request, rc, 0);
        return;
    }
    s.inUse = true;
    loop.publish(request, s.id, port);
}

// Bind, options, connect, read back the port, and start receiving.
package int configureUdp(Socket* s, const(UvUdpOptions)* o, out ushort port) nothrow @nogc
{
    sockaddr_storage storage;
    if (toSockaddr(o.bind, &storage) == 0) return UV_EINVAL;
    immutable flags = (o.ipv6Only ? UV_UDP_IPV6ONLY : 0) | (o.reuseAddress ? UV_UDP_REUSEADDR : 0);
    int rc = uv_udp_bind(s.udp, cast(const(sockaddr)*) &storage, flags);
    if (rc == 0 && o.broadcast) rc = uv_udp_set_broadcast(s.udp, 1);
    if (rc == 0 && o.ttl != 0) rc = uv_udp_set_ttl(s.udp, o.ttl);
    if (rc == 0) rc = applySocketBufferSizes(s.handle, o.receiveBufferSize, o.sendBufferSize);
    if (rc == 0 && o.multicastGroup !is null)
        rc = uv_udp_set_membership(s.udp, o.multicastGroup, o.multicastInterface,
            uv_membership.UV_JOIN_GROUP);
    if (rc == 0 && o.connect.valid)
    {
        sockaddr_storage peer;
        if (toSockaddr(o.connect, &peer) == 0) rc = UV_EINVAL;
        else rc = uv_udp_connect(s.udp, cast(const(sockaddr)*) &peer);
        s.connected = rc == 0;
    }
    if (rc == 0)
    {
        int length = sockaddr_storage.sizeof;
        rc = uv_udp_getsockname(s.udp, cast(sockaddr*) &storage, &length);
        if (rc == 0) port = fromSockaddr(cast(const(sockaddr)*) &storage).port;
    }
    if (rc == 0)
        rc = uv_udp_recv_start(s.udp, &onWindowAlloc!true,
            &socketTrampoline!(uv_udp_t, deliverDatagram, ptrdiff_t, const(uv_buf_t)*,
                const(sockaddr)*, uint));
    return rc;
}

// A send goes out at once when the socket can take it, and publishes
// here; otherwise it waits in libuv with the slot.
package int sendUdp(UvLoop loop, OpSlot* slot, UvRequest* request) nothrow @nogc
{
    auto s = socketAt(loop, request.file);
    if (s is null || s.closing || s.kind != SocketKind.udp) return UV_EBADF;
    sockaddr_storage storage;
    const(sockaddr)* addr = null;
    if (!s.connected)
    {
        if (toSockaddr(request.address, &storage) == 0) return UV_EINVAL;
        addr = cast(const(sockaddr)*) &storage;
    }
    if (request.stampAt != uint.max)
    {
        immutable now = monoNanos();
        foreach (i; 0 .. 8)
            request.buffer[request.stampAt + i] = cast(ubyte)(now >> (8 * i));
    }
    auto buf = UvLoop.makeBuf(request.buffer, request.length);
    immutable n = uv_udp_try_send(s.udp, &buf, 1, addr);
    if (n >= 0)
    {
        atomicOp!"+="(s.stats.sent, 1);
        slot.request = null;
        loop.finishSlot(slot);
        loop.publish(request, n, 0);
        return alreadyPublished;
    }
    if (n != UV_EAGAIN)
    {
        atomicOp!"+="(s.stats.sendErrors, 1);
        return n;
    }
    slot.file = request.file;
    immutable rc = UvLoop.armed(slot, uv_udp_send(cast(uv_udp_send_t*) slot.uv, s.udp, &buf, 1,
        addr, &reqTrampoline!(uv_udp_send_t, finishSocketSend, int)));
    if (rc < 0) atomicOp!"+="(s.stats.sendErrors, 1);
    return rc;
}

// ---- TCP streams -----------------------------------------------------------

// A TCP handle initialized on the loop and named by `s`; the libuv code
// when that fails.
package int initTcp(UvLoop loop, Socket* s) nothrow @nogc
{
    s.handle = cast(uv_handle_t*) secureMalloc(uv_handle_size(uv_handle_type.UV_TCP));
    if (s.handle is null) return UV_ENOMEM;
    immutable rc = uv_tcp_init(loop.loop_, s.tcp);
    if (rc < 0)
    {
        secureFree(s.handle);
        s.handle = null;
        return rc;
    }
    uv_handle_set_data(s.handle, s);
    return 0;
}

package int bindTcp(Socket* s, ref const UvAddress address, bool ipv6Only, out ushort port)
    nothrow @nogc
{
    sockaddr_storage storage;
    if (toSockaddr(address, &storage) == 0) return UV_EINVAL;
    int rc = uv_tcp_bind(s.tcp, cast(const(sockaddr)*) &storage, ipv6Only ? UV_TCP_IPV6ONLY : 0);
    if (rc < 0) return rc;
    return localPort(s, port);
}

package int localPort(Socket* s, out ushort port) nothrow @nogc
{
    sockaddr_storage storage;
    int length = sockaddr_storage.sizeof;
    immutable rc = uv_tcp_getsockname(s.tcp, cast(sockaddr*) &storage, &length);
    if (rc == 0) port = fromSockaddr(cast(const(sockaddr)*) &storage).port;
    return rc;
}

// Nagle, keep-alive and the kernel buffers, on a connected stream.
package int applyStreamOptions(Socket* s, const(UvTcpOptions)* o) nothrow @nogc
{
    int rc = uv_tcp_nodelay(s.tcp, o.noDelay ? 1 : 0);
    if (rc == 0 && o.keepAliveSeconds != 0) rc = uv_tcp_keepalive(s.tcp, 1, o.keepAliveSeconds);
    if (rc == 0) rc = applySocketBufferSizes(s.handle, o.receiveBufferSize, o.sendBufferSize);
    return rc;
}

// Give a stream its ring and window and start reading; undone on failure.
package int startReading(UvLoop loop, Socket* s, const(UvTcpOptions)* o) nothrow @nogc
{
    auto ring = cast(SlotRing!RingElement*) o.completions;
    if (!commitRing(loop, ring, o.window)) return UV_ENOBUFS;
    auto window = ReceiveWindow.create(o.window, o.chunkBytes);
    if (window is null)
    {
        uncommitRing(loop, ring, o.window);
        return UV_ENOMEM;
    }
    s.ring = ring;
    s.tag = o.tag;
    s.trigger = cast(FiberGenerationTrigger) o.trigger; // the record is const, the trigger is the owner's
    s.committed = o.window;
    s.maxDatagram = o.chunkBytes;
    s.window = window;
    int rc = applyStreamOptions(s, o);
    if (rc == 0)
        rc = uv_read_start(s.stream, &onWindowAlloc!false,
            &socketTrampoline!(uv_stream_t, streamRead, ptrdiff_t, const(uv_buf_t)*));
    if (rc < 0)
    {
        window.drop();
        uncommitRing(loop, ring, o.window);
        s.window = null;
        s.ring = null;
        s.trigger = null;
        s.committed = 0;
        return rc;
    }
    s.reading = true;
    return 0;
}

// tcpListen is synchronous on the loop thread.
package void listenTcp(UvLoop loop, UvRequest* request) nothrow @nogc
{
    auto o = request.tcpOptions;
    Socket* s;
    int rc = acquireRingSocket(loop, SocketKind.tcpListener, o.completions, o.tag, o.trigger,
        cast(uint) o.backlog, s);
    if (rc < 0)
    {
        loop.publish(request, rc, 0);
        return;
    }
    ushort port;
    rc = initTcp(loop, s);
    if (rc == 0) rc = bindTcp(s, o.bind, o.ipv6Only, port);
    if (rc == 0)
        rc = uv_listen(s.stream, o.backlog, &socketTrampoline!(uv_stream_t, connection, int));
    if (rc < 0)
    {
        discardSocket(loop, s);
        loop.publish(request, rc, 0);
        return;
    }
    s.inUse = true;
    loop.publish(request, s.id, port);
}

// libuv's connection callback on a listener: accept into a new table
// entry and tell the ring, or take the connection and close it when
// there is no room, so the kernel's queue moves on.
package void connection(Socket* listener, int status) nothrow @nogc
{
    auto loop = listener.owner;
    if (status < 0)
    {
        atomicOp!"+="(listener.stats.errors, 1);
        return;
    }
    auto s = allocateSocket(loop, SocketKind.tcpStream);
    if (s is null)
    {
        refuseConnection(loop, listener);
        return;
    }
    int rc = initTcp(loop, s);
    if (rc == 0) rc = uv_accept(listener.stream, s.stream);
    if (rc < 0)
    {
        discardSocket(loop, s);
        atomicOp!"+="(listener.stats.errors, 1);
        return;
    }
    s.connected = true;
    s.inUse = true;
    sockaddr_storage storage;
    int length = sockaddr_storage.sizeof;
    if (uv_tcp_getpeername(s.tcp, cast(sockaddr*) &storage, &length) == 0)
        s.peer = fromSockaddr(cast(const(sockaddr)*) &storage);
    RingElement e;
    e.tag = listener.tag;
    e.generation = ++listener.sequence;
    e.payload[0] = s.id | (cast(ulong) StreamEvent.accepted << 32);
    packAddress(s.peer, e.payload);
    if (listener.ring.tryPush(e) == RingPush.pushed)
    {
        atomicOp!"+="(listener.stats.received, 1);
        if (listener.trigger !is null) listener.trigger.advance();
        return;
    }
    // The ring would not take it: the connection is closed, as a
    // dropped datagram is discarded.
    atomicOp!"+="(listener.stats.dropped, 1);
    beginSocketClose(loop, s);
}

package void refuseConnection(UvLoop loop, Socket* listener) nothrow @nogc
{
    auto h = cast(uv_tcp_t*) secureMalloc(uv_handle_size(uv_handle_type.UV_TCP));
    if (h is null || uv_tcp_init(loop.loop_, h) < 0)
    {
        secureFree(h);
        atomicOp!"+="(listener.stats.errors, 1);
        return;
    }
    cast(void) uv_accept(listener.stream, cast(uv_stream_t*) h);
    uv_close(cast(uv_handle_t*) h, &onHandleFreed);
    atomicOp!"+="(listener.stats.dropped, 1);
}

// tcpStart is synchronous on the loop thread.
package void startTcp(UvLoop loop, UvRequest* request) nothrow @nogc
{
    auto s = socketAt(loop, request.file);
    if (s is null || s.closing || s.kind != SocketKind.tcpStream)
    {
        loop.publish(request, UV_EBADF, 0);
        return;
    }
    if (s.reading || s.ring !is null || !s.connected)
    {
        loop.publish(request, UV_EINVAL, 0);
        return;
    }
    immutable rc = startReading(loop, s, request.tcpOptions);
    loop.publish(request, rc < 0 ? rc : s.id, 0);
}

// A connect takes a slot for its uv_connect_t; the socket is in the
// table from here, so a close can reach it, and reads nothing yet.
package int connectTcp(UvLoop loop, OpSlot* slot, UvRequest* request) nothrow @nogc
{
    auto o = request.tcpOptions;
    auto s = allocateSocket(loop, SocketKind.tcpStream);
    if (s is null) return UV_EMFILE;
    ushort port;
    int rc = initTcp(loop, s);
    if (rc == 0 && o.bind.valid) rc = bindTcp(s, o.bind, o.ipv6Only, port);
    sockaddr_storage peer;
    if (rc == 0 && toSockaddr(o.connect, &peer) == 0) rc = UV_EINVAL;
    if (rc < 0)
    {
        discardSocket(loop, s);
        return rc;
    }
    s.peer = o.connect;
    s.connectSlot = slot;
    s.inUse = true;
    slot.file = s.id;
    rc = UvLoop.armed(slot, uv_tcp_connect(cast(uv_connect_t*) slot.uv, s.tcp,
        cast(const(sockaddr)*) &peer, &reqTrampoline!(uv_connect_t, tcpConnected, int)));
    if (rc < 0)
    {
        s.connectSlot = null;
        s.inUse = false;
        discardSocket(loop, s);
    }
    return rc;
}

package void tcpConnected(UvLoop loop, OpSlot* slot, int status) nothrow @nogc
{
    auto s = socketAt(loop, slot.file);
    auto request = slot.request;
    slot.request = null;
    loop.releaseSlot(slot);
    if (s !is null) s.connectSlot = null;
    if (s is null || s.closing)
    {
        // Closed while connecting: the close publishes on its own.
        if (request !is null) loop.publish(request, status < 0 ? status : UV_ECANCELED, 0);
        return;
    }
    if (status < 0)
    {
        beginSocketClose(loop, s); // no close request: the entry frees itself
        if (request !is null) loop.publish(request, status, 0);
        return;
    }
    s.connected = true;
    ushort port;
    int rc = request is null ? UV_ECANCELED : startReading(loop, s, request.tcpOptions);
    if (rc == 0) rc = localPort(s, port);
    if (rc < 0)
    {
        beginSocketClose(loop, s);
        if (request !is null) loop.publish(request, rc, 0);
        return;
    }
    loop.publish(request, s.id, port);
}

// libuv's read callback on a stream: deliver a chunk, deliver the end or
// an error as an event, or pause on an exhausted window.
package void streamRead(Socket* s, ptrdiff_t nread, const(uv_buf_t)* buf) nothrow @nogc
{
    auto loop = s.owner;
    auto d = bufferFromUvBuf(buf);
    if (nread == 0)
    {
        if (d !is null) s.window.giveBack(d);
        return;
    }
    if (nread == UV_ENOBUFS)
    {
        // The alloc callback found no buffer; pause until one returns.
        pauseStream(loop, s);
        return;
    }
    if (nread < 0)
    {
        if (d !is null) s.window.giveBack(d);
        stopStream(loop, s);
        if (nread != UV_EOF) atomicOp!"+="(s.stats.errors, 1);
        pushStreamEvent(s, nread == UV_EOF ? StreamEvent.endOfStream : StreamEvent.error, nread);
        return;
    }
    if (d is null) return;
    // A full ring holds the chunk in the pending queue, in order, rather
    // than dropping it; a closed ring has no consumer, and the chunk is
    // discarded and counted.
    pushReceivedBuffer(s, d, cast(uint) nread, 0, s.peer, true);
    if (s.window.exhausted()) pauseStream(loop, s);
}

package void pauseStream(UvLoop loop, Socket* s) nothrow @nogc
{
    if (s.paused || !s.reading) return;
    uv_read_stop(s.stream);
    s.paused = true;
    ++loop.pausedStreams_;
    atomicOp!"+="(s.stats.paused, 1);
}

package void stopStream(UvLoop loop, Socket* s) nothrow @nogc
{
    if (s.reading)
    {
        uv_read_stop(s.stream);
        s.reading = false;
    }
    if (s.paused)
    {
        s.paused = false;
        --loop.pausedStreams_;
    }
    s.ended = true;
}

// Resume every paused stream whose window has a buffer again. Called
// each loop iteration; the iteration's deadline is capped while any
// stream is paused, since a release says nothing to the loop.
package bool resumePaused(UvLoop loop) nothrow @nogc
{
    if (loop.pausedStreams_ == 0) return false;
    bool progress;
    foreach (i; 0 .. maxSockets)
    {
        auto s = &loop.sockets_[i];
        if (!s.inUse || !s.paused || s.closing) continue;
        if (s.window.exhausted()) continue;
        s.paused = false;
        --loop.pausedStreams_;
        progress = true;
        immutable rc = uv_read_start(s.stream, &onWindowAlloc!false,
            &socketTrampoline!(uv_stream_t, streamRead, ptrdiff_t, const(uv_buf_t)*));
        if (rc < 0)
        {
            stopStream(loop, s);
            atomicOp!"+="(s.stats.errors, 1);
            pushStreamEvent(s, StreamEvent.error, rc);
        }
    }
    return progress;
}

package void pushStreamEvent(Socket* s, StreamEvent kind, long status) nothrow @nogc
{
    RingElement e;
    e.tag = s.tag;
    e.generation = ++s.sequence;
    e.payload[0] = s.id | (cast(ulong) kind << 32);
    e.payload[1] = cast(ulong) status;
    if (s.owner.deliver(s.ring, e, s.trigger)) atomicOp!"+="(s.stats.received, 1);
    else atomicOp!"+="(s.stats.dropped, 1);
}

// A write goes out at once when the socket takes all of it, and
// publishes here; otherwise the rest waits in libuv with the slot.
package int writeTcp(UvLoop loop, OpSlot* slot, UvRequest* request) nothrow @nogc
{
    auto s = socketAt(loop, request.file);
    if (s is null || s.closing || s.kind != SocketKind.tcpStream || !s.connected) return UV_EBADF;
    auto buf = UvLoop.makeBuf(request.buffer, request.length);
    immutable n = request.length == 0 ? 0 : uv_try_write(s.stream, &buf, 1);
    if (n >= 0 && cast(size_t) n == request.length)
    {
        atomicOp!"+="(s.stats.sent, 1);
        slot.request = null;
        loop.finishSlot(slot);
        loop.publish(request, n, 0);
        return alreadyPublished;
    }
    if (n < 0 && n != UV_EAGAIN)
    {
        atomicOp!"+="(s.stats.sendErrors, 1);
        return n;
    }
    immutable written = n > 0 ? cast(size_t) n : 0;
    slot.file = request.file;
    auto rest = UvLoop.makeBuf(request.buffer + written, request.length - written);
    immutable rc = UvLoop.armed(slot, uv_write(cast(uv_write_t*) slot.uv, s.stream, &rest, 1,
        &reqTrampoline!(uv_write_t, finishSocketSend, int)));
    if (rc < 0) atomicOp!"+="(s.stats.sendErrors, 1);
    return rc;
}

package int shutdownTcp(UvLoop loop, OpSlot* slot, UvRequest* request) nothrow @nogc
{
    auto s = socketAt(loop, request.file);
    if (s is null || s.closing || s.kind != SocketKind.tcpStream || !s.connected) return UV_EBADF;
    slot.file = request.file;
    return UvLoop.armed(slot, uv_shutdown(cast(uv_shutdown_t*) slot.uv, s.stream,
        &reqTrampoline!(uv_shutdown_t, tcpShutdownDone, int)));
}

package void tcpShutdownDone(UvLoop loop, OpSlot* slot, int status) nothrow @nogc
{
    auto request = slot.request;
    slot.request = null;
    loop.releaseSlot(slot);
    if (request !is null) loop.publish(request, status, 0);
}

// ---- DNS resolution --------------------------------------------------------

package int startResolve(UvLoop loop, OpSlot* slot, UvRequest* request) nothrow @nogc
{
    addrinfo hints;
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    return UvLoop.armed(slot, uv_getaddrinfo(loop.loop_, cast(uv_getaddrinfo_t*) slot.uv,
        &reqTrampoline!(uv_getaddrinfo_t, resolved, int, addrinfo*), request.path, null, &hints));
}

package void resolved(UvLoop loop, OpSlot* slot, int status, addrinfo* found) nothrow @nogc
{
    auto request = slot.request;
    long result = status;
    if (status == 0 && request !is null)
    {
        auto into = (cast(UvAddress*) request.buffer)[0 .. request.length];
        size_t n;
        for (auto ai = found; ai !is null && n < into.length; ai = ai.ai_next)
        {
            auto a = fromSockaddr(ai.ai_addr);
            if (!a.valid) continue;
            a.port = request.address.port;
            into[n++] = a;
        }
        result = cast(long) n;
    }
    if (found !is null) uv_freeaddrinfo(found);
    slot.request = null;
    loop.releaseSlot(slot);
    if (request !is null) loop.publish(request, result, 0);
}

// ---- socket callbacks: C linkage, nothrow, @nogc ---------------------------

// Allocate a receive buffer from the socket's window. UDP falls back to the
// spare buffer so the datagram is drained and discarded; TCP streams return an
// empty buffer so libuv reports UV_ENOBUFS and reading pauses until a release.
package extern (C) void onWindowAlloc(bool useSpare)(uv_handle_t* handle, size_t, uv_buf_t* buf)
    nothrow @nogc
{
    auto s = cast(Socket*) uv_handle_get_data(handle);
    auto d = s.window.take();
    if (d is null)
    {
        static if (useSpare)
            d = s.window.spare_;
        else
        {
            buf.base = null;
            buf.len = 0;
            return;
        }
    }
    buf.base = cast(char*) d + UvDatagram.sizeof;
    buf.len = cast(typeof(buf.len)) s.maxDatagram;
}

// A socket handle whose setup failed after its init, or a connection
// refused for want of a table entry: nothing else refers to it.
package extern (C) void onHandleFreed(uv_handle_t* handle) nothrow @nogc
{
    secureFree(handle);
}

package extern (C) void socketTrampoline(Handle, alias fn, Args...)(Handle* handle, Args args)
    nothrow @nogc
{
    auto s = cast(Socket*) uv_handle_get_data(cast(uv_handle_t*) handle);
    fn(s, args);
}
