# Onboarding to C ABI 2

Status: in progress on `2.2.x`. This page is the C programmer's onboarding
guide for the shipped ABI 2 surface ([c-abi-2.md](c-abi-2.md)): `antfarm.h`,
`antfarm_actors.h`, `antfarm_private.h`, `antfarm_runtime.h`,
`antfarm_forkjoin.h`, `antfarm_groups.h`, and `antfarm_api.h` are built,
tested, and locked against `cabi/abi2.lock`. C exports for Fibers
(`antfarm_fibers.h`) and the event loop (`ant_uv`) are **not shipped**; they
remain proposals in [fiber-c-abi.md](fiber-c-abi.md) and
[c-abi-2.md](c-abi-2.md). The examples under `examples/` linked below are
runnable against the current archives.

## 1. Choose your archive

Ant Farm ships as two static archives built from one source revision with
one D compiler.

- **`antfarm_core`** has no D runtime. Farms, producers, views, public
  actors, waves and private roots live here, callable from any native
  thread with no initialisation. If your program brings its own threads
  and wants work tables and actors, stop here.
- **`antfarm_runtime`** adds druntime and with it the worker pool: the
  plain host, the group host and the fork-join dispatcher (C ABI exports
  for Fibers remain a proposal; see section 6). It
  needs `af_druntime_init` once, on the thread that will control hosts,
  and attachment for other threads that use runtime services.

One core instance per program: never embed a second copy in a plugin. A
plugin takes the function table of section 7 instead.

## 2. Build and link

Unchanged from ABI 1. Build the archives with the D compiler you will
link with:

```text
python3 scripts/build-c-abi.py --compiler ldc2 --runtime
```

For `dlopen` / `LoadLibrary` consumers (Python `ctypes`, Go `cgo`, FFI bridges)
that only need the runtime-free core, pass `--shared` instead of `--runtime`:

```text
python3 scripts/build-c-abi.py --compiler ldc2 --shared
```

This writes `shared/antfarm_core.dll` (+ import library `shared/antfarm_core.lib`)
on Windows or `shared/libantfarm_core.so` on Linux, exporting only the `af_*`
core symbols with no D runtime (`antfarm_runtime` remains static-only). See
[tests/cabi/shared_core.py](../../tests/cabi/shared_core.py) for a working
Python `ctypes` example.

Core-only programs link with the native C/C++ toolchain. Runtime programs can
link either through the D compiler driver or directly with your native linker
(`cc`/`link.exe`, CMake, Cargo, Meson) using the D runtime archives. Running
`build-c-abi.py` writes `antfarm-link.txt`, `antfarm-core.pc` (and
`antfarm.pc` with `--runtime`), and `antfarm-config.cmake` (`antfarm::core` /
`antfarm::runtime`) into the output directory with the exact paths for your
toolchain:

```text
cc -std=c11 -Iinclude -c host.c -o host.o
ldc2 host.o .build/c-abi-ldc2-posix/libantfarm_runtime.a .build/c-abi-ldc2-posix/libantfarm_core.a -L-lpthread -L-lrt -L-latomic -of=host
```

On Windows, the headers compile under both default MSVC C mode and `/std:c11`,
and the archives carry no embedded CRT directives, so `/MD` and `/MT` C/C++
objects both link cleanly. Either link with plain `link.exe` against
`antfarm_runtime.lib`, `antfarm_core.lib`, `phobos2-ldc.lib`,
`druntime-ldc.lib`, `legacy_stdio_definitions.lib`, `kernel32.lib`, and
`advapi32.lib` (see `antfarm-link.txt` for exact paths;
`legacy_stdio_definitions.lib` is needed under MSVC UCRT for `fprintf`/`snprintf`
references in `antfarm_core.lib`), or link with `ldc2` (add `-mscrtlib=msvcrt`
when compiling C/C++ with `/MD`). The first thing a program does is check what
it linked:

```c
af_build_info info = { sizeof info, AF_ABI_VERSION };
if (af_build_info_get(&info) != AF_OK || af_abi_version() != 2) { /* mismatch */ }
printf("antfarm %s, %s, features %#x\n", info.library_version, info.compiler, info.features);
```

## 3. A first program on the core

