/* cc -std=c11 -Iinclude examples/c_core.c libantfarm_core.a -pthread */
#include "antfarm.h"
#include <stdio.h>
#include <stdlib.h>

typedef struct work_ctx {
    uint64_t sum;
    unsigned finished;
} work_ctx;

/* Pass context pointers inline as uint64_t words in the payload body so
   callbacks stay stateless and need no globals. */
static void add(const uint64_t *body, size_t words) {
    if (words != 2) abort();
    work_ctx *ctx = (work_ctx *)(uintptr_t)body[0];
    ctx->sum += body[1];
}
static void complete(void *context) { ((work_ctx *)context)->finished = 1; }
static void check(af_status status) {
    if (status != AF_OK) { fprintf(stderr, "%s\n", af_last_error_message()); exit(1); }
}
int main(void) {
    af_farm *farm = NULL; af_token *token = NULL; af_view *view = NULL;
    check(af_create(NULL, &farm));
    check(af_register_producer(farm, AF_SMALL, &token));
    check(af_view_create(&view)); check(af_subscribe(view, farm));
    work_ctx ctx = {0, 0};
    const uint64_t ctx_word = (uint64_t)(uintptr_t)&ctx;
    const uint64_t jobs[][2] = {{ctx_word, 2}, {ctx_word, 3}, {ctx_word, 5}};
    const af_completion_hook hook = {&ctx, complete};
    if (af_write_fixed(farm, add, &jobs[0][0], 2, 3, token, AF_DEFAULT_COST, &hook) != 3) return 1;
    while (!ctx.finished) af_consume_next(view);
    printf("sum = %llu\n", (unsigned long long)ctx.sum);
    af_unsubscribe(view); af_view_destroy(view);
    af_unregister_producer(farm, token); af_destroy(farm);
    return ctx.sum == 10 ? 0 : 1;
}
