// Smoke test for libtypeless-runtime.so (the shutdown / spawn gate loaded by
// the 2.5.0 app from linux-shared/build/linux/<arch>/).
#include <assert.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdio.h>
#include <unistd.h>

extern void typeless_request_shutdown(void);
extern bool typeless_shutdown_requested(void);
extern int typeless_begin_native_spawn(void);
extern void typeless_end_native_spawn(void);

static void *request_shutdown(void *arg)
{
    typeless_request_shutdown();
    *(int *)arg = 1;
    return NULL;
}

int main(void)
{
    assert(typeless_shutdown_requested() == false);
    assert(typeless_begin_native_spawn() == 1);

    // request_shutdown waits for the in-flight spawn to finish.
    int done = 0;
    pthread_t th;
    assert(pthread_create(&th, NULL, request_shutdown, &done) == 0);
    usleep(100 * 1000);
    assert(done == 0);
    typeless_end_native_spawn();
    assert(pthread_join(th, NULL) == 0);
    assert(done == 1);

    assert(typeless_shutdown_requested() == true);
    assert(typeless_begin_native_spawn() == 0);
    printf("runtime_test: PASS\n");
    return 0;
}