ABI 1, unchanged: create a Farm, register a producer, write a table of
callbacks, consume it from a view, release in reverse. Read
[examples/c_core.c](../../examples/c_core.c); it prints `sum = 10`. Two
things are new in ABI 2, and both are optional:

- `AF_COST_AUTO` as the write's `avg_cost` derives the hint the D root
  publication would use; `af_cost_for_chunk` and `af_root_cost_hint` give
  the numbers if you would rather pass them yourself.
- `af_used_large_pages(farm)` says whether the ring got huge pages.
- `af_view_claimed_runs(view)` returns the view's monotonic count of claimed
  runs. `af_consume_next` is also nonzero for a table it only steps past, so
  comparing the count before and after tells a call that ran work from one
  that only advanced.

## 4. A host with workers

```c
#include "antfarm_runtime.h"

/* pending is decremented by the table hooks on worker threads. */
static uint32_t work_done(void *context) { return atomic_load((atomic_size_t *) context) == 0; }

int main(void) {
    if (af_druntime_init() != AF_OK) return 1;          /* this is now the control thread */
    af_host_options options;
    af_host_options_default(&options);                   /* struct_size and abi_version = 2 */
    options.workers = 2;
    options.wait_timeout_ns = 5ull * 1000 * 1000 * 1000;
    af_host *host;
    if (af_host_create(&options, &host) != AF_OK) {
        fprintf(stderr, "%s\n", af_last_error_message());
        return 1;
    }
    atomic_size_t pending;
    publish_work(host, &pending);                        /* af_host_register_producer, af_write, af_host_wake */
    af_status s = af_host_wait_until(host, work_done, &pending, AF_WAIT_FOREVER);
    if (s == AF_HOST_TIMED_OUT) { /* the host is still open: wait again, escalate or abandon */ }
    if (s == AF_HOST_WORKER_FAILED) { af_host_abandon(host); return 2; }
    while (af_host_close(host) == AF_BUSY) {             /* the message names the blocker */
        fprintf(stderr, "close: %s\n", af_last_error_message());
        repair_and_retry();
    }
    return af_druntime_shutdown() == AF_OK ? 0 : 3;
}
```

`af_host_wait_until` is `while (!done) step` with the deadline and the
worker-failure check; `af_host_step` remains for a loop you drive
yourself, and either serves whatever is attached to the host. Wake after
every accepted table and on idle polls, from any thread: a sleeping
consumer pins space the producer cannot reclaim.

### More than one LLC group

By default the host takes workers from one LLC group, the one with the
most eligible CPUs. To spread the workers over every group:

```c
options.group_mode = AF_GROUP_ALL;   /* AF_GROUP_AUTOMATIC, AF_GROUP_ALL, AF_GROUP_ONLY + group_index */
```

Every group's workers then consume the host's one Farm, and everything
this guide publishes reaches it. `farm_per_group` stays 0 on this host:
`af_host_create` returns `AF_INVALID` for 1, because the plain host's C
calls reach only one Farm and the other groups' Farms would get no work.
When you want one Farm per group, use the group host: `af_group_start` with
`AF_GROUP_ALL` (one Farm per group is its default), then `af_group_farm`,
`af_group_token` and `af_group_wake` with the group you mean, and a worker
body that consumes its own group's Farm. Private parks can live on any
group's Farm. Public actor runtimes cannot: they need an owned Farm, so
on a group host there is none. `af_host_resolve` and `af_group_resolve`
show the CPUs and groups a set of options would select, without starting
anything.

## 5. Actors and parks on the host

Host-owned public actors are ABI 1: `af_host_create_actors`, then kinds,
creation, send and wake, retire and reclaim, all from any native thread
except creation and destruction of the runtime itself. Read
[examples/c_actors.c](../../examples/c_actors.c) and
[c_host.c](../../examples/c_host.c).

A private park is created on the host's borrowed Farm as in ABI 1. New in
ABI 2, attach it and let the host drive it:

```c
af_private_roots *park;
af_private_roots_create(af_host_farm(host), &root_options, NULL, &park);
af_host_attach_park(host, park);     /* step pumps it; close drains and destroys it */
```

