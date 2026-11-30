/++
 + Request types, submission states, `UvRequest` factories, `UvBuffer`, and
 + request validation for `ant_uv`.
 +/
module ant_uv.request;

import ant_fibers.scheduler : FiberEvent, FiberGenerationTrigger;
import ant_uv.address : UvAddress;
import ant_uv.binding : uv_err_name;
import ant_uv.socket : UvTcpOptions, UvUdpOptions;
// The allocator a readFile takes, shared with the actor runtimes; its
// mimalloc v3 adapter is antfarm.actors.mimalloc.mimallocV3ActorAllocator.
public import antfarm.actors.actor : ActorAllocator;
import antfarm.ring : RingElement, SlotRing;
import core.atomic;
import core.stdc.string : strlen;
import std.string : toStringz;

/// What a `UvRequest` asks the loop thread to do.
enum UvOp : ubyte
{
    /// Nothing: published on the loop thread when it is dequeued, in order
    /// with the requests around it. Takes no credit.
    nop,
    /// Published `timeoutMs` milliseconds of loop time after it starts.
    timer,
    /// `uv_fs_open(path, flags, mode)`; `result` is the file.
    open,
    /// `uv_fs_close(file)`.
    close,
    /// `uv_fs_read` into `buffer[0 .. length]` at `offset` (negative: at and
    /// advancing the file position); `result` is the bytes read, 0 at end of
    /// file.
    read,
    /// `uv_fs_write` of `buffer[0 .. length]` at `offset`; `result` is the
    /// bytes written.
    write,
    /// `uv_fs_stat(path)`; `size` is the file's size.
    stat,
    /// `uv_fs_fstat(file)`; `size` is the file's size.
    fstat,
    /// Open `path`, read it from the start until end of file or a full
    /// buffer, and close it, as one job on libuv's auxiliary pool. `result`
    /// is the bytes read and `size` the file's size, so `size > result` means
    /// the buffer was too small. With a null `buffer` the job allocates the
    /// file's size from the request's `allocator` and hands the block over:
    /// see `UvRequest.takeBuffer`. An empty file allocates nothing. A
    /// directory fails with `UV_EISDIR` and `size` 0 on every platform,
    /// before anything is allocated or read.
    readFile,
    /// Open a UDP socket as `udpOptions` says and start receiving into its
    /// ring; `result` is the socket id and `size` the port bound.
    udpOpen,
    /// Send `buffer[0 .. length]` from socket `file` to `address`, or to
    /// the connected peer; `result` is the bytes sent. With `stampAt` set,
    /// the loop writes its transmit time into the bytes first.
    udpSend,
    /// Close socket `file`: stop receiving, close the handle, publish once
    /// it is closed. Datagrams the application still holds stay valid.
    udpClose,
    /// Resolve the host at `path` on libuv's pool into the `UvAddress`es at
    /// `buffer`, `length` of them, each with `address.port`; `result` is how
    /// many were written.
    resolve,
    /// Listen for TCP connections as `tcpOptions` says: bind, listen, and
    /// push one element per accepted connection on the ring; `result` is the
    /// listener's socket id and `size` the port bound. An accepted stream
    /// reads nothing until `tcpStart` names its ring and window; `tcpClose`
    /// refuses it.
    tcpListen,
    /// Connect a TCP stream to `tcpOptions.connect` and start reading into
    /// its window; `result` is the socket id and `size` the local port.
    tcpConnect,
    /// Start reading accepted stream `file` as `tcpOptions` says; `result`
    /// is the socket id.
    tcpStart,
    /// Write `buffer[0 .. length]` to stream `file`; `result` is the bytes
    /// written, all of them unless the write failed.
    tcpWrite,
    /// Shut the write side of stream `file` once its pending writes are out;
    /// reading continues until the peer's end of stream.
    tcpShutdown,
    /// Close listener or stream `file`: stop reading, cancel pending writes
    /// (they publish `UV_ECANCELED`), close the handle, and publish once it
    /// is closed. Chunks the application still holds stay valid.
    tcpClose,
}

