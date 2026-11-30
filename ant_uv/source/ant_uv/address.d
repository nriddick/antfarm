/++
 + Socket addresses for `ant_uv`: `UvFamily`, `UvAddress`, `packAddress` /
 + `unpackAddress` for ring elements, and libuv `sockaddr` conversions.
 +/
module ant_uv.address;

import ant_uv.binding;
import core.stdc.stdio : snprintf;
import core.stdc.string : memcpy, memset;

/// Which protocol a `UvAddress` names.
enum UvFamily : ushort
{
    /// Unset.
    none,
    /// IPv4: `bytes[0 .. 4]`.
    ipv4,
    /// IPv6: `bytes[0 .. 16]` and `scope_`.
    ipv6,
}

/// An IPv4 or IPv6 socket address, 32 bytes, the one type `ant_uv` uses
/// wherever it names an address: a socket's `bind` and `connect`, a send's
/// peer, a resolved name, and a received datagram's sender.
struct UvAddress
{
    /// The protocol; `none` is unset.
    UvFamily family;
    /// The port, in host byte order.
    ushort port;
    /// The address in network order: 4 bytes for IPv4, 16 for IPv6.
    ubyte[16] bytes;
    /// IPv6 scope (zone) id; 0 for none.
    uint scope_;
    private ulong reserved_;

    /// True unless `family` is `none`.
    @property bool valid() const nothrow @nogc @safe { return family != UvFamily.none; }

    /// Parse dotted IPv4 text; `none` when it does not parse or is
    /// `addressTextMax` bytes or longer. `@trusted`: the text is copied into
    /// a NUL-terminated buffer of that size before libuv reads it.
    static UvAddress ipv4(scope const(char)[] text, ushort port) nothrow @nogc @trusted
    {
        char[addressTextMax] terminated = void;
        if (!terminate(text, terminated)) return UvAddress.init;
        sockaddr_in sa;
        if (uv_ip4_addr(terminated.ptr, port, &sa) != 0) return UvAddress.init;
        return fromSockaddr(cast(const(sockaddr)*) &sa);
    }

    /// Parse IPv6 text, with an optional `%zone`; `none` as for `ipv4`.
    static UvAddress ipv6(scope const(char)[] text, ushort port) nothrow @nogc @trusted
    {
        char[addressTextMax] terminated = void;
        if (!terminate(text, terminated)) return UvAddress.init;
        sockaddr_in6 sa;
        if (uv_ip6_addr(terminated.ptr, port, &sa) != 0) return UvAddress.init;
        return fromSockaddr(cast(const(sockaddr)*) &sa);
    }

    /// Longest address text the parsers take, NUL included: room for the
    /// longest IPv6 text with a zone name.
    enum size_t addressTextMax = 128;

    // `text` copied into `into` with a NUL after it; false when it does not fit.
    private static bool terminate(scope const(char)[] text, ref char[addressTextMax] into)
        nothrow @nogc @safe
    {
        if (text.length >= into.length) return false;
        into[0 .. text.length] = text[];
        into[text.length] = 0;
        return true;
    }

    /// 127.0.0.1 at `port`.
    static UvAddress loopback4(ushort port) nothrow @nogc @safe
    {
        auto a = any4(port);
        a.bytes[0] = 127;
        a.bytes[3] = 1;
        return a;
    }

    /// 0.0.0.0 at `port`.
    static UvAddress any4(ushort port) nothrow @nogc @safe
    {
        UvAddress a;
        a.family = UvFamily.ipv4;
        a.port = port;
        return a;
    }

    /// ::1 at `port`.
    static UvAddress loopback6(ushort port) nothrow @nogc @safe
    {
        auto a = any6(port);
        a.bytes[15] = 1;
        return a;
    }

    /// :: at `port`; dual-stack unless the socket is `ipv6Only`.
    static UvAddress any6(ushort port) nothrow @nogc @safe
    {
        UvAddress a;
        a.family = UvFamily.ipv6;
        a.port = port;
        return a;
    }

