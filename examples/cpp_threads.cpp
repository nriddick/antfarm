// C++11 application threads + the runtime-free C++11 ownership wrappers (no druntime).
#include "antfarm.hpp"
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <thread>

static const size_t count = 256;

struct work_ctx {
    uint64_t squares[count];
    std::atomic<size_t> completed;
    work_ctx() noexcept : squares{}, completed(0) {}
};

// Pass the context pointer in body[0] and the work index in body[1] so
// callbacks stay stateless and need no globals.
extern "C" void square(const uint64_t *body, size_t words) noexcept {
    if (words != 2 || body[1] >= count) std::abort();
    auto *ctx = reinterpret_cast<work_ctx *>(static_cast<uintptr_t>(body[0]));
    const size_t i = static_cast<size_t>(body[1]);
    ctx->squares[i] = i * i; // Each single-shot payload owns a distinct output slot.
    ctx->completed.fetch_add(1, std::memory_order_release);
}

static void check(af_status status) {
    if (status != AF_OK) {
        std::fprintf(stderr, "%s\n", af_last_error_message());
        std::abort();
    }
}

int main() {
    work_ctx ctx{};
    antfarm::farm farm;
    antfarm::producer producer;
    antfarm::consumer consumers[2];
    check(antfarm::farm::create(farm));
    check(antfarm::producer::create(producer, farm, AF_SMALL));
    // Subscribe before publishing. Each consumer view has one exclusive owner at a time.
    for (auto &consumer : consumers)
        check(antfarm::consumer::create(consumer, farm));

    std::atomic<bool> stop{false};
    std::thread workers[2];
    for (size_t i = 0; i < 2; ++i) {
        antfarm::consumer &consumer = consumers[i];
        workers[i] = std::thread([&consumer, &stop] {
            while (!stop.load(std::memory_order_acquire)) {
                if (!consumer.poll()) std::this_thread::yield();
            }
        });
    }
    uint64_t jobs[count][2];
    const uint64_t ctx_word = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(&ctx));
    for (size_t i = 0; i < count; ++i) {
        jobs[i][0] = ctx_word;
        jobs[i][1] = i;
    }
    for (size_t sent = 0; sent < count;) {
        const size_t accepted = producer.write_fixed(square, &jobs[sent][0], 2, count - sent);
        sent += accepted; // Retry only the unaccepted suffix; zero is backpressure.
        if (!accepted) std::this_thread::yield();
    }
    // An idle poll is not completion. Count work, then join callback returns.
    while (ctx.completed.load(std::memory_order_acquire) != count) std::this_thread::yield();
    stop.store(true, std::memory_order_release);
    for (auto &worker : workers) worker.join();
    uint64_t sum = 0;
    for (auto value : ctx.squares) sum += value;
    // Destroyed in reverse declaration order after workers join: consumers, producer, farm.
    std::printf("native threads: 256 squares summed to %llu\n", static_cast<unsigned long long>(sum));
    return sum == 5559680 ? 0 : 1;
}
