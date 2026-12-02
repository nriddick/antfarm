/* Ant Farm C ABI 2, a superset of ABI 1. MIT License. Windows/Linux, 64-bit. */
#ifndef ANTFARM_H
#define ANTFARM_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#define af_static_assert_(c, id, m) static_assert(c, m)
#define af_alignof_(t) alignof(t)
#elif defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
#define af_static_assert_(c, id, m) _Static_assert(c, m)
#define af_alignof_(t) _Alignof(t)
#else
#define af_static_assert_(c, id, m) typedef char af_static_assert_##id[(c) ? 1 : -1]
#if defined(_MSC_VER)
#define af_alignof_(t) __alignof(t)
#elif defined(__GNUC__) || defined(__clang__)
#define af_alignof_(t) __alignof__(t)
#else
#define af_alignof_(t) offsetof(struct { char c; t x; }, x)
#endif
#endif

#define AF_ABI_VERSION 2u
#define AF_ABI_VERSION_MIN 1u /* oldest option layout still accepted */
/* avg_cost that derives the class from the table's count, the Farm's live
   consumers and its small-table threshold, as the private root pump does. */
#define AF_COST_AUTO UINT32_MAX
#define AF_DEFAULT_COST 3u
#define AF_MAX_COST 7u
typedef struct af_farm af_farm;
typedef struct af_token af_token;
typedef struct af_view af_view;
typedef void (*af_callback)(const uint64_t *, size_t);
typedef void (*af_completion_callback)(void *);
typedef struct af_completion_hook {
    void *context;
    af_completion_callback call;
} af_completion_hook;
typedef struct af_entry {
    af_callback call;
    const uint64_t *body;
    size_t body_words;
} af_entry;
typedef struct af_body {
    const uint64_t *words;
    size_t count;
} af_body;

/* af_status registry: every value in every ABI 1 header, never reused.
     0-7    antfarm.h          AF_OK .. AF_RUNTIME_ERROR
     8      antfarm_actors.h   AF_ACTOR_INITIALIZER_FAILED
     9-10   antfarm_private.h  AF_PRIVATE_RETIRING, AF_PRIVATE_EMPTY
   New statuses take the next free value of their header's range: antfarm.h
   64-79, antfarm_actors.h 80-95, antfarm_private.h 96-111, antfarm_runtime.h
   112-127. 11-63 stay unassigned: actor retire (16-20) and reclaim (32-34)
   outcomes share their return value with AF_INVALID. AF_RETRY is registered
   but no ABI 1 function returns it: af_subscribe retries internally.
   ABI 2 keeps every ABI 1 value and adds within the same ranges.
   Return conventions: af_status for operations; a uint32_t documented as a
   yes/no answer is exactly 0 or 1; a uint32_t documented as an outcome enum
   returns only that enum's values. */
typedef uint32_t af_status;
enum {
    AF_OK = 0, AF_INVALID = 1, AF_FULL = 2, AF_RETRY = 3,
    AF_ALLOCATION_FAILED = 4, AF_SYSTEM_ERROR = 5,
    AF_BUSY = 6, AF_RUNTIME_ERROR = 7
};
typedef uint32_t af_tier;
enum { AF_SMALL = 0, AF_BULK = 1 };
/* Initialize with af_options_default. Requires struct_size == sizeof
   (af_options), abi_version from AF_ABI_VERSION_MIN to AF_ABI_VERSION and
   reserved == 0: an ABI 1 image of an option structure is accepted unchanged,
   its own version saying which layout the caller filled. Size is a layout
   check, not support for truncated or future option structures. */
typedef struct af_options {
    uint32_t struct_size, abi_version;
    uint32_t ring_mib, segments, expected_consumers, max_bulk_producers;
    uint64_t bulk_quota_words;
    uint32_t max_small_producers, small_table_threshold;
    uint64_t small_quota_words;
    uint32_t huge_pages, reserved;
} af_options;

af_static_assert_(sizeof(void *) == 8, ptr_size, "Ant Farm C ABI requires 64-bit pointers");
af_static_assert_(sizeof(af_completion_hook) == 16, hook_size, "completion hook size");
af_static_assert_(offsetof(af_completion_hook, context) == 0, hook_context_offset, "hook context offset");
af_static_assert_(offsetof(af_completion_hook, call) == 8, hook_call_offset, "hook callback offset");
af_static_assert_(sizeof(af_entry) == 24 && offsetof(af_entry, body_words) == 16, entry_layout, "entry layout");
af_static_assert_(sizeof(af_body) == 16 && offsetof(af_body, count) == 8, body_layout, "body layout");
af_static_assert_(sizeof(af_options) == 56 && offsetof(af_options, small_quota_words) == 40, options_layout, "options layout");

af_static_assert_(af_alignof_(af_options) == 8 && af_alignof_(af_entry) == 8 &&
                  af_alignof_(af_body) == 8 && af_alignof_(af_completion_hook) == 8, core_align, "natural ABI alignment");

/* Returns AF_ABI_VERSION of the linked library. A program built against an
   older header sees a larger value and keeps working: the surface is a superset. */
uint32_t af_abi_version(void);
/* Build features. RUNTIME is set once af_druntime_init has succeeded (the
   core cannot see the runtime archive before that); MIMALLOC and TSAN come
   from the archive's build; IO_URING is reserved for the loop. */