    /// "1.2.3.4:80" or "[::1]:80" written into `buffer` (64 bytes always
    /// suffice), returned as the slice written; "unset" for `none`.
    char[] format(return scope char[] buffer) const scope nothrow @nogc @trusted
    {
        if (buffer.length == 0) return buffer;
        char[46] text = 0;
        sockaddr_storage storage;
        int n;
        if (toSockaddr(this, &storage) == 0)
            n = snprintf(buffer.ptr, buffer.length, "unset");
        else if (family == UvFamily.ipv4)
        {
            uv_ip4_name(cast(const(sockaddr_in)*) &storage, text.ptr, text.length);
            n = snprintf(buffer.ptr, buffer.length, "%s:%u", text.ptr, cast(uint) port);
        }
        else
        {
            uv_ip6_name(cast(const(sockaddr_in6)*) &storage, text.ptr, text.length);
            n = snprintf(buffer.ptr, buffer.length, "[%s]:%u", text.ptr, cast(uint) port);
        }
        if (n < 0) return buffer[0 .. 0];
        return buffer[0 .. n < buffer.length ? n : buffer.length - 1];
    }
}

static assert(UvAddress.sizeof == 32);

/// Pack an address into `payload[1 .. 4]` of a stream event's element.
void packAddress(ref const UvAddress a, ref ulong[4] payload) nothrow @nogc @safe
{
    payload[1] = cast(ulong) a.family | (cast(ulong) a.port << 16) | (cast(ulong) a.scope_ << 32);
    ulong lo, hi;
    foreach (i; 0 .. 8)
    {
        lo |= cast(ulong) a.bytes[i] << (8 * i);
        hi |= cast(ulong) a.bytes[8 + i] << (8 * i);
    }
    payload[2] = lo;
    payload[3] = hi;
}

/// The address `packAddress` put in `payload`.
UvAddress unpackAddress(ref const ulong[4] payload) nothrow @nogc @safe
{
    UvAddress a;
    a.family = cast(UvFamily)(payload[1] & 0xFFFF);
    a.port = cast(ushort)(payload[1] >> 16);
    a.scope_ = cast(uint)(payload[1] >> 32);
    foreach (i; 0 .. 8)
    {
        a.bytes[i] = cast(ubyte)(payload[2] >> (8 * i));
        a.bytes[8 + i] = cast(ubyte)(payload[3] >> (8 * i));
    }
    return a;
}

// Network byte order on the little-endian targets this builds for.
private ushort toNetworkOrder(ushort v) pure nothrow @nogc @safe
{
    version (LittleEndian) return cast(ushort)((v << 8) | (v >> 8));
    else return v;
}

// A UvAddress as a sockaddr in `storage`: the bytes it occupies, 0 for `none`.
package uint toSockaddr(ref const UvAddress a, sockaddr_storage* storage) nothrow @nogc
{
    memset(storage, 0, sockaddr_storage.sizeof);
    final switch (a.family)
    {
    case UvFamily.none:
        return 0;
    case UvFamily.ipv4:
    {
        auto sa = cast(sockaddr_in*) storage;
        sa.sin_family = cast(typeof(sa.sin_family)) AF_INET;
        sa.sin_port = toNetworkOrder(a.port);
        memcpy(&sa.sin_addr, a.bytes.ptr, 4);
        return sockaddr_in.sizeof;
    }
    case UvFamily.ipv6:
    {
        auto sa = cast(sockaddr_in6*) storage;
        sa.sin6_family = cast(typeof(sa.sin6_family)) AF_INET6;
        sa.sin6_port = toNetworkOrder(a.port);
        memcpy(&sa.sin6_addr, a.bytes.ptr, 16);
        sa.sin6_scope_id = a.scope_;
        return sockaddr_in6.sizeof;
    }
    }
}

package UvAddress fromSockaddr(const(sockaddr)* sa) nothrow @nogc
{
    UvAddress a;
    if (sa is null) return a;
    if (sa.sa_family == AF_INET)
    {
        auto v4 = cast(const(sockaddr_in)*) sa;
        a.family = UvFamily.ipv4;
        a.port = toNetworkOrder(v4.sin_port);
        memcpy(a.bytes.ptr, &v4.sin_addr, 4);
    }
    else if (sa.sa_family == AF_INET6)
    {
        auto v6 = cast(const(sockaddr_in6)*) sa;
        a.family = UvFamily.ipv6;
        a.port = toNetworkOrder(v6.sin6_port);
        memcpy(a.bytes.ptr, &v6.sin6_addr, 16);
        a.scope_ = v6.sin6_scope_id;
    }
    return a;
}
