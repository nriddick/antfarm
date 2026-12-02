// Fault-injected C boundary: each partial acquisition must be unwound exactly once.
#include "check.h"
#include "antfarm.hpp"
#include <cstring>
#include <initializer_list>
static bool fail_control, live_farm;
static unsigned destroyed, views, tokens, subscriptions;
static af_status view_result = AF_OK, subscribe_result = AF_OK, producer_result = AF_OK;
static const char *last_msg = "";
static int32_t last_os = 0;
void *operator new(size_t bytes, const std::nothrow_t &) noexcept {
    if (fail_control) { fail_control = false; return nullptr; }
    return ::operator new(bytes);
}
struct af_farm {};
struct af_token {};
struct af_view {};
static af_farm native_farm;
static af_token native_token;
static af_view native_view;
extern "C" af_status af_create(const af_options *, af_farm **out) {
    CHECK(!live_farm); live_farm = true; *out = &native_farm; return AF_OK;
}
extern "C" void af_destroy(af_farm *p) {
    CHECK(p == &native_farm && live_farm && !views && !tokens);
    live_farm = false; ++destroyed;
}
extern "C" af_status af_register_producer(af_farm *p, af_tier, af_token **out) {
    CHECK(p == &native_farm && live_farm); *out = nullptr;
    if (producer_result != AF_OK) return producer_result;
    CHECK(!tokens); ++tokens; *out = &native_token; return AF_OK;
}
extern "C" void af_unregister_producer(af_farm *p, af_token *t) {
    CHECK(p == &native_farm && t == &native_token && live_farm && tokens == 1); --tokens;
}
extern "C" af_status af_view_create(af_view **out) {
    *out = nullptr;
    if (view_result != AF_OK) return view_result;
    CHECK(!views); ++views; *out = &native_view; return AF_OK;
}
extern "C" af_status af_subscribe(af_view *v, af_farm *p) {
    CHECK(v == &native_view && p == &native_farm && live_farm && views == 1);
    ++subscriptions; return subscribe_result;
}
extern "C" void af_unsubscribe(af_view *v) { CHECK(v == &native_view && views == 1 && live_farm); }
extern "C" void af_view_destroy(af_view *v) { CHECK(v == &native_view && views == 1); --views; }
extern "C" const char *af_last_error_message(void) { return last_msg; }
extern "C" int32_t af_last_os_error(void) { return last_os; }
int main() {
    antfarm::farm f;
    fail_control = true;
    CHECK(antfarm::farm::create(f) == AF_ALLOCATION_FAILED);
    CHECK(!f.get() && !live_farm && destroyed == 1);
    CHECK(antfarm::farm::create(f) == AF_OK);
    antfarm::consumer c;
    view_result = AF_ALLOCATION_FAILED;
    CHECK(antfarm::consumer::create(c, f) == AF_ALLOCATION_FAILED && !views && !c.get());
    view_result = AF_OK;
    for (af_status status : {AF_RETRY, AF_FULL, AF_INVALID}) {
        subscribe_result = status;
        unsigned before = subscriptions;
        CHECK(antfarm::consumer::create(c, f) == status && !views && !c.get());
        CHECK(subscriptions == before + 1); // exactly one attempt, never spins
    }
    subscribe_result = AF_OK;
    CHECK(antfarm::consumer::create(c, f) == AF_OK);
    antfarm::producer p;
    producer_result = AF_FULL;
    CHECK(antfarm::producer::create(p, f) == AF_FULL && !tokens && !p.get());
    producer_result = AF_OK;
    CHECK(antfarm::producer::create(p, f) == AF_OK);
    f = antfarm::farm();
    CHECK(live_farm); // both independent participants retain ownership
    p = antfarm::producer();
    CHECK(live_farm && !tokens);
    c = antfarm::consumer();
    CHECK(!live_farm && !views && destroyed == 2);
#if ANTFARM_CPP_EXCEPTIONS
    // Control-block allocation failure is wrapper-originated and must not leak stale C TLS text.
    last_msg = "stale C diagnostic";
    last_os = 99;
    fail_control = true;
    try { auto f2 = antfarm::farm::make(); (void)f2; CHECK(false); }
    catch (const antfarm::error &e) {
        CHECK(e.status == AF_ALLOCATION_FAILED && e.os_error == 0);
        CHECK(std::strstr(e.what(), "stale") == nullptr);
    }
    CHECK(!live_farm && destroyed == 3);
    // C-originated failure in consumer::make carries the C diagnostic and os_error, and destroys the view.
    auto f3 = antfarm::farm::make();
    subscribe_result = AF_FULL;
    last_msg = "stub subscribe full";
    last_os = 17;
    try { auto c2 = antfarm::consumer::make(f3); (void)c2; CHECK(false); }
    catch (const antfarm::error &e) {
        CHECK(e.status == AF_FULL && e.os_error == 17);
        CHECK(std::strcmp(e.what(), "stub subscribe full") == 0);
    }
    CHECK(!views);
    subscribe_result = AF_OK;
    last_msg = "";
    last_os = 0;
#endif
    puts("C++ retry and allocation rollback checks passed");
    return 0;
}