enum { AF_FEATURE_RUNTIME = 1u, AF_FEATURE_IO_URING = 2u, AF_FEATURE_MIMALLOC = 4u, AF_FEATURE_TSAN = 8u };
typedef struct af_build_info {
    uint32_t struct_size, abi_version;   /* in: the caller's layout */
    const char *library_version;         /* borrowed, static, NUL-terminated: "2.2.2-dev" */
    const char *compiler;                /* borrowed, static: D vendor and front-end version */
    uint32_t features, reserved;
} af_build_info;
af_static_assert_(sizeof(af_build_info) == 32 && offsetof(af_build_info, features) == 24, build_info_layout, "build info layout");
/* Fills the three outputs. AF_INVALID for a null, wrong-size or wrong-version
   input. Any thread; never free the strings. */
af_status af_build_info_get(af_build_info *);
/* antfarm's cost helpers, pure, any thread. cost_for_chunk: the class whose
   claims hold chunk entries; 128 or more gives 0, 0 or 1 gives AF_MAX_COST, a
   chunk between powers of two rounds down. root_cost_hint: the cheapest class
   whose claims over a table of count entries reach min(count, consumers),
   consumers being the Farm's live view count; small_threshold 0 is the default. */
uint32_t af_cost_for_chunk(uint32_t chunk);
uint32_t af_root_cost_hint(size_t count, uint64_t consumers, uint32_t small_threshold);
void af_options_default(af_options *out);
/* NULL options uses defaults. A valid out is cleared even on failure.
   Geometry and invalid settings return AF_INVALID; OS mapping/mutex failures
   return AF_SYSTEM_ERROR. ANTFARM_HUGE_PAGES overrides huge_pages. */
af_status af_create(const af_options *options, af_farm **out);
/* NULL is a no-op. All participants must be released and threads joined. */
void af_destroy(af_farm *farm);
uint32_t af_used_large_pages(const af_farm *farm); /* 1 when the ring got huge pages */
uint32_t af_can_fit(const af_farm *farm, af_callback call, size_t body_words, af_tier tier);
af_status af_register_producer(af_farm *farm, af_tier tier, af_token **out);
/* Consumes token. Use only with its issuing Farm. */
void af_unregister_producer(af_farm *farm, af_token *token);

/* All writes are allocation-free and return the accepted prefix length.
   Zero publishes no table and invokes no hook. Retry the remaining suffix.
   Bodies are copied before return; pointed-to objects are NOT copied.
   Pointers may be NULL only for zero-length spans. Length arithmetic is checked.
   Cost must be 0..7 or AF_COST_AUTO. Invalid callbacks, spans, tokens or
   impossible singleton sizes are fatal. The token and input storage have one
   exclusive writer.

   The optional hook joins all callbacks in this physical table and CAN RUN
   BEFORE WRITE RETURNS. Reserve a completion credit before publication.
   Its storage/context must remain stable until notification. The hook may
   release its own storage as its final access; otherwise retain it through
   callback return. Hooks and callbacks must not throw or longjmp. */
size_t af_write(af_farm *, const af_entry *, size_t count, af_token *, uint32_t avg_cost,
                const af_completion_hook *);
size_t af_write_bodies(af_farm *, af_callback, const af_body *, size_t count,
                       af_token *, uint32_t avg_cost, const af_completion_hook *);
size_t af_write_fixed(af_farm *, af_callback, const uint64_t *bodies,
                      size_t body_words, size_t count, af_token *, uint32_t avg_cost,
                      const af_completion_hook *);

af_status af_view_create(af_view **out);
/* Retries the transient frontier race internally. AF_FULL: the Farm already
   has 128 views; AF_INVALID: null arguments or an already subscribed view. */
af_status af_subscribe(af_view *, af_farm *);
/* One owner per view. Walking or unsubscribing from a Farm callback/hook is
   forbidden. A false result is an idle poll, NOT a global completion fence. */
uint32_t af_consume_next(af_view *);
void af_unsubscribe(af_view *);
/* Requires an unsubscribed view. NULL is a no-op. */
void af_view_destroy(af_view *);

/* Status-returning calls replace this calling thread's diagnostic. Borrowed,
   NUL-terminated, truncated to 511 bytes; never free. Not changed by writes,
   polling, successful teardown, or these queries. OS error is errno/GetLastError
   (raw 32-bit value), or zero when not applicable. */
const char *af_last_error_message(void);
int32_t af_last_os_error(void);
typedef void (*af_fatal_handler)(const char *, size_t, void *);
/* Install at quiescence. Handler may log/dump; it must not throw, longjmp or
   re-enter Farm operations. If it returns, abort follows. NULL resets it.
   A D Error inside any export, the runtime archive's included, reaches this
   handler and aborts; it never becomes a status (ABI 2; ABI 1 folded it into
   AF_RUNTIME_ERROR). */
void af_set_fatal_handler(af_fatal_handler, void *context);

/* Runs of payloads this view has claimed, and so executed, since it was
   created: one per chunk claim (0 for NULL). af_consume_next also returns
   nonzero for a table it only steps past (complete, or claimed by other
   views), so compare this count before and after to tell a call that ran
   work from one that only advanced. Never reset by af_unsubscribe. Read it on
   the thread that consumes through the view: the view's owner writes it. */
uint64_t af_view_claimed_runs(const af_view *);

/* Handles are exclusive owning capabilities, not copyable values. A token
   can move to another thread only through a synchronized, quiescent handoff.
   Use-after-release, forged pointers and concurrent handle destruction are
   invalid C memory accesses, not recoverable errors. No druntime initialization
   or thread attachment is needed for any function in this header. */
#ifdef __cplusplus
}
#endif
#endif
