/* C++11 ownership adapter. No exceptions cross a Farm callback. */
#ifndef ANTFARM_HPP
#define ANTFARM_HPP
#include "antfarm.h"
#include <atomic>
#include <new>
#include <utility>
#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)
#define ANTFARM_CPP_EXCEPTIONS 1
#include <stdexcept>
#else
#define ANTFARM_CPP_EXCEPTIONS 0
#endif

namespace antfarm {
namespace detail {
struct farm_control {
    std::atomic<size_t> references;
    af_farm *value;
    explicit farm_control(af_farm *p) noexcept : references(1), value(p) {}
};
// Only ownership changes touch this counter; write/poll go straight to C.
class farm_ref {
    farm_control *p_ = nullptr;
public:
    farm_ref() noexcept = default;
    explicit farm_ref(farm_control *p) noexcept : p_(p) {}
    farm_ref(const farm_ref &r) noexcept : p_(r.p_) {
        if (p_) p_->references.fetch_add(1, std::memory_order_relaxed);
    }
    farm_ref(farm_ref &&r) noexcept : p_(r.p_) { r.p_ = nullptr; }
    farm_ref &operator=(farm_ref r) noexcept { std::swap(p_, r.p_); return *this; }
    ~farm_ref() {
        // The final owner acquires all earlier releases before destroying Farm.
        if (p_ && p_->references.fetch_sub(1, std::memory_order_acq_rel) == 1) {
            af_destroy(p_->value); delete p_;
        }
    }
    af_farm *get() const noexcept { return p_ ? p_->value : nullptr; }
};
template <typename T, void (*Release)(af_farm *, T *)>
class farm_owned {
    farm_ref farm_;
    T *value_ = nullptr;
public:
    farm_owned() noexcept = default;
    ~farm_owned() { reset(); }
    farm_owned(const farm_owned &) = delete;
    farm_owned &operator=(const farm_owned &) = delete;
    farm_owned(farm_owned &&o) noexcept : farm_(std::move(o.farm_)), value_(o.value_) { o.value_ = nullptr; }
    farm_owned &operator=(farm_owned &&o) noexcept {
        if (this != &o) { reset(); farm_ = std::move(o.farm_); value_ = o.value_; o.value_ = nullptr; }
        return *this;
    }
    void reset() noexcept { if (value_) { Release(farm_.get(), value_); value_ = nullptr; } }
    void assign(const farm_ref &f, T *p) noexcept { farm_ = f; value_ = p; }
    af_farm *farm() const noexcept { return farm_.get(); }
    T *get() const noexcept { return value_; }
};
inline void release_token(af_farm *f, af_token *p) noexcept { af_unregister_producer(f, p); }
inline void release_view(af_farm *, af_view *p) noexcept { af_unsubscribe(p); af_view_destroy(p); }
}

#if ANTFARM_CPP_EXCEPTIONS
class error : public std::runtime_error {
    static const char *message(af_status s) noexcept {
        switch (s) {
        case AF_INVALID: return "invalid Ant Farm arguments";
        case AF_FULL: return "Ant Farm capacity full";
        case AF_RETRY: return "Ant Farm subscription must be retried";
        case AF_ALLOCATION_FAILED: return "Ant Farm allocation failed";
        case AF_SYSTEM_ERROR: return "Ant Farm system error";
        case AF_BUSY: return "Ant Farm busy: output owns a handle, or the target is active";
        case AF_RUNTIME_ERROR: return "Ant Farm runtime error";
        case 8u: return "Ant Farm actor initializer failed";         /* AF_ACTOR_INITIALIZER_FAILED */
        case 9u: return "Ant Farm private root park is retiring";    /* AF_PRIVATE_RETIRING */
        case 10u: return "Ant Farm private root park is empty";      /* AF_PRIVATE_EMPTY */
        case 112u: return "Ant Farm host wait timed out";            /* AF_HOST_TIMED_OUT */
        case 113u: return "Ant Farm host worker failed";             /* AF_HOST_WORKER_FAILED */
        default: return "Ant Farm status";
        }
    }
    static const char *detail_or_message(af_status s, const char *detail) noexcept {
        return (detail && detail[0]) ? detail : message(s);
    }
public:
    af_status status;
    int32_t os_error;
    explicit error(af_status s) : std::runtime_error(message(s)), status(s), os_error(0) {}
    error(af_status s, const char *detail, int32_t os_err = 0)
        : std::runtime_error(detail_or_message(s, detail)), status(s), os_error(os_err) {}
    /* Capture the calling thread's C diagnostic; call only immediately after a
       failing af_* C export (not after wrapper-originated statuses). */
    static error from_last(af_status s) {
        return error(s, af_last_error_message(), af_last_os_error());
    }
};
inline void check(af_status status) { if (status != AF_OK) throw error(status); }
inline void check_c(af_status status) { if (status != AF_OK) throw error::from_last(status); }
#endif

class producer;
class consumer;
class private_roots; // antfarm_private.hpp
// Default constructors are empty in every build. Factories require empty output
// and leave it unchanged on failure. Status is authoritative: wrapper errors
// (busy output/control allocation) do not set the C thread diagnostic.
// Only get(), moves and destruction accept an empty object: write, poll and
// the private_roots operations pass its null handle to C, which is a fatal
// contract violation in every build. Check the factory status before use.
class farm {
    detail::farm_ref value_;
    friend class producer;
    friend class consumer;
    friend class private_roots;
public:
    farm() noexcept = default;
    static af_status create(farm &out, const af_options *options = nullptr) noexcept {
        if (out.get()) return AF_BUSY;
        af_farm *p = nullptr;
        const af_status s = af_create(options, &p);
        if (s != AF_OK) return s;
        auto control = new (std::nothrow) detail::farm_control(p);
        if (!control) { af_destroy(p); return AF_ALLOCATION_FAILED; }
        out.value_ = detail::farm_ref(control);
        return AF_OK;
    }
    // Defined only with exceptions; calling make without them is a link error.
    // Keep the class identical across build modes; use create in either mode.
    static farm make(const af_options *options = nullptr);
    farm(const farm &) = delete;
    farm &operator=(const farm &) = delete;
    farm(farm &&) noexcept = default;
    farm &operator=(farm &&) noexcept = default;
    af_farm *get() const noexcept { return value_.get(); }
};
class producer {
    detail::farm_owned<af_token, detail::release_token> owned_;
public:
    producer() noexcept = default;
    static af_status create(producer &out, const farm &f, af_tier tier = AF_SMALL) noexcept {
        if (out.get()) return AF_BUSY;
        af_token *p = nullptr;
        const af_status s = af_register_producer(f.get(), tier, &p);
        if (s != AF_OK) return s;
        out.owned_.assign(f.value_, p);
        return AF_OK;
    }
    // Defined only with exceptions; calling make without them is a link error.
    // Keep the class identical across build modes; use create in either mode.
    static producer make(const farm &f, af_tier tier = AF_SMALL);
    producer(const producer &) = delete;
    producer &operator=(const producer &) = delete;
    producer(producer &&) noexcept = default;
    producer &operator=(producer &&) noexcept = default;
    af_token *get() const noexcept { return owned_.get(); }
    size_t write(const af_entry *p, size_t n, uint32_t cost = AF_DEFAULT_COST,
                 const af_completion_hook *hook = nullptr) noexcept {
        return af_write(owned_.farm(), p, n, get(), cost, hook);
    }
    size_t write(af_callback call, const af_body *p, size_t n, uint32_t cost = AF_DEFAULT_COST,
                 const af_completion_hook *hook = nullptr) noexcept {
        return af_write_bodies(owned_.farm(), call, p, n, get(), cost, hook);
    }
    size_t write_fixed(af_callback call, const uint64_t *p, size_t width, size_t n,
                       uint32_t cost = AF_DEFAULT_COST, const af_completion_hook *hook = nullptr) noexcept {
        return af_write_fixed(owned_.farm(), call, p, width, n, get(), cost, hook);
    }
};
class consumer {
    detail::farm_owned<af_view, detail::release_view> owned_;
public:
    consumer() noexcept = default;
    // af_subscribe retries the transient frontier race itself.
    static af_status create(consumer &out, const farm &f) noexcept {
        if (out.get()) return AF_BUSY;
        if (!f.get()) return AF_INVALID;
        af_view *p = nullptr;
        af_status s = af_view_create(&p);
        if (s != AF_OK) return s;
        s = af_subscribe(p, f.get());
        if (s != AF_OK) { af_view_destroy(p); return s; }
        out.owned_.assign(f.value_, p);
        return AF_OK;
    }
    // Defined only with exceptions; calling make without them is a link error.
    // Keep the class identical across build modes; use create in either mode.
    static consumer make(const farm &f);
    consumer(const consumer &) = delete;
    consumer &operator=(const consumer &) = delete;
    consumer(consumer &&) noexcept = default;
    consumer &operator=(consumer &&) noexcept = default;
    af_view *get() const noexcept { return owned_.get(); }
    bool poll() noexcept { return af_consume_next(get()) != 0; }
    uint64_t claimed_runs() const noexcept { return af_view_claimed_runs(get()); }
};
#if ANTFARM_CPP_EXCEPTIONS
inline farm farm::make(const af_options *options) {
    af_farm *p = nullptr;
    check_c(af_create(options, &p));
    auto control = new (std::nothrow) detail::farm_control(p);
    if (!control) { af_destroy(p); throw error(AF_ALLOCATION_FAILED); }
    farm out; out.value_ = detail::farm_ref(control); return out;
}
inline producer producer::make(const farm &f, af_tier tier) {
    af_token *p = nullptr;
    check_c(af_register_producer(f.get(), tier, &p));
    producer out; out.owned_.assign(f.value_, p); return out;
}
inline consumer consumer::make(const farm &f) {
    if (!f.get()) throw error(AF_INVALID, "empty Ant Farm handle");
    af_view *p = nullptr;
    check_c(af_view_create(&p));
    const af_status s = af_subscribe(p, f.get());
    if (s != AF_OK) {
        auto err = error::from_last(s);
        af_view_destroy(p);
        throw err;
    }
    consumer out; out.owned_.assign(f.value_, p); return out;
}
#endif
} // namespace antfarm
#endif
