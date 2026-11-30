#ifndef AF_TEST_CHECK_H
#define AF_TEST_CHECK_H
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
/* Test operations and checks must execute even in an NDEBUG client build. */
#define CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
    abort(); \
} } while (0)
/* Shared fatal-handler observer for death tests. When context is non-NULL,
   pass the address of a self-pointer (void *ctx = &ctx) to verify that
   af_set_fatal_handler forwards its context pointer intact. */
static inline void af_test_fatal_observer(const char *message, size_t bytes, void *context) {
    if (context) {
        CHECK(*(void *const *)context == context);
    }
    fprintf(stderr, "C_FATAL_OBSERVER: %.*s\n", (int)bytes, message);
    fflush(stderr);
}
#endif
