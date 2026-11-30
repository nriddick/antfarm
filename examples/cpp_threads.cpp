// C++11 application threads + the runtime-free C++11 ownership wrappers (no druntime).
#include "antfarm.hpp"
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <thread>

static const size_t count = 256;
static uint64_t squares[count];
static std::atomic<size_t> completed{0};

extern "C" void square(const uint64_t *body, size_t words) noexcept {
    if (words != 1 || body[0] >= count) std::abort();
    const size_t i = static_cast<size_t>(body[0]);
    squares[i] = i * i; // Each single-shot payload owns a distinct output slot.
    completed.fetch_add(1, std::memory_order_release);
}

static void check(af_status status) {
    if (status != AF_OK) {
        std::fprintf(stderr, "%s\n", af_last_error_message());
        std::abort();
    }
}

int main() {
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
    uint64_t indices[count];
    for (size_t i = 0; i < count; ++i) indices[i] = i;
    for (size_t sent = 0; sent < count;) {
        const size_t accepted = producer.write_fixed(square, indices + sent, 1, count - sent);
        sent += accepted; // Retry only the unaccepted suffix; zero is backpressure.
        if (!accepted) std::this_thread::yield();
    }
    // An idle poll is not completion. Count work, then join callback returns.
    while (completed.load(std::memory_order_acquire) != count) std::this_thread::yield();
    stop.store(true, std::memory_order_release);
    for (auto &worker : workers) worker.join();
    uint64_t sum = 0;
    for (auto value : squares) sum += value;
    // Destroyed in reverse declaration order after workers join: consumers, producer, farm.
    std::printf("native threads: 256 squares summed to %llu\n", static_cast<unsigned long long>(sum));
    return sum == 5559680 ? 0 : 1;
}
