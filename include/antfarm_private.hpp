/* C++11 ownership adapter for private root parks. Callbacks and child cohorts
   stay raw C; cohorts are owned by their parent actor, not by the caller. */
#ifndef ANTFARM_PRIVATE_HPP
#define ANTFARM_PRIVATE_HPP
#include "antfarm.hpp"
#include "antfarm_private.h"

namespace antfarm {
namespace detail {
inline void release_private_roots(af_farm *, af_private_roots *p) noexcept { af_private_roots_destroy(p); }
}
// Owns one root park and retains its Farm, so the park is destroyed first.
// Destruction is af_private_roots_destroy: drain live roots and take every
// tracked outcome before scope exit, unwinding included, or teardown is fatal.
// Same factory rules as antfarm.hpp: empty output, unchanged on failure.
class private_roots {
    detail::farm_owned<af_private_roots, detail::release_private_roots> owned_;
public:
    private_roots() noexcept = default;
    static af_status create(private_roots &out, const farm &f, const af_private_root_options &options,
                            const af_actor_allocator *allocator = nullptr) noexcept {
        if (out.get()) return AF_BUSY;
        af_private_roots *p = nullptr;
        const af_status s = af_private_roots_create(f.get(), &options, allocator, &p);
        if (s != AF_OK) return s;
        out.owned_.assign(f.value_, p);
        return AF_OK;
    }
    // Defined only with exceptions; calling make without them is a link error.
    // Keep the class identical across build modes; use create in either mode.
    static private_roots make(const farm &f, const af_private_root_options &options,
                              const af_actor_allocator *allocator = nullptr);
    private_roots(const private_roots &) = delete;
    private_roots &operator=(const private_roots &) = delete;
    private_roots(private_roots &&) noexcept = default;
    private_roots &operator=(private_roots &&) noexcept = default;
    af_private_roots *get() const noexcept { return owned_.get(); }
    size_t live() noexcept { return af_private_roots_live(get()); }
    void collect() noexcept { af_private_roots_collect(get()); }
    af_private_pump_count pump(af_token *token, size_t limit = 0,
                               uint32_t cost = AF_PRIVATE_AUTO_COST) noexcept {
        return af_private_roots_pump(get(), token, limit, cost);
    }
    af_status spawn_copy(const void *initial, int64_t deadline = AF_PRIVATE_NO_DEADLINE,
                         af_private_root_handle *handle = nullptr) noexcept {
        return af_private_root_spawn_copy(get(), initial, deadline, handle);
    }
    af_status spawn_init(af_actor_initializer init, void *user, size_t index,
                         int64_t deadline = AF_PRIVATE_NO_DEADLINE,
                         af_private_root_handle *handle = nullptr) noexcept {
        return af_private_root_spawn_init(get(), init, user, index, deadline, handle);
    }
    bool take_outcome(af_private_root_outcome &out) noexcept {
        return af_private_root_take_outcome(get(), &out) != 0;
    }
    size_t cancel_all() noexcept { return af_private_roots_cancel_all(get()); }
};
#if ANTFARM_CPP_EXCEPTIONS
inline private_roots private_roots::make(const farm &f, const af_private_root_options &options,
                                         const af_actor_allocator *allocator) {
    af_private_roots *p = nullptr;
    check_c(af_private_roots_create(f.get(), &options, allocator, &p));
    private_roots out; out.owned_.assign(f.value_, p); return out;
}
#endif
} // namespace antfarm
#endif