After attachment you spawn roots, take tracked outcomes and cancel as
before, but never pump or destroy the park yourself: both are fatal on a
transferred park. A park transfers once; a second `af_host_attach_park`
is `AF_INVALID`. Anything else that
needs the control thread's attention each step, a queue you drain into
tables or a service that must know when consumers stop, is an attachment:

```c
static size_t emit(void *context, af_token *token) {
    struct telemetry *t = context;     /* t->farm read before attaching */
    return af_write_bodies(t->farm, record, t->pending, t->count, token, AF_COST_AUTO, NULL);
}

state.farm = af_host_farm(host);       /* here, not inside emit */
af_attachment a = { sizeof a, AF_ABI_VERSION, "telemetry", emit, drained, finish, &state, 0 };
af_host_attach(host, &a);
```

`emit` runs with the host's token once per emission round and returns
how many items it published; zero does not mean drained. `drained` is
what close checks. `finish` runs after consumers stop and before the Farm
goes. None of the three may wait for a worker, and none may make an
`af_host_*` control call, `af_host_farm` included: the call is fatal
inside a runtime callback. So emit gets the token but not the Farm; read
the Farm once before attaching and keep it in the context, as above.

## 6. Fibers on the host

**Not shipped yet.** There is no `antfarm_fibers.h` header in ABI 2 today, and
`af_api.fibers` is reserved (`NULL`). Managed Fibers remain a D API
([ant_fibers/README.md](../../ant_fibers/README.md)).

