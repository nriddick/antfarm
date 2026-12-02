#!/usr/bin/env python3
"""Smoke test loading the runtime-free shared core via Python ctypes (LoadLibrary/dlopen)."""
import ctypes
import sys
import threading


class AfBuildInfo(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("abi_version", ctypes.c_uint32),
        ("library_version", ctypes.c_char_p),
        ("compiler", ctypes.c_char_p),
        ("features", ctypes.c_uint32),
        ("reserved", ctypes.c_uint32),
    ]


class AfOptions(ctypes.Structure):
    _fields_ = [
        ("struct_size", ctypes.c_uint32),
        ("abi_version", ctypes.c_uint32),
        ("ring_mib", ctypes.c_uint32),
        ("segments", ctypes.c_uint32),
        ("expected_consumers", ctypes.c_uint32),
        ("max_bulk_producers", ctypes.c_uint32),
        ("bulk_quota_words", ctypes.c_uint64),
        ("max_small_producers", ctypes.c_uint32),
        ("small_table_threshold", ctypes.c_uint32),
        ("small_quota_words", ctypes.c_uint64),
        ("huge_pages", ctypes.c_uint32),
        ("reserved", ctypes.c_uint32),
    ]


AF_CALLBACK = ctypes.CFUNCTYPE(None, ctypes.POINTER(ctypes.c_uint64), ctypes.c_size_t)
AF_COMPLETION = ctypes.CFUNCTYPE(None, ctypes.c_void_p)


class AfCompletionHook(ctypes.Structure):
    _fields_ = [
        ("context", ctypes.c_void_p),
        ("call", AF_COMPLETION),
    ]


class AfApi(ctypes.Structure):
    _fields_ = [
        ("size", ctypes.c_size_t),
        ("abi_version", ctypes.c_uint32),
        ("reserved", ctypes.c_uint32),
        ("core", ctypes.c_void_p),
        ("actors", ctypes.c_void_p),
        ("private_roots", ctypes.c_void_p),
        ("runtime", ctypes.c_void_p),
        ("forkjoin", ctypes.c_void_p),
        ("groups", ctypes.c_void_p),
        ("fibers", ctypes.c_void_p),
        ("uv", ctypes.c_void_p),
        ("reserved_sections", ctypes.c_void_p * 6),
    ]


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: shared_core.py <path-to-antfarm_core-dll-or-so>")
    lib = ctypes.CDLL(sys.argv[1])

    lib.af_abi_version.restype = ctypes.c_uint32
    lib.af_build_info_get.argtypes = [ctypes.POINTER(AfBuildInfo)]
    lib.af_build_info_get.restype = ctypes.c_uint32
    lib.af_api_get.restype = ctypes.POINTER(AfApi)
    lib.af_last_error_message.restype = ctypes.c_char_p
    lib.af_options_default.argtypes = [ctypes.POINTER(AfOptions)]
    lib.af_create.argtypes = [ctypes.POINTER(AfOptions), ctypes.POINTER(ctypes.c_void_p)]
    lib.af_create.restype = ctypes.c_uint32
    lib.af_destroy.argtypes = [ctypes.c_void_p]
    lib.af_register_producer.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_void_p)]
    lib.af_register_producer.restype = ctypes.c_uint32
    lib.af_unregister_producer.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    lib.af_view_create.argtypes = [ctypes.POINTER(ctypes.c_void_p)]
    lib.af_view_create.restype = ctypes.c_uint32
    lib.af_subscribe.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    lib.af_subscribe.restype = ctypes.c_uint32
    lib.af_consume_next.argtypes = [ctypes.c_void_p]
    lib.af_consume_next.restype = ctypes.c_uint32
    lib.af_view_claimed_runs.argtypes = [ctypes.c_void_p]
    lib.af_view_claimed_runs.restype = ctypes.c_uint64
    lib.af_unsubscribe.argtypes = [ctypes.c_void_p]
    lib.af_view_destroy.argtypes = [ctypes.c_void_p]
    lib.af_write_fixed.argtypes = [
        ctypes.c_void_p, AF_CALLBACK, ctypes.POINTER(ctypes.c_uint64),
        ctypes.c_size_t, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_uint32,
        ctypes.POINTER(AfCompletionHook),
    ]
    lib.af_write_fixed.restype = ctypes.c_size_t

    assert lib.af_abi_version() == 2

    info = AfBuildInfo(struct_size=ctypes.sizeof(AfBuildInfo), abi_version=2)
    assert lib.af_build_info_get(ctypes.byref(info)) == 0
    assert info.library_version.startswith(b"2.2")
    assert info.compiler
    assert (info.features & 1) == 0  # no druntime in core shared library

    api = lib.af_api_get().contents
    assert api.size == ctypes.sizeof(AfApi) and api.abi_version == 2
    assert api.core and api.actors and api.private_roots
    assert not api.runtime and not api.forkjoin and not api.groups

    # Verify thread-local error storage works dynamically across OS threads.
    bad = AfOptions(struct_size=4, abi_version=2)
    out = ctypes.c_void_p()
    assert lib.af_create(ctypes.byref(bad), ctypes.byref(out)) == 1
    assert b"size" in lib.af_last_error_message()

    thread_err = []

    def worker_tls():
        # Fresh thread must start with empty TLS diagnostic, then see its own error.
        assert lib.af_last_error_message() == b""
        local_out = ctypes.c_void_p()
        assert lib.af_create(ctypes.byref(bad), ctypes.byref(local_out)) == 1
        thread_err.append(lib.af_last_error_message())

    t = threading.Thread(target=worker_tls)
    t.start()
    t.join()
    assert thread_err and b"size" in thread_err[0]

    # End-to-end ring publication + consumption + completion hook from Python.
    opts = AfOptions()
    lib.af_options_default(ctypes.byref(opts))
    opts.ring_mib = 2
    farm = ctypes.c_void_p()
    token = ctypes.c_void_p()
    view = ctypes.c_void_p()
    assert lib.af_create(ctypes.byref(opts), ctypes.byref(farm)) == 0
    assert lib.af_register_producer(farm, 0, ctypes.byref(token)) == 0
    assert lib.af_view_create(ctypes.byref(view)) == 0
    assert lib.af_subscribe(view, farm) == 0
    assert lib.af_view_claimed_runs(view) == 0

    total = [0]
    done = [False]

    @AF_CALLBACK
    def add_cb(body, words):
        for i in range(words):
            total[0] += body[i]

    @AF_COMPLETION
    def hook_cb(_ctx):
        done[0] = True

    values = (ctypes.c_uint64 * 4)(10, 20, 30, 40)
    hook = AfCompletionHook(context=None, call=hook_cb)
    accepted = lib.af_write_fixed(farm, add_cb, values, 1, 4, token, 3, ctypes.byref(hook))
    assert accepted == 4
    while not done[0]:
        lib.af_consume_next(view)
    assert total[0] == 100
    assert lib.af_view_claimed_runs(view) >= 1

    lib.af_unsubscribe(view)
    lib.af_view_destroy(view)
    lib.af_unregister_producer(farm, token)
    lib.af_destroy(farm)
    print(f"Shared core ctypes smoke passed: {sys.argv[1]} (sum={total[0]})", flush=True)


if __name__ == "__main__":
    main()