/// Where a `UvRequest` is in its life. Read it with `UvRequest.state`.
enum UvRequestState : uint
{
    /// The submitter's; never submitted, or refused.
    idle,
    /// Accepted: the loop's until it publishes.
    queued,
    /// Published: `result` and `size` are final, and the request is the
    /// submitter's again.
    done,
    /// Published by `close` after it stopped waiting: the operation may
    /// still be running inside libuv. A `readFile`'s `buffer` and allocator
    /// stay in use until `UvLoop.abandonedJobs` is zero; another operation's
    /// `buffer` must be leaked. The record itself is the submitter's again.
    abandoned,
}

/// Result of `UvLoop.submit`. Every value but `accepted` leaves the request
/// with the caller, unchanged apart from its state.
enum UvSubmit : ubyte
{
    /// The loop owns the request until it publishes.
    accepted,
    /// The request ring is full: retry later, without spinning a thread the
    /// loop or the pool needs.
    full,
    /// The loop is closing, closed or failed.
    closed,
    /// The request is malformed for its operation or already queued.
    invalid,
}

/// Priority applied to libuv's auxiliary threads by `UvLoop.create`.
enum UvAuxPriority : ubyte
{
    /// Leave them as created.
    unchanged,
    /// Linux: five more nice levels than they started with (capped at 19).
    /// Windows: `THREAD_PRIORITY_BELOW_NORMAL`.
    belowNormal,
    /// Linux: nice 19. Windows: `THREAD_PRIORITY_LOWEST`.
    lowest,
}

/// Called on the loop thread after a request is published. It owns the
/// request from then on (see `ant_uv.loop`'s ownership rules), must not throw,
/// allocate GC memory or block.
alias UvCompletionCallback = void function(UvRequest* request, void* context)
    nothrow @nogc;

/// One request: inputs set by the submitter, outputs published by the loop.
/// Keep it at a stable address from `submit` until publication.
struct UvRequest
{
    /// The operation.
    UvOp op;
    /// `open`: `UV_FS_O_*` flags.
    int flags;
    /// `open`: permission bits for a created file (0644 by default).
    int mode = 0x1A4;
    /// `close`, `read`, `write`, `fstat`: the file. `udpSend`, `udpClose`,
    /// `tcpStart`, `tcpWrite`, `tcpShutdown`, `tcpClose`: the socket.
    int file = -1;
    /// `open`, `stat`, `readFile`: a NUL-terminated path, valid until
    /// publication.
    const(char)* path;
    /// `read`, `write`, `readFile`: the bytes, valid and unmoved until
    /// publication. Null for `readFile` asks the loop to allocate; once that
    /// succeeds, `buffer[0 .. length]` is the file until `takeBuffer` or
    /// `freeBuffer`.
    ubyte* buffer;
    /// Bytes at `buffer`.
    size_t length;
    /// `readFile` with a null `buffer`: the allocator for the file's block;
    /// unset means the loop's `UvLoopOptions.allocator`. `allocate` runs on
    /// libuv's auxiliary thread, which druntime does not know: it must be
    /// thread-safe, may block, and must not touch the GC or druntime
    /// (`ActorAllocator.cRuntime()` and `mimallocV3ActorAllocator()`
    /// qualify; `ActorAllocator.gcRooted` does not). `deallocate` runs where
    /// the block is freed, on any thread; on the loop thread when the read
    /// fails; or on the auxiliary thread when `close` abandoned the job,
    /// which may be after `close` returned. A null result fails the request
    /// with `UV_ENOMEM`.
    ActorAllocator allocator;
    /// `readFile` with a null `buffer`: the block's alignment, a power of
    /// two. `ActorAllocator.cRuntime()` gives at most 64.
    size_t alignment = 64;
    /// `read`, `write`: the file offset. Negative uses the file position,
    /// which races when several reads of one file are in flight; the `read`
    /// and `write` constructors take an explicit offset.
    long offset = -1;
    /// `timer`: milliseconds of loop time.
    ulong timeoutMs;
    /// Application data the loop never reads, except that it becomes the
    /// `tag` of the completion ring element.
    ulong user;
    /// `udpSend`: the peer, ignored on a connected socket. `resolve`: its
    /// `port` goes into every address found.
    UvAddress address;
    /// `udpOpen`: how to open the socket; the caller's until publication.
    const(UvUdpOptions)* udpOptions;
    /// `tcpListen`, `tcpConnect`, `tcpStart`: how to set the socket up; the
    /// caller's until publication.
    const(UvTcpOptions)* tcpOptions;
    /// `udpSend`: unless `uint.max`, the loop writes its transmit time,
    /// `UvLoop.nanos` as a little-endian 64-bit integer, at
    /// `buffer[stampAt .. stampAt + 8]` just before the system call.
    uint stampAt = uint.max;