The proposed C Fiber surface—status-returning waits, 16-byte generation-checked
handles, sticky `AF_FIBER_CANCELLED`, host attachment (`af_host_attach_fibers`
and `af_group_start_fibers`), and tagged reload draining—is specified in
[fiber-c-abi.md](fiber-c-abi.md) (see [section 6](fiber-c-abi.md#6-hosting-from-c)
for the proposed `af_host_attach_fibers` usage example and
[section 5](fiber-c-abi.md#5-the-reload-rule) for the tagged reload protocol).

## 7. A reloadable module

A program that hot-swaps code keeps a resident part, which owns the host
and archives, and a module (shared object or DLL) it loads and unloads.
The module receives the function table from [antfarm_api.h](../../include/antfarm_api.h)
rather than importing symbols from the executable—on Windows, a DLL cannot
import from its host executable without exports.

`af_api` has one pointer per header section:

| `af_api` section | Header | Status in ABI 2 |
| --- | --- | --- |
| `core`, `actors`, `private_roots` | `antfarm.h`, `antfarm_actors.h`, `antfarm_private.h` | **Shipped** — always populated |
| `runtime`, `forkjoin`, `groups` | `antfarm_runtime.h`, `antfarm_forkjoin.h`, `antfarm_groups.h` | **Shipped** — populated after `af_druntime_init()` succeeds (`NULL` before) |
| `fibers`, `uv`, `reserved_sections[6]` | *(proposed)* | **Reserved** — always `NULL` today |

Resident, at load:

```c
#include "antfarm_api.h"

const af_api *api = af_api_get();
/* Or pass a copy of *api with selected section pointers set to NULL to withhold them. */
module_init(api, host_farm);                  /* the module's own entry point */
```

Module:

```c
#include "antfarm_api.h"

static const af_api *api;
int module_init(const af_api *table, af_farm *farm) {
    if (table == NULL || table->abi_version != 2 || table->core == NULL) return -1;
    if (table->core->size < sizeof(af_api_core)) return -1;    /* older resident: check what you use */
    api = table;
    /* Call through api->core->*, api->actors->*, api->private_roots->*, etc.
       Check api->runtime != NULL (and its size) before using runtime sections. */
    return api->core->used_large_pages(farm) ? 1 : 0;
}
```

Resident, before unloading a module:

1. Close the resident's gate on new work or registrations for the departing
   module.
2. Drain and retire every resource that holds a pointer into the module's
   code or data: stop publishing its callbacks and completion hooks, drain
   and finish any attachments, retire and reclaim its public actors, and
   drain its private roots until live count is zero.
3. Unload the module, load the new one, and hand it `af_api_get()`.

What the rule relies on: nothing resident holds a module callback or context
pointer across step 3. (The proposed tagged-Fiber reload protocol for when
`fibers` ships is in [fiber-c-abi.md](fiber-c-abi.md#5-the-reload-rule).)

## 8. Which thread may call what

| Calls | Thread | Druntime attachment |
|---|---|---|
| Core: Farm, producers, views, actors, waves, private roots | any native thread | none |
| Wake class: host wake and state, group wake | any native thread | none |
| Runtime control: init and shutdown; host create, step, wait, attach, close, abandon; group start, stop, close; dispatcher start, stop | the control thread | it initialised druntime |
| Runtime services: root submission, for and reduce | any thread | attach first, detach before exit |
| GC control: collect, minimize, enable, disable | attached threads, outside callbacks | attached |

Callbacks of every kind must not throw, `longjmp`, block on a worker, or
keep their borrowed arguments. (Thread rules for the proposed Fiber C API are
in [fiber-c-abi.md](fiber-c-abi.md#4-which-thread-may-call-what).)

### Test harnesses and one-shot runtime init

`af_druntime_init` is process-wide and one-shot: after `af_druntime_shutdown`,
druntime cannot be restarted in the same process. In multi-test harnesses
(`GoogleTest`, `Catch2`, `cargo test`) that run tests on varying threads:

- Prefer `antfarm_core` with your own native threads whenever you only need
  Farms, public actors, waves, or private roots — it has neither the one-shot
  init limit nor the control-thread rule.
- When testing `antfarm_runtime`, call `af_druntime_init` once per process
  (for example in a global test environment or `std::call_once` / `Once`
  guard) and route `af_host_*`, `af_group_*`, and `af_dispatcher_*` control
  calls through that one control thread (shutting down at process exit, or
  skipping teardown until exit).

## 9. When something fails

- A status other than `AF_OK` comes with a message from
  `af_last_error_message` on the thread that got it, and an OS error from
  `af_last_os_error` when one applies.
- `AF_INVALID` is a contract you broke that the library could check.
  `AF_BUSY` is a precondition not yet met, usually on close; the message
  names the first blocker, and the call is safe to repeat.
- `AF_RUNTIME_ERROR` is a D `Exception` with its message. A D `Error`, an
  assertion or an exhausted allocation inside the library, never returns:
  it reaches the handler from `af_set_fatal_handler`, which may log and
  dump, and then the process aborts. The same holds for contract
  violations the library cannot report, such as a forged handle.
- `AF_HOST_WORKER_FAILED` from a wait leaves only close and abandon.
  `AF_HOST_TIMED_OUT` leaves the host open: wait again, escalate, or
  abandon.

## 10. Teardown, in order

1. Stop publishing: quiesce every producer and every thread that wakes.
2. Let work finish: wait until your own completion counts say so, then
   drain attachments and take every tracked outcome.
3. Actors: request retirement of every owner, drive until retired,
   reclaim.
4. Return what you borrowed: unregister extra producers, unsubscribe and
   destroy external views, destroy waves.
5. `af_host_close`, repeating on `AF_BUSY` after reading the message.
6. `af_druntime_shutdown`, which refuses while any host or attachment is
   still open.

`af_host_abandon` is the emergency exit: it stops workers, keeps the ring
and unfinished work, invalidates every associated handle and leaks the
rest on purpose.

## 11. Moving an ABI 1 program

1. Rebuild against the ABI 2 headers. Option structures filled by
   `*_default` now carry version 2; code that wrote `abi_version = 1`
   into a structure of ABI 1 size still works.
2. Check the fatal handler. A D `Error` in a runtime export used to come
   back as `AF_RUNTIME_ERROR`; it now aborts after the handler runs.
3. Nothing else changes unless you opt in: `AF_COST_AUTO`, attachments,
   `af_host_wait_until`, the `af_api` table.

## 12. Mistakes the first week brings

- Calling a control call (`af_host_*`, `af_group_*`, `af_dispatcher_*`)
  from a worker thread or inside a callback. That is a death case on purpose.
- Forgetting to wake after a write, then waiting for a parked consumer to
  notice.
- Destroying a private park after attaching it, or pumping it beside the host.
- A resident that keeps a module's callback, actor handler, or context in
  its own tables past module unload.
- Collecting garbage from inside a Farm callback or attachment hook.
- Calling `af_druntime_init` / `af_druntime_shutdown` per test case instead of
  once per process on a dedicated control thread.
