// Host services for thread-owned executable arenas. No guest state lives here.
#include <stddef.h>
#include <stdbool.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#ifdef __APPLE__
#include <libkern/OSCacheControl.h>
#endif

static pthread_key_t key;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static int key_error;
struct owner {
    void (*release)(void *);
    max_align_t cache[];
};
static void destroy(void *ptr) {
    struct owner *owner = ptr;
    owner->release(owner->cache);
    free(owner);
}
static void create_key(void) { key_error = pthread_key_create(&key, destroy); }

void *zaza_jit_thread_cache(size_t size, void (*release)(void *)) {
    if (pthread_once(&once, create_key) || key_error) return NULL;
    struct owner *owner = calloc(1, sizeof(*owner) + size);
    if (!owner) return NULL;
    owner->release = release;
    if (pthread_setspecific(key, owner)) { free(owner); return NULL; }
    return owner->cache;
}
void *zaza_jit_alloc(size_t size) {
    int flags = MAP_PRIVATE | MAP_ANON;
    int prot = PROT_READ | PROT_WRITE;
#ifdef __APPLE__
    flags |= MAP_JIT;
    prot |= PROT_EXEC;
#endif
    void *ptr = mmap(NULL, size, prot, flags, -1, 0);
    return ptr == MAP_FAILED ? NULL : ptr;
}
void zaza_jit_free(void *base, size_t size) { munmap(base, size); }

bool zaza_jit_publish(void *dst, const void *src, size_t bytes, void *base, size_t size) {
#ifdef __APPLE__
    pthread_jit_write_protect_np(0);
    memcpy(dst, src, bytes);
    pthread_jit_write_protect_np(1);
    sys_icache_invalidate(dst, bytes);
#else
    if (mprotect(base, size, PROT_READ | PROT_WRITE)) return 0;
    memcpy(dst, src, bytes);
    __builtin___clear_cache(dst, (char *)dst + bytes);
    if (mprotect(base, size, PROT_READ | PROT_EXEC)) return 0;
#endif
    return 1;
}