    /// Advanced once after publication, if set.
    FiberGenerationTrigger trigger;
    /// Set once after publication, if set.
    FiberEvent event;
    /// Called on the loop thread after publication, if set.
    UvCompletionCallback callback;
    /// Passed to `callback`.
    void* context;
    /// Receives one element after publication, if set: `tag` = `user`,
    /// `generation` = the request's ticket, `pointer` = the request, and
    /// `payload` = [`result`, `size`, `op`, the terminal state]. A full ring
    /// is retried by the loop, never dropped while it can still accept.
    SlotRing!RingElement* completions;

    /// The libuv result: non-negative on success (a file, or bytes), else a
    /// negative libuv error code (`uv_strerror`, `errorName`).
    long result;
    /// `stat`, `fstat`, `readFile`: the file's size in bytes.
    ulong size;

    package shared uint state_;
    package shared uint cancel_;
    package ulong ticket_;
    // The loop's readFile block, with the allocator that made it, so that
    // freeing it never depends on fields the owner may have changed since.
    package UvBuffer owned_;

    /// The request's state, read with acquire: after `done` or `abandoned`
    /// the outputs are visible.
    @property UvRequestState state() const scope nothrow @nogc @safe
    {
        return cast(UvRequestState) atomicLoad!(MemoryOrder.acq)(state_);
    }

    /// True once the loop published `done`.
    @property bool done() const scope nothrow @nogc @safe
    {
        return state == UvRequestState.done;
    }

    /// True once the loop published, `done` or `abandoned`.
    @property bool finished() const scope nothrow @nogc @safe
    {
        immutable s = state;
        return s == UvRequestState.done || s == UvRequestState.abandoned;
    }

    /// True when published `done` with a non-negative result.
    @property bool succeeded() const scope nothrow @nogc @safe
    {
        return done && result >= 0;
    }

    /// The ticket `UvLoop.submit` assigned to the latest accepted submission.
    @property ulong ticket() const scope nothrow @nogc @safe
    {
        return ticket_;
    }

    /// libuv's name for a negative `result` ("ECANCELED"), else "".
    const(char)[] errorName() const scope nothrow @nogc @trusted
    {
        if (result >= 0) return "";
        auto name = uv_err_name(cast(int) result);
        return name is null ? "" : name[0 .. strlen(name)];
    }

    /// True when `buffer` holds the block the loop allocated for a
    /// `readFile`. The request owns it, and `submit` refuses the request,
    /// until `takeBuffer` or `freeBuffer`.
    @property bool ownsBuffer() const scope nothrow @nogc @safe
    {
        return owned_.block_ !is null;
    }

    /// Hand over the block the loop allocated for a `readFile`, as a
    /// `UvBuffer` that frees it, and clear `buffer`. Empty when the request
    /// owns none, as after reading an empty file.
    UvBuffer takeBuffer() nothrow @nogc @safe
    {
        if (owned_.block_ is null) return UvBuffer.init;
        auto taken = owned_;
        owned_ = UvBuffer.init;
        buffer = null;
        length = 0;
        return taken;
    }

    /// Free the block the loop allocated for a `readFile`, if the request
    /// owns one.
    void freeBuffer() nothrow @nogc @safe
    {
        auto taken = takeBuffer();
        taken.free();
    }

    // ---- one fresh record per operation ---------------------------------------
    // Each sets only its operation's inputs. Set the delivery targets and
    // `user` on the result. A record is reusable once published, but a fresh
    // one carries nothing over from the last operation.
    //
    // Attributes. A constructor that takes a slice is `@trusted`: it stores
    // the slice's bounds and dereferences nothing; the loop reads and writes
    // within them. One that takes a `const(char)*` is `@system`, since
    // nothing proves the pointer NUL-terminated; its `string` form copies
    // through `toStringz` and is `@trusted`. The pointer forms are templates
    // over the pointer's type so that a string literal, which converts to
    // both, picks the `string` form. Every pointer, slice and string
    // parameter is `return scope`: the record refers to it, so under DIP1000
    // the record cannot outlive it in `@safe` code.

