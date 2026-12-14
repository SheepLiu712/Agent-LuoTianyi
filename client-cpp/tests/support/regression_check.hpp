#pragma once
#include <cstdio>
#include <cstdlib>

// Fail even in worker callbacks or catch-all blocks, including Release builds.
#define REGRESSION_CHECK(condition)                                                   \
    do {                                                                              \
        if (!(condition)) {                                                           \
            std::fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
            std::exit(EXIT_FAILURE);                                                  \
        }                                                                             \
    } while (false)
