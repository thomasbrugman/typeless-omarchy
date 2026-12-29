/*
 * libtypeless-runtime.c - interoperable reimplementation of Typeless'
 * linux-shared/libtypeless-runtime.so (the small shutdown/spawn gate that the
 * app loads from resources/lib/linux-shared/build/linux/<arch>/).
 *
 * Semantics match the x64 build:
 *   typeless_request_shutdown()  sets the shutdown flag, then waits for any
 *                                  in-flight spawn to call
 *                                  typeless_end_native_spawn().
 *   typeless_shutdown_requested() returns the flag (0/1).
 *   typeless_begin_native_spawn() returns 0 when shutdown was requested;
 *                                  otherwise returns 1 and keeps the spawn
 *                                  mutex locked until typeless_end_native_spawn().
 *   typeless_end_native_spawn()   releases the spawn mutex.
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <stdbool.h>

#define RT_EXPORT __attribute__((visibility("default")))

static pthread_mutex_t g_spawn_mutex = PTHREAD_MUTEX_INITIALIZER;
static bool g_shutdown_requested = false;

RT_EXPORT void typeless_request_shutdown(void)
{
    g_shutdown_requested = true;
    /* Wait for any spawn that began before the flag was set. */
    pthread_mutex_lock(&g_spawn_mutex);
    pthread_mutex_unlock(&g_spawn_mutex);
}

RT_EXPORT bool typeless_shutdown_requested(void)
{
    return g_shutdown_requested;
}

RT_EXPORT int typeless_begin_native_spawn(void)
{
    if (pthread_mutex_lock(&g_spawn_mutex) != 0)
        return 0;
    if (typeless_shutdown_requested()) {
        pthread_mutex_unlock(&g_spawn_mutex);
        return 0;
    }
    return 1;  /* caller owns the lock until typeless_end_native_spawn() */
}

RT_EXPORT void typeless_end_native_spawn(void)
{
    pthread_mutex_unlock(&g_spawn_mutex);
}