    private static UvRequest forHandle(UvOp op, int file) nothrow @nogc @safe
    {
        UvRequest r;
        r.op = op;
        r.file = file;
        return r;
    }

    private static UvRequest forBytes(UvOp op, int file, return scope const(ubyte)[] bytes,
        long offset = -1, UvAddress peer = UvAddress.init) nothrow @nogc @trusted
    {
        UvRequest r;
        r.op = op;
        r.file = file;
        r.buffer = cast(ubyte*) bytes.ptr; // only read for writes/sends; writable for reads
        r.length = bytes.length;
        r.offset = offset;
        r.address = peer;
        return r;
    }

    private static UvRequest forTcp(UvOp op, return scope const(UvTcpOptions)* options,
        int file = -1) nothrow @nogc @safe
    {
        UvRequest r;
        r.op = op;
        r.file = file;
        r.tcpOptions = options;
        return r;
    }

    /// Read all of `path` into a block allocated from `allocator`, or from
    /// the loop's default when `allocator` is unset, at `alignment`. The
    /// pointer form takes a NUL-terminated path the caller keeps valid until
    /// publication; the `string` form copies it (`toStringz`).
    static UvRequest readFile(P : const(char)*)(return scope P path,
        ActorAllocator allocator = ActorAllocator.init, size_t alignment = 64)
        nothrow @nogc @system
    {
        UvRequest r;
        r.op = UvOp.readFile;
        r.path = path;
        r.allocator = allocator;
        r.alignment = alignment;
        return r;
    }

    /// ditto
    static UvRequest readFile(return scope string path,
        ActorAllocator allocator = ActorAllocator.init, size_t alignment = 64) nothrow @trusted
    {
        return readFile(toStringz(path), allocator, alignment);
    }

    /// Read all of `path` into `buffer`, stopping when it is full.
    static UvRequest readFile(P : const(char)*)(return scope P path, return scope ubyte[] buffer)
        nothrow @nogc @system
    {
        UvRequest r;
        r.op = UvOp.readFile;
        r.path = path;
        r.buffer = buffer.ptr;
        r.length = buffer.length;
        return r;
    }

    /// ditto
    static UvRequest readFile(return scope string path, return scope ubyte[] buffer)
        nothrow @trusted
    {
        return readFile(toStringz(path), buffer);
    }

    /// `uv_fs_open(path, flags, mode)`; `result` is the file.
    static UvRequest open(P : const(char)*)(return scope P path, int flags, int mode = 0x1A4)
        nothrow @nogc @system
    {
        UvRequest r;
        r.op = UvOp.open;
        r.path = path;
        r.flags = flags;
        r.mode = mode;
        return r;
    }

    /// ditto
    static UvRequest open(return scope string path, int flags, int mode = 0x1A4) nothrow @trusted
    {
        return open(toStringz(path), flags, mode);
    }

    /// `uv_fs_close(file)`.
    static UvRequest close(int file) nothrow @nogc @safe
    {
        return forHandle(UvOp.close, file);
    }

    /// Read up to `buffer.length` bytes of `file` at `offset` into `buffer`;
    /// `result` is the bytes read, 0 at end of file.
    static UvRequest read(int file, return scope ubyte[] buffer, long offset) nothrow @nogc @trusted
    {
        return forBytes(UvOp.read, file, buffer, offset);
    }

    /// Write `bytes` to `file` at `offset`; `result` is the bytes written.
    static UvRequest write(int file, return scope const(ubyte)[] bytes, long offset)
        nothrow @nogc @trusted
    {
        return forBytes(UvOp.write, file, bytes, offset);
    }

    /// `uv_fs_stat(path)`; `size` is the file's size.
    static UvRequest stat(P : const(char)*)(return scope P path) nothrow @nogc @system
    {
        UvRequest r;
        r.op = UvOp.stat;
        r.path = path;
        return r;
    }

    /// ditto
    static UvRequest stat(return scope string path) nothrow @trusted
    {
        return stat(toStringz(path));
    }

    /// `uv_fs_fstat(file)`; `size` is the file's size.
    static UvRequest fstat(int file) nothrow @nogc @safe
    {
        return forHandle(UvOp.fstat, file);
    }

    /// Published `timeoutMs` milliseconds of loop time after it starts.
    static UvRequest timer(ulong timeoutMs) nothrow @nogc @safe
    {
        UvRequest r;
        r.op = UvOp.timer;
        r.timeoutMs = timeoutMs;
        return r;
    }

    /// Published in order with the requests around it.
    static UvRequest nop() nothrow @nogc @safe
    {
        return UvRequest.init;
    }

    /// Open a UDP socket; `options` stays the caller's until publication.
    /// The `ref` form is `@trusted`: it stores the address and dereferences
    /// nothing, and a submit that holds the caller until publication
    /// (`submitAndBlock`, `submitAndWait`) is what makes a local `options`
    /// sound.
    static UvRequest udpOpen(return scope const(UvUdpOptions)* options) nothrow @nogc @safe
    {
        UvRequest r;
        r.op = UvOp.udpOpen;
        r.udpOptions = options;
        return r;
    }

    /// ditto
    static UvRequest udpOpen(return ref const UvUdpOptions options) nothrow @nogc @trusted
    {
        return udpOpen(&options);
    }

    /// Send `bytes` from `socket` to `peer`, or to the connected peer when
    /// `peer` is unset; `bytes` stays the caller's until publication.
    static UvRequest udpSend(int socket, return scope const(ubyte)[] bytes,
        UvAddress peer = UvAddress.init) nothrow @nogc @trusted
    {
        return forBytes(UvOp.udpSend, socket, bytes, -1, peer);
    }

    /// Close `socket`.
    static UvRequest udpClose(int socket) nothrow @nogc @safe
    {
        return forHandle(UvOp.udpClose, socket);
    }

    /// Resolve `host` on libuv's pool into `into`, each address with `port`;
    /// `result` is how many were written. The pointer form takes a
    /// NUL-terminated host the caller keeps valid until publication; the
    /// `string` form copies it (`toStringz`).
    static UvRequest resolve(P : const(char)*)(return scope P host, ushort port,
        return scope UvAddress[] into) nothrow @nogc @system
    {
        UvRequest r;
        r.op = UvOp.resolve;
        r.path = host;
        r.buffer = cast(ubyte*) into.ptr;
        r.length = into.length; // addresses, not bytes
        r.address.port = port;
        return r;
    }

    /// ditto
    static UvRequest resolve(return scope string host, ushort port, return scope UvAddress[] into)
        nothrow @trusted
    {
        return resolve(toStringz(host), port, into);
    }

    /// Listen for TCP connections; `options` stays the caller's until
    /// publication. The `ref` forms here are `@trusted` as `udpOpen`'s is.
    static UvRequest tcpListen(return scope const(UvTcpOptions)* options) nothrow @nogc @safe
    {
        return forTcp(UvOp.tcpListen, options);
    }

    /// ditto
    static UvRequest tcpListen(return ref const UvTcpOptions options) nothrow @nogc @trusted
    {
        return tcpListen(&options);
    }

    /// Connect a TCP stream to `options.connect`; `options` stays the
    /// caller's until publication.
    static UvRequest tcpConnect(return scope const(UvTcpOptions)* options) nothrow @nogc @safe
    {
        return forTcp(UvOp.tcpConnect, options);
    }

    /// ditto
    static UvRequest tcpConnect(return ref const UvTcpOptions options) nothrow @nogc @trusted
    {
        return tcpConnect(&options);
    }

    /// Start reading accepted stream `socket` as `options` says; `options`
    /// stays the caller's until publication.
    static UvRequest tcpStart(int socket, return scope const(UvTcpOptions)* options)
        nothrow @nogc @safe
    {
        return forTcp(UvOp.tcpStart, options, socket);
    }

    /// ditto
    static UvRequest tcpStart(int socket, return ref const UvTcpOptions options)
        nothrow @nogc @trusted
    {
        return tcpStart(socket, &options);
    }

    /// Write `bytes` to stream `socket`; `bytes` stays the caller's until
    /// publication.
    static UvRequest tcpWrite(int socket, return scope const(ubyte)[] bytes) nothrow @nogc @trusted
    {
        return forBytes(UvOp.tcpWrite, socket, bytes);
    }

    /// Shut the write side of stream `socket`.
    static UvRequest tcpShutdown(int socket) nothrow @nogc @safe
    {
        return forHandle(UvOp.tcpShutdown, socket);
    }

    /// Close listener or stream `socket`.
    static UvRequest tcpClose(int socket) nothrow @nogc @safe
    {
        return forHandle(UvOp.tcpClose, socket);
    }
}

/// A file that `readFile` read into a block the loop allocated, handed over
/// by `UvRequest.takeBuffer`. It owns the block until `free`, which returns
/// the block to the allocator that made it, from any thread. Copies name the
/// same block: free one of them, once.
struct UvBuffer
{
    package ubyte* block_;
    package size_t length_;
    package size_t capacity_;
    package size_t alignment_;
    package ActorAllocator allocator_;

    /// The file's bytes, at the start of the block. Empty after `free`.
    @property inout(ubyte)[] bytes() inout nothrow @nogc @trusted
    {
        return block_[0 .. length_];
    }

    /// Bytes allocated: the file's size when the loop opened it, so at
    /// least `bytes.length`.
    @property size_t capacity() const nothrow @nogc @safe
    {
        return capacity_;
    }

    /// The block's alignment, as the request asked.
    @property size_t alignment() const nothrow @nogc @safe
    {
        return alignment_;
    }

    /// Return the block to its allocator and empty this copy. Does nothing
    /// when it is already empty.
    void free() nothrow @nogc @trusted
    {
        if (block_ is null) return;
        allocator_.deallocate(allocator_.context, block_, capacity_, alignment_);
        this = UvBuffer.init;
    }
}

package bool wellFormed(const(UvRequest)* r) nothrow @nogc
{
    if (r.callback !is null && r.completions !is null) return false;
    version (Windows)
        if (r.length > uint.max && (r.op == UvOp.read || r.op == UvOp.write
                || r.op == UvOp.udpSend || r.op == UvOp.tcpWrite)) return false;
    final switch (r.op)
    {
    case UvOp.nop, UvOp.timer:
        return true;
    case UvOp.udpOpen:
    {
        auto o = r.udpOptions;
        return o !is null && o.completions !is null && o.bind.valid && o.window != 0
            && o.maxDatagram != 0;
    }
    case UvOp.udpSend:
        return r.file >= 0 && (r.buffer !is null || r.length == 0)
            && (r.stampAt == uint.max || cast(ulong) r.stampAt + 8 <= r.length);
    case UvOp.udpClose, UvOp.tcpShutdown, UvOp.tcpClose, UvOp.close, UvOp.fstat:
        return r.file >= 0;
    case UvOp.tcpListen:
    {
        auto o = r.tcpOptions;
        return o !is null && o.completions !is null && o.bind.valid && o.backlog > 0;
    }
    case UvOp.tcpConnect:
    {
        auto o = r.tcpOptions;
        return o !is null && o.completions !is null && o.connect.valid && o.window != 0
            && o.chunkBytes != 0;
    }
    case UvOp.tcpStart:
    {
        auto o = r.tcpOptions;
        return r.file >= 0 && o !is null && o.completions !is null && o.window != 0
            && o.chunkBytes != 0;
    }
    case UvOp.tcpWrite, UvOp.read, UvOp.write:
        return r.file >= 0 && (r.buffer !is null || r.length == 0);
    case UvOp.resolve:
        return r.path !is null && (r.buffer !is null || r.length == 0);
    case UvOp.open, UvOp.stat:
        return r.path !is null;
    case UvOp.readFile:
        if (r.path is null || r.ownsBuffer) return false;
        if (r.buffer !is null) return true;
        // The loop allocates: a power-of-two alignment, and an allocator
        // that is either unset or whole.
        return r.length == 0 && r.alignment != 0 && (r.alignment & (r.alignment - 1)) == 0
            && (r.allocator.valid
                || (r.allocator.allocate is null && r.allocator.deallocate is null));
    }
}
