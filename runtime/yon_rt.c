/* SPDX-License-Identifier: AGPL-3.0-only */
/* Copyright (c) 2026 Antonio Mennillo <antoniomennillo87@gmail.com> */
/* yon_rt.c — implementation of the cross-space runtime API.
 *
 * A program has multiple logical Spaces. Each Space owns a SEPARATE heap; the
 * g_spaces[] table holds only the per-Space metadata (name, occupancy, fold,
 * accumulator) plus a pointer to that heap. Space data never lives inline in
 * the table — it lives in the heap the pointer refers to, so the table is a
 * registry (name -> heap), not a data store.
 *
 * Backend (selected via YON_BACKEND, default separate):
 *   L2_SEPARATE — each Space gets its own private yon_xheap_t in-process
 *                 (default). A fork()ed spawn replica inherits a private COW
 *                 copy, so no Space heap is shared across processes. shm is
 *                 reserved for the wire (the cross-process channel), never for
 *                 a Space heap.
 *   L2_SHM      — opt-in (YON_BACKEND=shm): each Space heap is backed by a named
 *                 POSIX shared-memory segment "/y<world>p_<NAME>" so the heap
 *                 itself is attachable from another process (PostgreSQL-style).
 *                 If the shm segment cannot be created, __Default falls back
 *                 to a private heap and any other Space to the global heap
 *                 g_yon_heap.
 *
 * The ABI is identical across backends; only the heap backing differs.
 */

#ifndef _GNU_SOURCE
#define _GNU_SOURCE  /* for strdup */
#endif
#include "yon_rt.h"
#include "yon_refusals.h"
#include "yon_trie.h"
#include "yon_leech_store.h"
#include "xleech2_mphf.h"
#include "xleech2_heap.h"
#include "leech_theta.h"
#include "yon_mmap.h"
#include "yon_arena.h"
#include "yon_curtis_canon.h"
#include <stdlib.h>
#include <unistd.h>
#include <string.h>
#include <stdio.h>
#include <sys/mman.h>
/* macOS: MAP_ANONYMOUS may be spelled MAP_ANON (BSD). */
#ifndef MAP_ANONYMOUS
#define MAP_ANONYMOUS MAP_ANON
#endif

/* The identity head: every place instance's payload begins with the 8-byte
   nominal type root of its place, little-endian. It ENTERS the content
   address by construction (it is content), so two places with identical
   field bytes get different slots, and index_lookup's memcmp stays honest
   (the hash covers exactly the stored bytes). Disjointness of the coproduct
   as a theorem of the heap — guaranteed modulo a 64-bit root collision. */
#define YON_ROOT_HEAD_BYTES 8u
#include <sys/file.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif
#include <pthread.h>   /* PROCESS_SHARED mutex for the cross-process shm wire */
#include <errno.h>     /* EBUSY: bounded lock acquisition */
#include <sys/stat.h>
#include <fcntl.h>
#include <time.h>
#include <signal.h>
#include <sys/wait.h>
#include <sys/random.h>   /* getentropy: the world instance tag */
#ifdef __APPLE__
#include <sys/event.h>    /* kqueue: the reaper waits for the launcher */
#endif

/* ============================================================== */
/* Physical singleton heap + Space table                          */
/* ============================================================== */

#define YON_MAX_SPACES 64

/* Backend mode (process-per-Space; a Space heap is not a shared address space
 * by default):
 *   L2_SEPARATE = one private yon_xheap_t per heap_id (default); a fork()ed
 *                 spawn replica gets its own COW copy
 *   L2_SHM      = each Space heap backed by POSIX shared memory (opt-in)
 *
 * Selectable via the env var YON_BACKEND={separate,shm}; default separate. */
typedef enum {
    YON_BACKEND_L2_SEPARATE = 1,
    YON_BACKEND_L2_SHM      = 2
} yon_backend_t;

/* Default: each Space gets its OWN private heap; shm is reserved for the wire
 * (the cross-process channel), not for Space heaps. Set YON_BACKEND=shm to opt
 * a Space heap into shared memory (needed only when a Space's heap itself must
 * be attached from another process). */
static yon_backend_t g_backend = YON_BACKEND_L2_SEPARATE;
static yon_xheap_t *g_yon_heap = NULL;        /* global DS heap, all backends */
static int g_initialized = 0;

/* Space registry. Has an optional `fold_name` for the topos semilattice (a
 * characteristic of the topos itself, not of the dispatch). The cross-space
 * relations are in the g_geom_morphisms[] registry. */
static struct {
    char          name[256];       /* inline, no heap allocation */
    uint32_t      occupancy;
    char          fold_name[256];  /* empty string = no fold declared */
    yon_xheap_t  *heap;
    /* Tracking of the current accumulator section. When the space has a fold
     * declared, each new section calls fold with this as prev. Initially
     * YON_SECTION_INVALID = bottom. */
    yon_section_t accumulator;
    /* Space death-watch (1.2 region-reaping, NOT a garbage collector). Counts
     * the STATIC, compiler-provided, FINITE set of NAMED incoming communication
     * arcs still open for this Space (the inter-Space graph's in-degree, wire +
     * import). -1 = unwatched (an isolated / pure-producer Space, or one whose
     * in-degree the compiler did not arm); >= 0 = named arcs left before the
     * WHOLE-Space heap is reaped. This is one counter per REGION, decremented
     * once per named arc EOF — never a per-object refcount, never a trace. */
    int32_t       deathwatch_pending;
    /* The Space's FNV heap for values: the head of its chain (Text, lists,
     * HashMap / HashSet nodes, closures). Made on the Space's first entry;
     * the entry/default Space's is g_yon_heap at startup. */
    yon_xheap_t  *ds;
    /* Calls into this Space running now (a call can come back into a Space
     * already on the stack); a region ends only when none is left. */
    uint32_t      active;
    /* The regions the Space's two heaps live in (SystemOs), made when the
     * Space starts: one for its FnvHeap, one for its LeechHeap. */
    int64_t       fnv_region;
    int64_t       leech_region;
    /* The numbered parts of each heap (its segments, the generations of its
     * index) mapped in this process, and the pieces of its gestation area,
     * which belong to this process alone: made on the first ask. */
    int64_t      *heap_parts[2];
    int64_t      *heap_scratch[2];
} g_spaces[YON_MAX_SPACES];

/* A heap starts with one segment of 196,560 slots in a region of its own and
 * gains one more segment, in a region of the same size, when the first is
 * full. A segment of the FnvHeap holds its slot table (two words a slot) and a
 * payload area of 32 bytes a slot, the measured size of the values the
 * programs put (16 to 34 bytes a slot). The segments of the LeechHeap are
 * made by its house in the prelude, level by level. */
#define YON_SEGMENT_SLOTS          196560
#define YON_FNV_SEGMENT_WORDS      ((int64_t)YON_SEGMENT_SLOTS * (2 + 4))
/* The root of the FnvHeap of a Space: 64 words of its state and a directory
 * of the words of each of its parts (65,536 segments, 64 generations of its
 * index). The segments themselves are parts, asked for by number. */
#define YON_HEAP_PARTS             (65536 + 64)
#define YON_FNV_ROOT_WORDS         ((int64_t)64 + YON_HEAP_PARTS)
/* The root of the LeechHeap of a Space: 64 words of its state and, for each
 * node of the 32-way tree over the shell (1 + 6 + 192 + 6,143 + 196,560), the
 * next generation free at its place. */
#define YON_LEECH_ROOT_WORDS       ((int64_t)64 + 202902)
/* A piece of a gestation area: 2^20 words, at most 1,024 pieces. */
#define YON_SCRATCH_WORDS          ((int64_t)1 << 20)
#define YON_SCRATCH_PIECES         1024
int64_t yon_rt_sys_map(int64_t words);
static int64_t yon_sys_shared_named(const char *name, int64_t words);
static uint32_t g_n_spaces;
/* The kernel name of part n of heap k of a Space ('r' its root). */
static void yon_heap_part_name(char *out, size_t outsz, uint32_t id, int k,
                               char what, int64_t n);
static int yon_heaps_shared(void);
static void space_heap_regions(uint32_t id) {
    if (yon_heaps_shared()) {
        /* the replicas of a Space share its heaps: the root by name */
        char n[64];
        yon_heap_part_name(n, sizeof(n), id, 0, 'r', 0);
        g_spaces[id].fnv_region = yon_sys_shared_named(n, YON_FNV_ROOT_WORDS);
        yon_heap_part_name(n, sizeof(n), id, 1, 'r', 0);
        g_spaces[id].leech_region = yon_sys_shared_named(n, YON_LEECH_ROOT_WORDS);
    } else {
        g_spaces[id].fnv_region = yon_rt_sys_map(YON_FNV_ROOT_WORDS);
        g_spaces[id].leech_region = yon_rt_sys_map(YON_LEECH_ROOT_WORDS);
    }
}

static uint32_t g_n_spaces = 0;

/* Helper: return the physical heap associated with heap_id, per backend.
 * Exposed as yon_rt_heap_for in the header. */
yon_xheap_t *yon_rt_heap_for(uint32_t heap_id) {
    if (heap_id >= g_n_spaces) return g_yon_heap;  /* safe fallback */
    if (g_spaces[heap_id].heap) return g_spaces[heap_id].heap;
    return g_yon_heap;
}

/* Internal short name for yon_rt_heap_for. */
static yon_xheap_t *heap_for(uint32_t heap_id) {
    return yon_rt_heap_for(heap_id);
}

/* atexit hook: report the drop counter. Gated behind YON_DEBUG_DROPS so the
   automatic reclaim (which fires in nearly every program) stays silent by
   default; the counter is the tests' observable when the flag is set. */
static void yon_rt__report_drops(void) {
    if (!getenv("YON_DEBUG_DROPS")) return;
    unsigned long long n = (unsigned long long)yon_xheap_drops();
    fprintf(stderr, "[YON-RT] xheap_drops=%llu\n", n);
}

/* ── The world instance ───────────────────────────────────────────────
 * Every name a process publishes in the kernel's shared namespaces (the shm
 * heap of a Space, a stream, a Space's RPC mailbox) is scoped by the INSTANCE
 * of the world it belongs to, so two runs of the same program, or two
 * programs that both name a Space `Echo` or a channel 2, never meet. The
 * instance is chosen once, by the process that starts the world: it takes its
 * own pid, and exports it as YON_WORLD, so every Space it launches (a fork, a
 * spawn replica, an exec'd server) inherits the same instance. Processes
 * started apart join one world by setting YON_WORLD to the same value.
 *
 * In a name the instance is a fixed-width tag of YON_WORLD_TAG_LEN base-36
 * characters ("/y<tag><kind>_<name>"): macOS caps shm names at 31 characters
 * (PSHMNAMLEN, slash included), and a fixed width keeps the encoding
 * unambiguous. A pid fits (36^4 > PID_MAX); a longer YON_WORLD is hashed. */
#define YON_WORLD_TAG_LEN 4
static char g_world_tag[YON_WORLD_TAG_LEN + 1];

static void yon_rt_base36(uint32_t v, char *out) {
    static const char digits[] = "0123456789abcdefghijklmnopqrstuvwxyz";
    for (int i = YON_WORLD_TAG_LEN - 1; i >= 0; i--) { out[i] = digits[v % 36u]; v /= 36u; }
    out[YON_WORLD_TAG_LEN] = '\0';
}

/* ── The world is a region of names (Turbak ch. 18, letregion) ────────────
 * Everything a world publishes in the kernel dies with the world, also when it
 * dies badly (Scott ch. 9: release on the error path too). Three pieces:
 *   - every process of the world that CREATES a kernel object appends its name
 *     to the world's registry, a file named after the tag in $TMPDIR;
 *   - the first creator also starts the world's reaper: a process of its own
 *     session that waits for the launcher (the process that chose the tag) to
 *     end, normally or by SIGKILL alike, and then removes every recorded name
 *     and the registry. One mechanism for every way a world ends: the region
 *     is released when its owner is gone.
 * A world named from outside (YON_WORLD set, no YON_WORLD_LAUNCHER) has no
 * launcher among its processes: whoever named it owns its cleanup. In every
 * world a stream's consumer removes the stream's name when it reaches the end
 * of the stream or gives up on it. */
static pid_t g_world_launcher = 0;        /* 0 = this world has no launcher */
static char  g_world_registry[512];       /* "" = nothing to record */

static void yon_rt_world_sweep(void) {
    if (!g_world_registry[0]) return;
    int fd = open(g_world_registry, O_RDONLY);
    if (fd >= 0) {
        char buf[4096], line[256];
        size_t len = 0;
        ssize_t n;
        while ((n = read(fd, buf, sizeof(buf))) > 0) {
            for (ssize_t i = 0; i < n; i++) {
                if (buf[i] == '\n') {
                    line[len] = '\0';
                    if (len > 0) shm_unlink(line);
                    len = 0;
                } else if (len + 1 < sizeof(line)) {
                    line[len++] = buf[i];
                }
            }
        }
        close(fd);
    }
    unlink(g_world_registry);
}

/* Block until the launcher is gone. Only syscalls: this runs in a forked child
 * of a possibly multi-threaded process. */
static void yon_rt_world_wait_launcher(void) {
#ifdef __APPLE__
    int kq = kqueue();
    if (kq >= 0) {
        struct kevent ev;
        EV_SET(&ev, g_world_launcher, EVFILT_PROC, EV_ADD | EV_ONESHOT, NOTE_EXIT, 0, NULL);
        if (kevent(kq, &ev, 1, NULL, 0, NULL) == 0) {
            struct kevent out;
            while (kevent(kq, NULL, 0, &out, 1, NULL) < 0 && errno == EINTR) {}
        }
        close(kq);           /* registration fails with ESRCH: already gone */
        return;
    }
#endif
    while (kill(g_world_launcher, 0) == 0 || errno == EPERM) usleep(20000);
}

static void yon_rt_world_start_reaper(void) {
    pid_t mid = fork();
    if (mid < 0) return;
    if (mid > 0) { waitpid(mid, NULL, 0); return; }
    /* double fork: the reaper is nobody's child, so it leaves no zombie, and it
     * lives in a session of its own, so killing the world's process group
     * (or the launcher's terminal going away) does not take it along */
    if (fork() != 0) _exit(0);
    setsid();
    int dn = open("/dev/null", O_RDWR);
    if (dn >= 0) { dup2(dn, 0); dup2(dn, 1); dup2(dn, 2); }
    /* hold nothing of the world open: no pipe of whoever started it, no shm */
    for (int fd = 3; fd < 1024; fd++) close(fd);
    yon_rt_world_wait_launcher();
    yon_rt_world_sweep();
    _exit(0);
}

/* Record a kernel object this process just created. */
static void yon_rt_world_register(const char *kname) {
    if (!g_world_registry[0]) return;
    int fd = open(g_world_registry, O_WRONLY | O_APPEND | O_CREAT | O_EXCL, 0600);
    if (fd >= 0) {
        yon_rt_world_start_reaper();      /* the registry is new: one reaper */
    } else {
        fd = open(g_world_registry, O_WRONLY | O_APPEND | O_CREAT, 0600);
        if (fd < 0) return;
    }
    char line[256];
    int n = snprintf(line, sizeof(line), "%s\n", kname);
    if (n > 0 && (size_t)n < sizeof(line)) (void)!write(fd, line, (size_t)n);
    close(fd);
}

const char *yon_rt_world_tag(void) {
    if (g_world_tag[0]) return g_world_tag;
    const char *w = getenv("YON_WORLD");
    if (!w || !w[0]) {
        /* this process starts the world: a fresh random instance per run, so a
         * crashed run's names are never mistaken for the next one's */
        uint32_t r = (uint32_t)getpid();
        if (getentropy(&r, sizeof(r)) != 0) r ^= (uint32_t)time(NULL);
        char own[YON_WORLD_TAG_LEN + 1], pid[16];
        yon_rt_base36(r % (36u * 36u * 36u * 36u), own);
        snprintf(pid, sizeof(pid), "%d", (int)getpid());
        setenv("YON_WORLD", own, 1);            /* inherited by every Space we launch */
        setenv("YON_WORLD_LAUNCHER", pid, 1);
        w = getenv("YON_WORLD");
    }
    uint32_t h = 2166136261u;          /* FNV-1a, folded into the tag width */
    for (const char *p = w; *p; p++) { h ^= (uint32_t)(unsigned char)*p; h *= 16777619u; }
    size_t n = strlen(w);
    int plain = n == YON_WORLD_TAG_LEN;
    for (size_t i = 0; plain && i < n; i++)
        plain = (w[i] >= '0' && w[i] <= '9') || (w[i] >= 'a' && w[i] <= 'z');
    if (plain) memcpy(g_world_tag, w, YON_WORLD_TAG_LEN + 1);
    else yon_rt_base36(h % (36u * 36u * 36u * 36u), g_world_tag);
    const char *l = getenv("YON_WORLD_LAUNCHER");
    if (l && l[0]) {
        g_world_launcher = (pid_t)atoi(l);
        const char *dir = getenv("TMPDIR");
        if (!dir || !dir[0]) dir = "/tmp";
        size_t dl = strlen(dir);
        snprintf(g_world_registry, sizeof(g_world_registry), "%s%syon-world-%s",
                 dir, (dl > 0 && dir[dl - 1] == '/') ? "" : "/", g_world_tag);
    }
    return g_world_tag;
}

/* The kernel name of a published object of this world: kind 'p' = the shm
 * heap of a Space, 's' = a stream or a Space's RPC mailbox, 'r' = the private
 * reply channel of an RPC session. */
void yon_rt_ipc_name(char *out, size_t outsz, char kind, const char *name) {
    snprintf(out, outsz, "/y%s%c_%s", yon_rt_world_tag(), kind, name);
}

void yon_rt_init(void) {
    if (g_initialized) return;
    /* Detect backend via env var. */
    const char *be = getenv("YON_BACKEND");
    if (be) {
        if (strcmp(be, "shm") == 0)       g_backend = YON_BACKEND_L2_SHM;
        else                              g_backend = YON_BACKEND_L2_SEPARATE;
    }
    g_yon_heap = yon_xheap_create();
    if (!g_yon_heap) {
        yon_rt_refuse_with(YON_REFUSAL_HeapNotMade, 0, 0, 0);
    }
    /* heap_id 0 = __Default, always present. */
    snprintf(g_spaces[0].name, sizeof(g_spaces[0].name), "%s", "__Default");
    g_spaces[0].occupancy = 0;
    g_spaces[0].fold_name[0] = '\0';
    g_spaces[0].accumulator = YON_SECTION_INVALID;
    g_spaces[0].deathwatch_pending = -1;   /* the entry/default heap is never death-watched */
    /* L2_SEPARATE/SHM: heap_id 0 has its own heap. */
    if (g_backend == YON_BACKEND_L2_SEPARATE) {
        g_spaces[0].heap = yon_xheap_create();
    } else if (g_backend == YON_BACKEND_L2_SHM) {
        char shm_name[64];
        yon_rt_ipc_name(shm_name, sizeof(shm_name), 'p', "__Default");
        g_spaces[0].heap = yon_xheap_create_with_backing(
            YON_HEAP_BACKING_SHM, shm_name, 1);
        if (g_spaces[0].heap) yon_rt_world_register(shm_name);
        if (!g_spaces[0].heap) {
            fprintf(stderr,
                    "[YON-RT L2_SHM] failed shm for __Default, fallback PRIVATE\n");
            g_spaces[0].heap = yon_xheap_create();
        }
    } else {
        g_spaces[0].heap = NULL;
    }
    g_spaces[0].ds = g_yon_heap;
    space_heap_regions(0);
    g_n_spaces = 1;
    g_initialized = 1;

    /* Expose the authoritative drop counter to the running binary: at exit, if
     * any Space was dropped, print yon_xheap_drops(). This is what the drop
     * gate reads (== the number of reclaims performed). Gated on > 0 so programs
     * with no drop leave their output untouched. */
    atexit(yon_rt__report_drops);

    {
        const char *bname =
            g_backend == YON_BACKEND_L2_SEPARATE ? "L2_SEPARATE" : "L2_SHM";
        fprintf(stderr, "[YON-RT L2] backend: %s\n", bname);
    }
}

static void ensure_init(void) {
    if (!g_initialized) yon_rt_init();
}

uint32_t yon_rt_register_space(const char *name) {
    ensure_init();
    if (!name) return YON_HEAP_ID_INVALID;
    /* Idempotent: if already registered, return the existing heap_id. */
    for (uint32_t i = 0; i < g_n_spaces; i++) {
        if (strcmp(g_spaces[i].name, name) == 0) return i;
    }
    if (g_n_spaces >= YON_MAX_SPACES) {
        fprintf(stderr, "[YON-RT] register_space: YON_MAX_SPACES exceeded\n");
        return YON_HEAP_ID_INVALID;
    }
    uint32_t id = g_n_spaces++;
    snprintf(g_spaces[id].name, sizeof(g_spaces[id].name), "%s", name);
    g_spaces[id].occupancy = 0;
    g_spaces[id].fold_name[0] = '\0';
    g_spaces[id].accumulator = YON_SECTION_INVALID;
    g_spaces[id].deathwatch_pending = -1;  /* unwatched until expect_inputs arms it */
    /* Each space has its own physical heap under SEPARATE/SHM. When it stays
     * NULL, heap_for returns g_yon_heap. */
    if (g_backend == YON_BACKEND_L2_SEPARATE) {
        g_spaces[id].heap = yon_xheap_create();
    } else if (g_backend == YON_BACKEND_L2_SHM) {
        /* The shm name is derived from the space name, in this world
         * instance (yon_rt_ipc_name). Idempotent: the first process of the
         * world creates it, the others attach. */
        char shm_name[256];
        yon_rt_ipc_name(shm_name, sizeof(shm_name), 'p', name);
        g_spaces[id].heap = yon_xheap_create_with_backing(
            YON_HEAP_BACKING_SHM, shm_name, 1);
        if (g_spaces[id].heap) yon_rt_world_register(shm_name);
        if (!g_spaces[id].heap) {
            fprintf(stderr,
                    "[YON-RT L2_SHM] failed to create/attach shm for space '%s'\n",
                    name);
            /* Safe fallback: heap NULL, heap_for will return g_yon_heap. */
        } else {
            fprintf(stderr,
                    "[YON-RT L2_SHM] space '%s' bound to shm '%s'\n",
                    name, shm_name);
        }
    } else {
        g_spaces[id].heap = NULL;
    }
    space_heap_regions(id);
    return id;
}

/* Register a space with a declared semilattice fold. fold_name is a string in
 * the whitelist (sum_f64/max_f64/min_f64/sum_i64/max_i64/min_i64/sum_vec_f64/
 * max_vec_f64/or_bitset). Validation is on the compiler side (already done by
 * the parser via validate_fold_name); here we only register. */
uint32_t yon_rt_register_space_with_fold(const char *name, const char *fold_name) {
    uint32_t id = yon_rt_register_space(name);
    if (id == YON_HEAP_ID_INVALID) return id;
    if (fold_name) {
        snprintf(g_spaces[id].fold_name, sizeof(g_spaces[id].fold_name), "%s", fold_name);
        fprintf(stderr,
                "[YON-RT] space '%s' (heap=%u) with fold '%s'\n",
                name, id, fold_name);
    }
    return id;
}

uint32_t yon_rt_lookup_space(const char *name) {
    ensure_init();
    if (!name) return YON_HEAP_ID_INVALID;
    for (uint32_t i = 0; i < g_n_spaces; i++) {
        if (strcmp(g_spaces[i].name, name) == 0) return i;
    }
    return YON_HEAP_ID_INVALID;
}

uint32_t yon_rt_space_count(void) {
    ensure_init();
    return g_n_spaces;
}

/* Live arena bytes summed over the named per-Space heaps (heap 0 = __Default is
 * excluded). The real footprint the drop/reclaim frees. */
/* The value bytes a Space holds: its sections, its FNV chain, its Leech
 * nodes. */
static uint64_t space_bytes(uint32_t i) {
    uint64_t t = yon_leech_bytes(i);
    if (g_spaces[i].heap) t += g_spaces[i].heap->arena_used;
    if (g_spaces[i].ds && g_spaces[i].ds != g_spaces[i].heap)
        t += yon_xheap_chain_bytes(g_spaces[i].ds);
    return t;
}

/* Live value bytes summed over the named Spaces (heap 0 = __Default is
 * excluded): the real footprint a drop or a region's end frees. */
uint64_t yon_rt_live_bytes(void) {
    uint64_t t = 0;
    for (uint32_t i = 1; i < g_n_spaces; i++) t += space_bytes(i);
    return t;
}

/* The resident memory of the process, in bytes (0 where it cannot be read). */
static uint64_t process_rss(void) {
#ifdef __APPLE__
    struct mach_task_basic_info info;
    mach_msg_type_number_t n = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &n) == KERN_SUCCESS)
        return (uint64_t)info.resident_size;
    return 0;
#else
    FILE *f = fopen("/proc/self/statm", "r");
    unsigned long pages = 0, res = 0;
    if (f) { if (fscanf(f, "%lu %lu", &pages, &res) != 2) res = 0; fclose(f); }
    return (uint64_t)res * (uint64_t)sysconf(_SC_PAGESIZE);
#endif
}

/* Heap trace for the memory visualizer and the reclaim probes: at each drop,
 * each region's end and each crossing, every Space's value bytes (both heaps),
 * the named Spaces' total and the resident memory of the process. Gated behind
 * YON_DEBUG_HEAP so it costs nothing in a normal run. seq is a monotonic tick
 * counter. */
static uint64_t g_heap_seq = 0;
static void yon_rt__heap_tick(const char *ev) {
    static int on = -1;                    /* cache: getenv once, not per allocation */
    if (on < 0) on = getenv("YON_DEBUG_HEAP") ? 1 : 0;
    if (!on) return;
    fprintf(stderr, "[HEAP] seq=%llu ev=%s", (unsigned long long)g_heap_seq++, ev);
    for (uint32_t i = 0; i < g_n_spaces; i++)
        fprintf(stderr, " %s=%llu", g_spaces[i].name, (unsigned long long)space_bytes(i));
    fprintf(stderr, " total=%llu rss=%llu\n", (unsigned long long)yon_rt_live_bytes(),
            (unsigned long long)process_rss());
}

/* The end of a Space's region: both its heaps made empty and their pages
 * given back (sections, FNV chain, Leech store). Every value that left the
 * Space was copied out, so no name into it survives. */
static void space_release(uint32_t id, const char *why) {
    if (id == 0 || id >= g_n_spaces) return;
    if (g_spaces[id].heap) yon_xheap_reset(g_spaces[id].heap);
    if (g_spaces[id].ds && g_spaces[id].ds != g_spaces[id].heap)
        yon_xheap_reset_chain(g_spaces[id].ds);
    yon_leech_reset(id);
    char ev[300];
    snprintf(ev, sizeof ev, "%s:%s", why, g_spaces[id].name);
    yon_rt__heap_tick(ev);
}

/* The runtime bridge for `drop X`: reclaim the Space's heap. heap_id arrives as
 * an f64 (the universal IR type; the emitter passes yon_rt_lookup_space's result
 * coerced to f64). The compiler emits this call only where check_drops has proven
 * the Space dead downstream, so it executes a decision already made and carries
 * no policy of its own: no refcount, no poll, no heuristic, just yon_xheap_drop
 * at a statically fixed point. The per-Space heap is read directly from the
 * registry (NOT via yon_rt_heap_for, whose out-of-range fallback is the shared
 * global heap: that must never be dropped). A safe no-op for an out-of-range id
 * or a Space with no private heap (L1_SHARED). Returns heap_id as an inert f64
 * (the drop statement's value). */
double yon_rt_drop_space(double heap_id) {
    ensure_init();
    uint32_t id = (uint32_t)heap_id;
    if (id == YON_HEAP_ID_INVALID || id >= g_n_spaces) return heap_id;
    space_release(id, "drop");
    return heap_id;
}

/* ============================================================== */
/* Space death-watch: automatic REGION reap when the static input   */
/* arcs all close (1.2). This is NOT a garbage collector.           */
/* ============================================================== */
/* It counts a STATIC, compiler-provided, FINITE set of NAMED incoming
 * communication arcs (the inter-Space graph's in-degree, wire + import) at
 * whole-SPACE granularity. When the last named input arc closes, the WHOLE Space
 * heap is reclaimed via the same yon_xheap_drop primitive that `drop X` uses.
 * There is NO per-object refcount, NO write barrier, NO heap tracing, NO
 * reachability scan and NO cycle concern: the counter tracks a small named set of
 * ARCS, not object references, and the reap is a deterministic REGION operation
 * (fired exactly at the last arc's EOF) — like an OS reaping a process whose
 * input pipes have all reached EOF. */

/* Arm the death-watch with the compiler's static in-degree. Only a positive
 * count arms it; n <= 0 leaves the Space unwatched (-1), so an isolated / pure
 * producer Space is reclaimed at process exit by the OS, never here. Safe for an
 * out-of-range id. Idempotent: re-arming with the same static count is a no-op
 * change. */
void yon_rt_space_expect_inputs(uint32_t id, int32_t n) {
    ensure_init();
    if (id >= g_n_spaces) return;
    if (n > 0) g_spaces[id].deathwatch_pending = n;
}

/* Signal that ONE named incoming arc of Space `id` has closed (clean EOF). If
 * the Space is watched (pending > 0) decrement it; when the LAST arc closes
 * (pending reaches 0) REAP the whole Space heap and disarm (pending = -1) so the
 * reap fires exactly once. A safe no-op for an out-of-range id, an unwatched
 * Space (-1) or an already-reaped Space — hence idempotent under over-signalling.
 * The heap is read directly from the registry (never via yon_rt_heap_for, whose
 * out-of-range fallback is the shared global heap, which must never be dropped). */
void yon_rt_space_input_closed(uint32_t id) {
    ensure_init();
    if (id >= g_n_spaces) return;
    int32_t p = g_spaces[id].deathwatch_pending;
    if (p <= 0) return;                        /* unwatched (-1) or already reaped */
    p -= 1;
    g_spaces[id].deathwatch_pending = p;
    if (p == 0) {
        space_release(id, "deathwatch");       /* region reap: both heaps */
        g_spaces[id].deathwatch_pending = -1;  /* disarm: reaped once, idempotent after */
    }
}

/* ============================================================== */
/* Payload storage (no separate header)                             */
/* ============================================================== */

/* The heap stores payloads directly in its internal arena, with no
 * per-payload length or heap_id header; yon_xheap_slot_t has payload_offset
 * and payload_size. */

/* Content-addressing now happens inside yon_xheap_put, which looks up the
 * content_index and returns the existing slot_index (dedup) or allocates a new
 * one.
 *
 * No more compute_xcoord/prefix heap_id: dedup is per-heap (each space has its
 * own yon_xheap_t under L2_SEPARATE/SHM; in L1_SHARED all spaces share the
 * singleton heap, so dedup is global — acceptable since it is pure
 * content-addressing). */

/* ============================================================== */
/* Place instance management                                       */
/* ============================================================== */

yon_section_t yon_rt_section(uint32_t heap_id,
                          const void *payload_bytes, uint32_t n_bytes) {
    ensure_init();
    if (heap_id >= g_n_spaces) {
        fprintf(stderr,
                "[YON-RT] yon_rt_section: heap_id=%u not registered (n_spaces=%u)\n",
                heap_id, g_n_spaces);
        return YON_SECTION_INVALID;
    }

    /* put into the heap returns slot_index. Natural dedup via the internal
     * content_index.
     *
     * In L2_SEPARATE/SHM each heap_id has its own yon_xheap_t (and thus its own
     * content_index and slot space) — physical partition. The payload is stored
     * raw, with no heap_id prefix. */
    yon_xheap_t *h = heap_for(heap_id);
    uint32_t slot_idx = yon_xheap_put(h, payload_bytes, n_bytes, YON_TAG_USER1);

    if (slot_idx == YON_HEAP_SLOT_INVALID) {
        fprintf(stderr, "[YON-RT] yon_rt_section: put failed (heap=%u n=%u)\n",
                heap_id, n_bytes);
        return YON_SECTION_INVALID;
    }
    g_spaces[heap_id].occupancy++;
    yon_rt__heap_tick("new");
    yon_section_t result = yon_section_pack(heap_id, slot_idx);
    return result;
}

/* Safe f64 -> uint32 at the untrusted boundary of the surface: NaN, Inf and
 * out-of-range doubles (a user computation like 5/0 gives Inf) cast to
 * uint32_t are undefined behaviour in C. Clamp to 0 (an invalid handle or
 * out-of-bounds index, which the lookups downstream reject) instead. */
static inline uint32_t yon_u32(double d) {
    if (d != d) return 0u;                          /* NaN */
    if (d < 0.0 || d >= 4294967296.0) return 0u;    /* Inf / out of [0, 2^32) */
    return (uint32_t)d;
}

int yon_rt_field_load(yon_section_t sec, uint32_t offset,
                      uint32_t size, void *out) {
    ensure_init();
    uint32_t heap_id = yon_section_heap(sec);
    uint32_t slot_idx = yon_section_slot(sec);
    yon_xheap_t *h = heap_for(heap_id);
    const yon_xheap_slot_t *slot = yon_xheap_get(h, slot_idx);
    if (!slot || slot->payload_offset == 0) {
        memset(out, 0, size);
        return -1;
    }
    if ((uint64_t)offset + (uint64_t)size > slot->payload_size) {  /* 64-bit: no uint32 wrap */
        memset(out, 0, size);
        fprintf(stderr,
                "[YON-RT] field_load OOB: offset=%u size=%u payload_size=%u\n",
                offset, size, slot->payload_size);
        return -1;
    }
    const uint8_t *payload = (const uint8_t *)yon_xheap_slot_payload(h, slot);
    if (!payload) {
        memset(out, 0, size);
        return -1;
    }
    /* Every place instance begins with its 8-byte type root (the identity
       head: "carrier forgets, root remembers", literally). Field offsets are
       FIELD-region offsets; the reader skips the head. Disjointness of the
       coproduct is thus a theorem of the content address — same fields,
       different place => different bytes => different slots — guaranteed
       MODULO a 64-bit collision of two roots (FNV-1a birthday on 2^64:
       astronomically unlikely, not impossible; if it ever bites, it is
       written down HERE). */
    uint32_t prefix_skip = YON_ROOT_HEAD_BYTES;
    if ((uint64_t)offset + (uint64_t)size + (uint64_t)prefix_skip > slot->payload_size) {  /* 64-bit: no wrap */
        memset(out, 0, size);
        fprintf(stderr,
                "[YON-RT] field_load OOB (with prefix): offset=%u size=%u payload_size=%u prefix=%u\n",
                offset, size, slot->payload_size, prefix_skip);
        return -1;
    }
    memcpy(out, payload + prefix_skip + offset, size);
    return 0;
}

/* A field read by compiled code. The layout is one function (the emitter
 * writes the offsets, the lowering reads them), so a read that fails is a
 * broken section handle: it stops the program, it never yields a zeroed
 * value or the section 0. */
int yon_rt_field_load_or_stop(yon_section_t sec, uint32_t offset,
                              uint32_t size, void *out) {
    if (yon_rt_field_load(sec, offset, size, out) != 0) {
        yon_rt_refuse_with(YON_REFUSAL_FieldNotRead, (int64_t)sec, offset, size);
    }
    return 0;
}

/* ============================================================== */
/* Flatten: a place's content as position-independent bytes        */
/* ============================================================== */

/* The outbound half of the wormhole. Copy the section's raw payload (stored
 * with no heap_id prefix) into out_buf and return the byte count, or -1
 * on error / if cap is too small. The bytes are pure content, valid in any
 * heap: rebuild with yon_rt_section(consumer_heap, buf, n) in the consumer's own
 * heap. Scalar fields live inline in the payload, so for an all-scalar place
 * this is the whole story. Handle-valued fields (text, list) hold a foreign
 * handle inline and are NOT followed here; inlining them recursively is the
 * next seal (variable-length frames). */
int32_t yon_rt_flatten(yon_section_t sec, void *out_buf, uint32_t cap) {
    ensure_init();
    uint32_t heap_id = yon_section_heap(sec);
    uint32_t slot_idx = yon_section_slot(sec);
    yon_xheap_t *h = heap_for(heap_id);
    const yon_xheap_slot_t *slot = yon_xheap_get(h, slot_idx);
    if (!slot || slot->payload_offset == 0) return -1;
    const uint8_t *payload = (const uint8_t *)yon_xheap_slot_payload(h, slot);
    if (!payload) return -1;
    uint32_t prefix_skip = 0;
    if (prefix_skip > slot->payload_size) return -1;
    uint32_t raw_size = slot->payload_size - prefix_skip;
    if (raw_size > cap) return -1;
    memcpy(out_buf, payload + prefix_skip, raw_size);
    return (int32_t)raw_size;
}



/* ============================================================== */
/* FREE_MERGE non-triviale via fold (CRDT-style)                   */
/* ============================================================== */

/* Canonical folds on f64. All commutative + associative.
 * `sum` is not idempotent — but for CRDT counter-style it is fine if the
 * operations represent increments. For an idempotent LWW-Register, use `max`
 * on the timestamp. */

void yon_fold_sum_f64(void *acc, const void *new_val, uint32_t size) {
    if (size != sizeof(double)) return;
    double *a = (double *)acc;
    const double *v = (const double *)new_val;
    *a += *v;
}

void yon_fold_max_f64(void *acc, const void *new_val, uint32_t size) {
    if (size != sizeof(double)) return;
    double *a = (double *)acc;
    const double *v = (const double *)new_val;
    if (*v > *a) *a = *v;
}

void yon_fold_min_f64(void *acc, const void *new_val, uint32_t size) {
    if (size != sizeof(double)) return;
    double *a = (double *)acc;
    const double *v = (const double *)new_val;
    if (*v < *a) *a = *v;
}

/* === Fold int64 === */
void yon_fold_sum_i64(void *acc, const void *new_val, uint32_t size) {
    if (size != sizeof(int64_t)) return;
    int64_t *a = (int64_t *)acc;
    const int64_t *v = (const int64_t *)new_val;
    *a += *v;
}

void yon_fold_max_i64(void *acc, const void *new_val, uint32_t size) {
    if (size != sizeof(int64_t)) return;
    int64_t *a = (int64_t *)acc;
    const int64_t *v = (const int64_t *)new_val;
    if (*v > *a) *a = *v;
}

void yon_fold_min_i64(void *acc, const void *new_val, uint32_t size) {
    if (size != sizeof(int64_t)) return;
    int64_t *a = (int64_t *)acc;
    const int64_t *v = (const int64_t *)new_val;
    if (*v < *a) *a = *v;
}

/* === Fold element-wise vector f64 === */
void yon_fold_sum_vec_f64(void *acc, const void *new_val, uint32_t size) {
    if (size % sizeof(double) != 0) return;
    uint32_t n = size / sizeof(double);
    double *a = (double *)acc;
    const double *v = (const double *)new_val;
    for (uint32_t i = 0; i < n; i++) a[i] += v[i];
}

void yon_fold_max_vec_f64(void *acc, const void *new_val, uint32_t size) {
    if (size % sizeof(double) != 0) return;
    uint32_t n = size / sizeof(double);
    double *a = (double *)acc;
    const double *v = (const double *)new_val;
    for (uint32_t i = 0; i < n; i++) {
        if (v[i] > a[i]) a[i] = v[i];
    }
}

/* === OR-set bitset CRDT === */
void yon_fold_or_bitset(void *acc, const void *new_val, uint32_t size) {
    uint8_t *a = (uint8_t *)acc;
    const uint8_t *v = (const uint8_t *)new_val;
    /* Bulk via u64 when aligned */
    uint32_t n_u64 = size / sizeof(uint64_t);
    uint64_t *a64 = (uint64_t *)acc;
    const uint64_t *v64 = (const uint64_t *)new_val;
    for (uint32_t i = 0; i < n_u64; i++) a64[i] |= v64[i];
    /* Tail byte-by-byte */
    for (uint32_t i = n_u64 * sizeof(uint64_t); i < size; i++) a[i] |= v[i];
}

yon_section_t yon_rt_fold(uint32_t heap_id,
                          yon_section_t prev,
                          const void *initial,
                          uint32_t n_bytes,
                          yon_fold_fn fold) {
    ensure_init();
    if (heap_id >= g_n_spaces) {
        fprintf(stderr, "[YON-RT #86] fold: heap_id=%u not registered\n", heap_id);
        return YON_SECTION_INVALID;
    }
    if (!initial || n_bytes == 0 || !fold) return YON_SECTION_INVALID;

    /* Base case: prev INVALID -> allocate the initial slot (semilattice
     * bottom). Equivalent to yon_rt_section, reuses the same pipeline. */
    if (prev == YON_SECTION_INVALID) {
        yon_section_t result = yon_rt_section(heap_id, initial, n_bytes);
        if (result != YON_SECTION_INVALID) {
            fprintf(stderr,
                    "[YON-RT #86] fold init: heap=%u slot=%u (semilattice bottom)\n",
                    heap_id, yon_section_slot(result));
        }
        return result;
    }

    /* Inductive case: read the payload, apply the fold in place. */
    uint32_t prev_heap = yon_section_heap(prev);
    uint32_t prev_slot = yon_section_slot(prev);
    if (prev_heap != heap_id) {
        fprintf(stderr,
                "[YON-RT #86] fold: prev section heap=%u != heap_id=%u\n",
                prev_heap, heap_id);
        return YON_SECTION_INVALID;
    }

    yon_xheap_t *h = heap_for(heap_id);
    const yon_xheap_slot_t *slot = yon_xheap_get(h, prev_slot);
    if (!slot || slot->payload_offset == 0) {
        fprintf(stderr,
                "[YON-RT #86] fold: prev slot=%u invalid in heap=%u\n",
                prev_slot, heap_id);
        return YON_SECTION_INVALID;
    }

    uint32_t prefix_skip = 0;
    uint32_t raw_size = slot->payload_size - prefix_skip;
    if (raw_size != n_bytes) {
        fprintf(stderr,
                "[YON-RT #86] fold: size mismatch (slot raw=%u, given=%u)\n",
                raw_size, n_bytes);
        return YON_SECTION_INVALID;
    }

    /* In-place mutation under the heap lock. On a shm-backed heap the lock
     * is a cross-process flock LOCK_EX, so concurrent folds do not overlap in
     * load->op->store; commutativity of the fold gives eventual convergence,
     * the lock gives atomicity of each individual apply. On a private heap
     * (YON_BACKEND=separate) yon_xheap_lock is a no-op. */
    if (yon_xheap_lock(h) != 0) {
        fprintf(stderr, "[YON-RT #86] fold: lock acquisition failed\n");
        return YON_SECTION_INVALID;
    }
    void *payload_writable = (void *)(h->arena + slot->payload_offset + prefix_skip);
    fold(payload_writable, initial, n_bytes);
    yon_xheap_unlock(h);

    fprintf(stderr,
            "[YON-RT #86] fold applied: heap=%u slot=%u size=%u (atomic in-place)\n",
            heap_id, prev_slot, n_bytes);

    /* Section unchanged (same slot_index). */
    return prev;
}

yon_section_t yon_rt_fold_named(uint32_t heap_id,
                                 yon_section_t prev,
                                 const void *initial,
                                 uint32_t n_bytes,
                                 const char *fold_name) {
    yon_fold_fn fn = NULL;
    if (!fold_name) {
        fprintf(stderr, "[YON-RT #86] fold_named: NULL fold_name\n");
        return YON_SECTION_INVALID;
    }
    if (strcmp(fold_name, "sum_f64") == 0)         fn = yon_fold_sum_f64;
    else if (strcmp(fold_name, "max_f64") == 0)    fn = yon_fold_max_f64;
    else if (strcmp(fold_name, "min_f64") == 0)    fn = yon_fold_min_f64;
    else if (strcmp(fold_name, "sum_i64") == 0)    fn = yon_fold_sum_i64;
    else if (strcmp(fold_name, "max_i64") == 0)    fn = yon_fold_max_i64;
    else if (strcmp(fold_name, "min_i64") == 0)    fn = yon_fold_min_i64;
    else if (strcmp(fold_name, "sum_vec_f64") == 0) fn = yon_fold_sum_vec_f64;
    else if (strcmp(fold_name, "max_vec_f64") == 0) fn = yon_fold_max_vec_f64;
    else if (strcmp(fold_name, "or_bitset") == 0)   fn = yon_fold_or_bitset;
    else {
        fprintf(stderr, "[YON-RT #86] fold_named: unknown fold '%s'\n", fold_name);
        return YON_SECTION_INVALID;
    }
    /* If prev = INVALID (the caller passes bottom) but the space already has an
     * active accumulator, use it as prev to accumulate instead of creating a
     * new slot.
     *
     * The accumulator is process-local (g_spaces[id].accumulator). Under
     * L2_SEPARATE (default) each process holds a private COW copy, so spawn
     * replicas fold into their OWN accumulator — nothing is shared across
     * processes. Only under L2_SHM does the slot=0 convention below back the
     * accumulator with shared memory, making it visible cross-process.
     * Strategy: the first occupied slot of the xheap (slot=0) is the
     * convention "accumulator of the space-with-fold" in the L2 backend.
     *
     * Limitation: the slot=0=accumulator inference is active only in the
     * L2_SHM/L2_SEPARATE backend, where the per-space physical separation
     * guarantees that slot=0 is actually the accumulator. In L1_SHARED the
     * singleton heap may have slot=0 occupied by a non-fold payload, so it is
     * disabled. */
    if (prev == YON_SECTION_INVALID && heap_id < g_n_spaces
        && g_spaces[heap_id].fold_name[0] != '\0') {
        /* Process-local accumulator first */
        if (g_spaces[heap_id].accumulator != YON_SECTION_INVALID) {
            prev = g_spaces[heap_id].accumulator;
            fprintf(stderr,
                    "[YON-RT S4] fold_named: using process-local accumulator prev=(heap=%u, slot=%u)\n",
                    yon_section_heap(prev), yon_section_slot(prev));
        } else {
            /* Cross-process L2: look for an occupied slot=0 (convention) */
            yon_xheap_t *h = heap_for(heap_id);
            if (h && yon_xheap_is_occupied(h, 0)) {
                prev = (yon_section_t)((uint64_t)heap_id << 32) | 0;
                fprintf(stderr,
                        "[YON-RT S4 multi-proc] fold_named: using SHM slot=0 accumulator (heap=%u)\n",
                        heap_id);
            }
        }
    }
    yon_section_t result = yon_rt_fold(heap_id, prev, initial, n_bytes, fn);
    /* Update the space's accumulator to the new result. */
    if (result != YON_SECTION_INVALID && heap_id < g_n_spaces) {
        g_spaces[heap_id].accumulator = result;
    }
    return result;
}

/* ============================================================== */
/* Stop-the-world checkpoint                                      */
/* ============================================================== */

int yon_rt_checkpoint_begin(yon_rt_checkpoint_t *out) {
    ensure_init();
    if (!out) return -1;
    if (g_n_spaces == 0) {
        fprintf(stderr, "[YON-RT #88] checkpoint: no spaces registered\n");
        return -1;
    }
    if (g_n_spaces > YON_MAX_CHECKPOINT_HEAPS) {
        fprintf(stderr, "[YON-RT #88] checkpoint: too many spaces (%u > %u)\n",
                g_n_spaces, YON_MAX_CHECKPOINT_HEAPS);
        return -1;
    }

    memset(out, 0, sizeof(*out));
    out->n_heaps = g_n_spaces;

    /* Lock in ascending order to avoid deadlock with other cross-space ops
     * (TWO_PHASE uses the same order). */
    for (uint32_t i = 0; i < g_n_spaces; i++) {
        yon_xheap_t *h = heap_for(i);
        if (!h) continue;
        if (yon_xheap_lock(h) != 0) {
            fprintf(stderr,
                    "[YON-RT #88] checkpoint: lock failed on heap=%u\n", i);
            /* Rollback: unlock the ones already taken */
            for (uint32_t j = 0; j < i; j++) {
                yon_xheap_t *hj = heap_for(j);
                if (hj) yon_xheap_unlock(hj);
            }
            return -1;
        }
        out->heap_ids[i] = i;
        out->occupancy[i] = (uint32_t)yon_xheap_occupancy(h);
        out->arena_used[i] = h->arena_used;
        out->magic[i] = h->magic;
        out->version[i] = h->version;
    }

    fprintf(stderr,
            "[YON-RT #88] checkpoint begin: %u heaps frozen (stop-the-world)\n",
            out->n_heaps);
    return 0;
}

int yon_rt_checkpoint_check(const yon_rt_checkpoint_t *snap,
                             uint32_t *out_n_violations,
                             uint32_t *out_first_violator) {
    if (!snap) return -1;
    uint32_t n_violations = 0;
    uint32_t first_violator = (uint32_t)-1;

    for (uint32_t i = 0; i < snap->n_heaps; i++) {
        int violation = 0;
        if (snap->magic[i] != YON_HEAP_MAGIC) {
            fprintf(stderr,
                    "[YON-RT #88] coherence violation: heap=%u magic=0x%x != 0x%x\n",
                    snap->heap_ids[i], snap->magic[i], YON_HEAP_MAGIC);
            violation = 1;
        }
        if (snap->version[i] != YON_HEAP_VERSION) {
            fprintf(stderr,
                    "[YON-RT #88] coherence violation: heap=%u version=%u != %u\n",
                    snap->heap_ids[i], snap->version[i], YON_HEAP_VERSION);
            violation = 1;
        }
        if (violation) {
            n_violations++;
            if (first_violator == (uint32_t)-1) first_violator = snap->heap_ids[i];
        }
    }

    if (out_n_violations) *out_n_violations = n_violations;
    if (out_first_violator) *out_first_violator = first_violator;

    if (n_violations == 0) {
        fprintf(stderr,
                "[YON-RT #88] coherence check: OK (%u heaps verified)\n",
                snap->n_heaps);
        return 0;
    }
    fprintf(stderr,
            "[YON-RT #88] coherence check: %u violations (first heap=%u)\n",
            n_violations, first_violator);
    return -1;
}

int yon_rt_checkpoint_end(yon_rt_checkpoint_t *snap) {
    if (!snap) return -1;
    /* Unlock in reverse order */
    for (uint32_t i = snap->n_heaps; i > 0; i--) {
        yon_xheap_t *h = heap_for(i - 1);
        if (h) yon_xheap_unlock(h);
    }
    fprintf(stderr,
            "[YON-RT #88] checkpoint end: %u heaps released (resumed)\n",
            snap->n_heaps);
    return 0;
}

/* ============================================================== */
/* Online schema evolution (versioning + migration)               */
/* ============================================================== */

#define YON_MAX_MIGRATIONS 32

typedef struct {
    char     place_name[64];
    uint32_t v_from;
    uint32_t v_to;
    uint32_t new_payload_size;
    yon_migration_fn fn;
} migration_entry_t;

static migration_entry_t g_migrations[YON_MAX_MIGRATIONS];
static int g_n_migrations = 0;

int yon_rt_register_migration(const char *place_name,
                               uint32_t v_from,
                               uint32_t v_to,
                               uint32_t new_payload_size,
                               yon_migration_fn fn) {
    if (!place_name || !fn) return -1;
    if (g_n_migrations >= YON_MAX_MIGRATIONS) {
        fprintf(stderr, "[YON-RT #89] migration registry full\n");
        return -1;
    }
    /* Duplicate check */
    for (int i = 0; i < g_n_migrations; i++) {
        if (strcmp(g_migrations[i].place_name, place_name) == 0
            && g_migrations[i].v_from == v_from
            && g_migrations[i].v_to == v_to) {
            fprintf(stderr,
                    "[YON-RT #89] migration already registered: %s %u->%u\n",
                    place_name, v_from, v_to);
            return -1;
        }
    }
    migration_entry_t *m = &g_migrations[g_n_migrations++];
    strncpy(m->place_name, place_name, sizeof(m->place_name) - 1);
    m->place_name[sizeof(m->place_name) - 1] = '\0';
    m->v_from = v_from;
    m->v_to = v_to;
    m->new_payload_size = new_payload_size;
    m->fn = fn;
    fprintf(stderr,
            "[YON-RT #89] migration registered: %s v%u -> v%u (new_size=%u)\n",
            place_name, v_from, v_to, new_payload_size);
    return 0;
}

int yon_rt_migration_count(void) {
    return g_n_migrations;
}

/* Look up a migration. Returns NULL if not found. */
static const migration_entry_t *find_migration(const char *place_name,
                                                uint32_t v_from,
                                                uint32_t v_to) {
    for (int i = 0; i < g_n_migrations; i++) {
        if (strcmp(g_migrations[i].place_name, place_name) == 0
            && g_migrations[i].v_from == v_from
            && g_migrations[i].v_to == v_to) {
            return &g_migrations[i];
        }
    }
    return NULL;
}

/* yon_rt_section_v: allocate with an explicit schema_version. Reuses the yon_rt_section
 * path but calls yon_xheap_put_v instead of yon_xheap_put. */
static void yon_root_write_le(uint8_t *dst, uint64_t root) {
    for (int i = 0; i < 8; i++) dst[i] = (uint8_t)(root >> (8 * i));
}
static uint64_t yon_root_read_le(const uint8_t *src) {
    uint64_t r = 0;
    for (int i = 0; i < 8; i++) r |= (uint64_t)src[i] << (8 * i);
    return r;
}

yon_section_t yon_rt_section_r(uint32_t heap_id,
                            const void *field_bytes, uint32_t n_bytes,
                            uint64_t type_root, uint32_t schema_version) {
    ensure_init();
    if (heap_id >= g_n_spaces) {
        fprintf(stderr, "[YON-RT] new_r: heap_id=%u not registered\n", heap_id);
        return YON_SECTION_INVALID;
    }
    if (n_bytes > 0 && !field_bytes) return YON_SECTION_INVALID;
    /* compose root || fields. Stack for the common case, mmap for large
       (the buffer is throwaway: it must not touch the content arena). */
    uint8_t stack_buf[1024];
    size_t total = (size_t)YON_ROOT_HEAD_BYTES + n_bytes;
    uint8_t *heap_buf = NULL;
    uint8_t *buf = stack_buf;
    if (total > sizeof stack_buf) {
        heap_buf = mmap(NULL, total, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (heap_buf == MAP_FAILED) return YON_SECTION_INVALID;
        buf = heap_buf;
    }
    yon_root_write_le(buf, type_root);
    if (n_bytes > 0) memcpy(buf + YON_ROOT_HEAD_BYTES, field_bytes, n_bytes);
    yon_xheap_t *h = heap_for(heap_id);
    uint32_t slot_idx = yon_xheap_put_v(h, buf, (uint32_t)total,
                                        YON_TAG_USER1, schema_version);
    if (heap_buf) munmap(heap_buf, total);
    if (slot_idx == YON_HEAP_SLOT_INVALID) {
        fprintf(stderr, "[YON-RT] new_r: put failed (heap=%u n=%u)\n",
                heap_id, n_bytes);
        return YON_SECTION_INVALID;
    }
    g_spaces[heap_id].occupancy++;
    yon_rt__heap_tick("new");
    return yon_section_pack(heap_id, slot_idx);
}

/* The head is recoverable from the handle alone: O(1), no side table. */
double yon_rt_arm_field(double handle, uint32_t j) {
    yon_section_t sec = (yon_section_t)(int64_t)handle;
    const yon_xheap_slot_t *slot = yon_section_heap(sec) == YON_SECTION_FNV_CHAIN
        ? yon_xheap_get_chain(yon_section_slot(sec)) : NULL;
    if (!slot || slot->payload_size < YON_ROOT_HEAD_BYTES + (j + 1u) * 8u) {
        yon_rt_refuse_with(YON_REFUSAL_FieldNotRead, (int64_t)sec, j * 8u, 8u);
    }
    const uint8_t *p = (const uint8_t *)yon_xheap_payload_chain(yon_section_slot(sec));
    double v;
    memcpy(&v, p + YON_ROOT_HEAD_BYTES + j * 8u, sizeof v);
    return v;
}

uint64_t yon_rt_section_root(yon_section_t sec) {
    uint32_t heap_id = yon_section_heap(sec);
    uint32_t slot_idx = yon_section_slot(sec);
    if (heap_id == YON_SECTION_FNV_CHAIN) {
        const uint8_t *q = (const uint8_t *)yon_xheap_payload_chain(slot_idx);
        uint64_t rr = 0;
        if (q) memcpy(&rr, q, sizeof rr);
        return rr;
    }
    ensure_init();
    yon_xheap_t *h = heap_for(heap_id);
    const yon_xheap_slot_t *slot = yon_xheap_get(h, slot_idx);
    if (!slot || slot->payload_offset == 0
        || slot->payload_size < YON_ROOT_HEAD_BYTES) return 0;
    const uint8_t *p = (const uint8_t *)yon_xheap_slot_payload(h, slot);
    if (!p) return 0;
    uint64_t r = 0;
    for (int i = 7; i >= 0; i--) r = (r << 8) | p[i];
    return r;
}

yon_section_t yon_rt_section_v(uint32_t heap_id,
                            const void *payload_bytes, uint32_t n_bytes,
                            const char *place_name, uint32_t schema_version) {
    ensure_init();
    (void)place_name;  /* not used */
    if (heap_id >= g_n_spaces) {
        fprintf(stderr,
                "[YON-RT #89] new_v: heap_id=%u not registered\n", heap_id);
        return YON_SECTION_INVALID;
    }

    yon_xheap_t *h = heap_for(heap_id);
    uint32_t slot_idx = yon_xheap_put_v(h, payload_bytes, n_bytes,
                                        YON_TAG_USER1, schema_version);

    if (slot_idx == YON_HEAP_SLOT_INVALID) {
        fprintf(stderr, "[YON-RT #89] new_v: put failed\n");
        return YON_SECTION_INVALID;
    }
    g_spaces[heap_id].occupancy++;
    yon_rt__heap_tick("new");
    yon_section_t result = yon_section_pack(heap_id, slot_idx);
    return result;
}

int yon_rt_field_load_v(yon_section_t sec,
                         const char *place_name,
                         uint32_t requested_version,
                         uint32_t offset, uint32_t size, void *out) {
    ensure_init();
    uint32_t heap_id = yon_section_heap(sec);
    uint32_t slot_idx = yon_section_slot(sec);
    yon_xheap_t *h = heap_for(heap_id);
    const yon_xheap_slot_t *slot = yon_xheap_get(h, slot_idx);
    if (!slot || slot->payload_offset == 0) {
        memset(out, 0, size);
        return -1;
    }

    uint32_t slot_version = slot->schema_version;
    if (slot_version == requested_version || requested_version == 0) {
        /* No migration: read directly. */
        return yon_rt_field_load(sec, offset, size, out);
    }

    /* Migration requested: look for a chain v_slot -> ... -> v_requested. */
    if (!place_name) {
        fprintf(stderr,
                "[YON-RT #89] field_load_v: place_name NULL but versions differ (%u vs %u)\n",
                slot_version, requested_version);
        return -1;
    }

    /* Only direct migration v_slot -> v_req is supported; a multi-step chain
     * is not looked up. */
    const migration_entry_t *m = find_migration(place_name,
                                                  slot_version,
                                                  requested_version);
    if (!m) {
        fprintf(stderr,
                "[YON-RT #89] field_load_v: no migration %s v%u -> v%u\n",
                place_name, slot_version, requested_version);
        return -1;
    }

    /* Retrieve the current payload */
    const uint8_t *src_payload = (const uint8_t *)yon_xheap_slot_payload(h, slot);
    if (!src_payload) return -1;
    uint32_t prefix_skip = 0;
    if (prefix_skip > slot->payload_size) return -1;
    uint32_t raw_size = slot->payload_size - prefix_skip;

    /* Allocate a temporary buffer for the migrated payload */
    uint8_t stack_buf[512];
    uint8_t *new_buf = stack_buf;
    uint32_t nb_off = 0;
    if (m->new_payload_size > sizeof(stack_buf)) {
        ensure_init();
        nb_off = yon_xheap_strip_alloc(g_yon_heap, m->new_payload_size);
        if (nb_off == 0) return -1;
        new_buf = (uint8_t *)yon_xheap_strip_at(g_yon_heap, nb_off);
    }

    int rc = m->fn(src_payload + prefix_skip, raw_size,
                   new_buf, m->new_payload_size);
    if (rc != 0) {
        if (nb_off != 0) yon_xheap_strip_trim(g_yon_heap, nb_off, 0u, m->new_payload_size);
        fprintf(stderr, "[YON-RT #89] migration fn failed rc=%d\n", rc);
        return -1;
    }

    fprintf(stderr,
            "[YON-RT #89] lazy migration applied: %s v%u -> v%u (slot=%u)\n",
            place_name, slot_version, requested_version, slot_idx);

    /* Read from the migrated buffer */
    if ((uint64_t)offset + (uint64_t)size > m->new_payload_size) {  /* 64-bit: no uint32 wrap */
        if (nb_off != 0) yon_xheap_strip_trim(g_yon_heap, nb_off, 0u, m->new_payload_size);
        return -1;
    }
    memcpy(out, new_buf + offset, size);
    if (nb_off != 0) yon_xheap_strip_trim(g_yon_heap, nb_off, 0u, m->new_payload_size);
    return 0;
}

/* ============================================================== */
/* Coordination protocol derivation                                */
/* ============================================================== */

/* Derivation of the coordination shape from the properties of the geometric
 * morphism. It is the only derivation of the coordination shape, used by
 * begin_cross_space_op when it finds registered gm in the runtime registry.
 *
 * Categorically honest mapping:
 *   adj + both_exact  -> TWO_PHASE  (both adjoints preserve their limits
 *                                    -> linearizability)
 *   adj + one_exact   -> LAX        (only one adjoint exact)
 *   adj + neither     -> FREE_MERGE (both lax -> semilattice join)
 *   no adj            -> LOCAL      (no cross-topos relation)
 *
 * The dispatch happens in begin_cross_space_op via
 * yon_rt_lookup_geom_morphism. */
uint32_t yon_rt_derive_coordination_from_gm(
    const yon_geom_morphism_props_t *props) {
    if (!props) return YON_COORD_LOCAL;
    if (!props->adjunction) {
        /* Without an adjunction there is no formal relation; fallback. */
        return YON_COORD_LOCAL;
    }
    int both_exact = props->f_star_exact && props->f_lower_star_exact;
    int one_exact  = props->f_star_exact ^ props->f_lower_star_exact;
    if (both_exact) return YON_COORD_TWO_PHASE;
    if (one_exact)  return YON_COORD_LAX;
    return YON_COORD_FREE_MERGE;
}

/* ============================================================== */
/* Runtime geom_morphism registry                                  */
/* ============================================================== */

typedef struct {
    char     name[64];
    char     source_topos[64];
    char     target_topos[64];
    yon_geom_morphism_props_t props;
    int      occupied;
} geom_morphism_entry_t;

static geom_morphism_entry_t g_geom_morphisms[YON_MAX_GEOM_MORPHISMS];
static int g_n_geom_morphisms = 0;

int yon_rt_register_geom_morphism(const char *name,
                                   const char *source_topos,
                                   const char *target_topos,
                                   const yon_geom_morphism_props_t *props) {
    if (!name || !source_topos || !target_topos || !props) return -1;
    if (g_n_geom_morphisms >= YON_MAX_GEOM_MORPHISMS) {
        fprintf(stderr, "[YON-RT] gm registry full (max %d)\n",
                YON_MAX_GEOM_MORPHISMS);
        return -1;
    }
    /* Duplicate check (same source+target). */
    for (int i = 0; i < g_n_geom_morphisms; i++) {
        if (g_geom_morphisms[i].occupied
            && strcmp(g_geom_morphisms[i].source_topos, source_topos) == 0
            && strcmp(g_geom_morphisms[i].target_topos, target_topos) == 0) {
            fprintf(stderr,
                    "[YON-RT] gm already registered for %s -> %s\n",
                    source_topos, target_topos);
            return -1;
        }
    }
    geom_morphism_entry_t *e = &g_geom_morphisms[g_n_geom_morphisms++];
    strncpy(e->name, name, sizeof(e->name) - 1); e->name[sizeof(e->name)-1] = '\0';
    strncpy(e->source_topos, source_topos, sizeof(e->source_topos) - 1);
    e->source_topos[sizeof(e->source_topos)-1] = '\0';
    strncpy(e->target_topos, target_topos, sizeof(e->target_topos) - 1);
    e->target_topos[sizeof(e->target_topos)-1] = '\0';
    e->props = *props;
    e->occupied = 1;
    fprintf(stderr,
            "[YON-RT] geom_morphism registered: %s : %s -> %s "
            "(adj=%u, f*_exact=%u, f_*_exact=%u)\n",
            name, source_topos, target_topos,
            props->adjunction, props->f_star_exact, props->f_lower_star_exact);
    return 0;
}

int yon_rt_geom_morphism_count(void) {
    return g_n_geom_morphisms;
}

int yon_rt_lookup_geom_morphism(const char *source_topos,
                                 const char *target_topos,
                                 yon_geom_morphism_props_t *out_props) {
    if (!source_topos || !target_topos || !out_props) return 0;
    for (int i = 0; i < g_n_geom_morphisms; i++) {
        if (!g_geom_morphisms[i].occupied) continue;
        if (strcmp(g_geom_morphisms[i].source_topos, source_topos) == 0
            && strcmp(g_geom_morphisms[i].target_topos, target_topos) == 0) {
            *out_props = g_geom_morphisms[i].props;
            return 1;
        }
    }
    return 0;
}

static const char *coord_name(uint32_t c) {
    switch (c) {
        case YON_COORD_LOCAL:      return "LOCAL";
        case YON_COORD_TWO_PHASE:  return "TWO_PHASE";
        case YON_COORD_LAX:       return "LAX";
        case YON_COORD_FREE_MERGE: return "FREE_MERGE";
        default:                   return "UNKNOWN";
    }
}

uint32_t yon_rt_begin_cross_space_op(const uint32_t *heap_ids, uint32_t n) {
    ensure_init();
    /* If there are registered geometric morphisms connecting the topoi
     * involved, derive the coordination shape categorically. Otherwise fall
     * back to LOCAL (no cross-space coordination).
     *
     * Lookup strategy: for each pair (heap_a, heap_b) with a != b in the set,
     * look for a gm a -> b or b -> a among the registered ones. If found (at
     * least one): use derive_from_gm. Otherwise: LOCAL.
     *
     * Note: if several gm match different pairs, the most constraining wins
     * (TWO_PHASE > LAX > FREE_MERGE > LOCAL). This is the canonical robustness
     * order: better to over-coordinate than under. */
    uint32_t coord = YON_COORD_LOCAL;
    int found_gm = 0;
    if (g_n_geom_morphisms > 0 && n >= 2) {
        for (uint32_t i = 0; i < n; i++) {
            for (uint32_t j = 0; j < n; j++) {
                if (i == j) continue;
                if (heap_ids[i] >= g_n_spaces || heap_ids[j] >= g_n_spaces) continue;
                const char *src = g_spaces[heap_ids[i]].name;
                const char *tgt = g_spaces[heap_ids[j]].name;
                yon_geom_morphism_props_t p;
                if (yon_rt_lookup_geom_morphism(src, tgt, &p)) {
                    uint32_t candidate = yon_rt_derive_coordination_from_gm(&p);
                    /* The most constraining one wins */
                    if (candidate == YON_COORD_TWO_PHASE) coord = YON_COORD_TWO_PHASE;
                    else if (candidate == YON_COORD_LAX && coord != YON_COORD_TWO_PHASE)
                        coord = YON_COORD_LAX;
                    else if (candidate == YON_COORD_FREE_MERGE
                             && coord != YON_COORD_TWO_PHASE
                             && coord != YON_COORD_LAX)
                        coord = YON_COORD_FREE_MERGE;
                    found_gm = 1;
                }
            }
        }
    }
    if (!found_gm) {
        /* No geom_morphism declared for the topoi involved: the semantics is
         * LOCAL (no cross-space coordination activated). If the program wanted
         * coordination, it had to declare a gm. */
        coord = YON_COORD_LOCAL;
        fprintf(stderr, "[YON-RT #83] begin cross-Space op: n=%u coord=%s heaps=[",
                n, coord_name(coord));
    } else {
        fprintf(stderr,
                "[YON-RT] begin cross-Space op via geom_morphism: "
                "n=%u coord=%s heaps=[", n, coord_name(coord));
    }
    for (uint32_t i = 0; i < n; i++) {
        fprintf(stderr, "%s%u", i > 0 ? "," : "", heap_ids[i]);
    }
    fprintf(stderr, "]\n");

    /* Runtime effect per coordination shape:
     *  - TWO_PHASE  -> lock the heaps, in the order given in heap_ids
     *  - LAX / FREE_MERGE / LOCAL -> no-op (no runtime side effects) */
    if (coord == YON_COORD_TWO_PHASE) {
        /* Cross-process lock of all heaps involved. Only on shm-backed heaps
         * does it have real effect (flock); elsewhere a no-op. */
        for (uint32_t i = 0; i < n; i++) {
            yon_xheap_t *h = heap_for(heap_ids[i]);
            if (h) yon_xheap_lock(h);
        }
        fprintf(stderr, "[YON-RT #84] 2pc lock acquired on %u heap(s)\n", n);
    }

    /* The token is the coordination shape. */
    return coord;
}

void yon_rt_end_cross_space_op(uint32_t token) {
    ensure_init();
    uint32_t coord = token;

    /*  - TWO_PHASE  -> unlock in reverse order
     *  - LAX / FREE_MERGE / LOCAL -> no-op */
    if (coord == YON_COORD_TWO_PHASE) {
        /* Unlock in reverse order. Without heap_ids as input we cannot unlock
         * specific ones; instead, unlock all registered heaps (no-op if not
         * locked). */
        for (uint32_t i = g_n_spaces; i > 0; i--) {
            yon_xheap_t *h = heap_for(i - 1);
            if (h) yon_xheap_unlock(h);
        }
        fprintf(stderr, "[YON-RT #84] 2pc unlock done\n");
    }

    fprintf(stderr, "[YON-RT #83] end cross-Space op: coord=%s\n",
            coord_name(token));
}

/* ============================================================== */
/* Cross-space streams                                             */
/* ============================================================== */

/* Stream registry: a static array, identified by stream_id. Each stream is an
 * in-memory ring buffer. */
#define YON_MAX_STREAMS 32

typedef struct yon_stream_s {
    char      name[256];       /* inline, no heap allocation */
    uint32_t  target_heap_id;  /* the consumer's space */
    uint32_t  slot_size;       /* bytes per value */
    /* inline ring: capacity (<=64) x slot_size (<=256) bytes; no malloc */
    uint8_t   buffer[YON_STREAM_MAX_SLOTS * 256];
    uint32_t  head;            /* next position to await */
    uint32_t  tail;            /* next position to emit */
    uint32_t  count;           /* number of values present */
    uint32_t  capacity;        /* in slots */
    uint32_t  closed;          /* structural EOF: no more writes will come */
} yon_stream_t;

static yon_stream_t g_streams[YON_MAX_STREAMS];
static uint32_t g_n_streams = 0;

uint32_t yon_rt_stream_create(const char *name,
                               uint32_t target_heap_id,
                               uint32_t slot_size) {
    ensure_init();
    if (!name) return YON_STREAM_INVALID;
    /* Idempotent: lookup by name. */
    for (uint32_t i = 0; i < g_n_streams; i++) {
        if (strcmp(g_streams[i].name, name) == 0) return i;
    }
    if (g_n_streams >= YON_MAX_STREAMS) return YON_STREAM_INVALID;
    if (slot_size == 0 || slot_size > 256) return YON_STREAM_INVALID;
    uint32_t id = g_n_streams++;
    yon_stream_t *s = &g_streams[id];
    snprintf(s->name, sizeof(s->name), "%s", name);
    s->target_heap_id = target_heap_id;
    s->slot_size = slot_size;
    s->capacity = YON_STREAM_MAX_SLOTS;
    /* buffer is inline; zero the active region (capacity*slot_size <= sizeof) */
    memset(s->buffer, 0, (size_t)s->capacity * slot_size);
    s->head = 0;
    s->tail = 0;
    s->count = 0;
    s->closed = 0;
    fprintf(stderr,
            "[YON-RT #87] stream_create: id=%u name='%s' target_heap=%u slot_size=%u\n",
            id, name, target_heap_id, slot_size);
    return id;
}

uint32_t yon_rt_stream_lookup(const char *name) {
    ensure_init();
    if (!name) return YON_STREAM_INVALID;
    for (uint32_t i = 0; i < g_n_streams; i++) {
        if (strcmp(g_streams[i].name, name) == 0) return i;
    }
    return YON_STREAM_INVALID;
}

int yon_rt_stream_emit(uint32_t stream_id, const void *value_ptr) {
    ensure_init();
    if (stream_id >= g_n_streams) return -1;
    yon_stream_t *s = &g_streams[stream_id];
    if (s->closed) return -1;  /* no writes after close */
    if (s->count >= s->capacity) {
        fprintf(stderr, "[YON-RT #87] stream_emit: stream %u FULL\n", stream_id);
        return -1;
    }
    memcpy(s->buffer + s->tail * s->slot_size, value_ptr, s->slot_size);
    s->tail = (s->tail + 1) % s->capacity;
    s->count++;
    return 0;
}

int yon_rt_stream_produce(uint32_t stream_id, const void *value_ptr) {
    /* produce == emit: there is no consumer ack; it fails (-1) exactly when
     * emit does. */
    return yon_rt_stream_emit(stream_id, value_ptr);
}

int yon_rt_stream_await(uint32_t stream_id, void *out_ptr) {
    ensure_init();
    if (stream_id >= g_n_streams) return -1;
    yon_stream_t *s = &g_streams[stream_id];
    if (s->count == 0) {
        if (s->closed) return -2;  /* drained AND closed: structural EOF */
        fprintf(stderr, "[YON-RT #87] stream_await: stream %u EMPTY\n", stream_id);
        return -1;
    }
    memcpy(out_ptr, s->buffer + s->head * s->slot_size, s->slot_size);
    s->head = (s->head + 1) % s->capacity;
    s->count--;
    return 0;
}

uint32_t yon_rt_stream_size(uint32_t stream_id) {
    ensure_init();
    if (stream_id >= g_n_streams) return 0;
    return g_streams[stream_id].count;
}

/* ---- f64 wrappers for the frontend stdlib streams ---- */

/* Stream__make(target_heap_id_f64) -> stream_id as f64.
 * Creates a stream with an auto-generated name.
 * slot_size fissato a 8 byte (f64). */
double yon_rt_stream_make_f64(double target_heap_f64) {
    static uint32_t anon_counter = 0;
    char name[32];
    snprintf(name, sizeof(name), "__anon_stream_%u", anon_counter++);
    uint32_t target_heap = yon_u32(target_heap_f64);
    uint32_t id = yon_rt_stream_create(name, target_heap, sizeof(double));
    if (id == YON_STREAM_INVALID) return -1.0;
    return (double)id;
}

double yon_rt_stream_emit_f64(double stream_id_f64, double value) {
    uint32_t id = yon_u32(stream_id_f64);
    int rc = yon_rt_stream_emit(id, &value);
    return (double)rc;
}

double yon_rt_stream_await_f64(double stream_id_f64) {
    uint32_t id = yon_u32(stream_id_f64);
    double out = 0.0;
    int rc = yon_rt_stream_await(id, &out);
    if (rc == -2) return (double)0xFFFFFFFFu;  /* EOF sentinel, same as the
                                                  fused pipelines' end marker */
    if (rc < 0) return -1.0;
    return out;
}

/* Structural close: no more writes will come. Queued values remain
 * readable; recv on a drained closed wire returns the EOF sentinel. */
uint32_t yon_rt_stream_close(uint32_t stream_id) {
    ensure_init();
    if (stream_id >= g_n_streams) return 1;
    /* Death-watch trigger. This in-process wire is a NAMED incoming arc of the
     * consumer Space g_streams[stream_id].target_heap_id; closing it is that arc
     * reaching EOF. Signal exactly on the 0->1 transition so an idempotent
     * re-close cannot decrement the arc count twice (same-process: the consumer
     * heap is in THIS g_spaces[] table, so the reap is correctly attributed). */
    if (!g_streams[stream_id].closed) {
        g_streams[stream_id].closed = 1;
        yon_rt_space_input_closed(g_streams[stream_id].target_heap_id);
    }
    return 0;
}

/* C aliases for the symbols used by the frontend stdlib. */
double Stream__make(double t)         { return yon_rt_stream_make_f64(t); }
double Stream__send(double s, double v) { return yon_rt_stream_emit_f64(s, v); }
double Stream__recv(double s)        { return yon_rt_stream_await_f64(s); }
double Stream__close(double s)       { return (double)yon_rt_stream_close((uint32_t)s); }

/* ============================================================== */
/* Cross-PROCESS streams over POSIX shared memory                  */
/* ============================================================== */
/* The in-process streams above live in g_streams (this process only).
 * For two isolated Space processes on the SAME machine (PostgreSQL-style:
 * separate processes, no shared address space, communicating only over an
 * explicit channel) we back the stream's ring buffer with POSIX shared
 * memory: shm_open + mmap(MAP_SHARED) for the region, and the header's
 *   process-shared mutex (taken with a bounded trylock, yon_shm_hdr_lock)
 *   around the head/tail/count updates so concurrent emit/await across
 *   processes are serialized. No absolute pointers: the buffer is an offset
 *   inside the mapped region, valid regardless of where each process maps it.
 *
 * Same emit/await API as the in-process streams; the buffer crosses the
 * process boundary. SHM is same-machine only. */


/* The doorbell of a channel (runtime/yon_sys.c, beside the wait on a word):
 * a count that changes at every ring, the number of its sleepers, and the
 * condition shared between processes where the system has no wait on a word. */
typedef struct {
    uint32_t count;
    uint32_t sleepers;
    pthread_mutex_t mu;
    pthread_cond_t cv;
} yon_bell_t;
int      yon_bell_init(yon_bell_t *b);
uint32_t yon_bell_count(yon_bell_t *b);
int      yon_bell_wait(yon_bell_t *b, uint32_t seen, int64_t deadline_ns);
void     yon_bell_ring(yon_bell_t *b);
int64_t  yon_bell_deadline_ms(uint32_t ms);

/* Layout of the shared region: a fixed header followed by the ring buffer.
 * All fields are plain integers/bytes (no pointers) so the region is
 * position-independent across processes. */
typedef struct {
    uint32_t magic;        /* initialization sentinel */
    uint32_t slot_size;    /* bytes per value */
    uint32_t capacity;     /* slots */
    uint32_t head;         /* next position to await */
    uint32_t tail;         /* next position to emit */
    uint32_t count;        /* values present */
    uint32_t closed;       /* 1 = producer closed the stream (clean EOF) */
    uint32_t producers;    /* live producer attach count (fault detection) */
    pthread_mutex_t mu;    /* PROCESS_SHARED: serializes head/tail/count across
                            * processes. flock() on an shm fd does not serialize
                            * across processes on macOS, so a mutex is used.
                            * Inited by the creator, used by every attacher. */
    yon_bell_t filled;     /* rung when a value goes in, and at the close */
    yon_bell_t drained;    /* rung when a value comes out */
    /* ring buffer bytes follow immediately after this header */
} yon_shm_stream_hdr_t;

#define YON_SHM_STREAM_MAGIC 0x53545245u  /* "STRE" */
#define YON_SHM_LOCK_MS      2000u        /* dead-holder acquisition bound for hdr->mu */

/* Bounded acquire of the header mutex. Robust mutexes are absent on macOS, so a
 * peer that dies holding the lock must not hang us forever: trylock in a 1ms
 * poll up to the bound. 0 = locked, -1 = timeout/corrupt. Mirrors the discipline
 * of yon_rpc2_lock_timed used by the spawn-collect queue. The lock is held for
 * the copy of one value, so a lock found taken is tried again at once for
 * YON_SHM_LOCK_SPINS turns before the first sleep: a sleep of 1 ms would cost a
 * round trip of the wire thousands of times its length. */
#define YON_SHM_LOCK_SPINS 4096u
static int yon_shm_hdr_lock(pthread_mutex_t *mu) {
    for (uint32_t i = 0; i < YON_SHM_LOCK_SPINS; i++) {
        int rc = pthread_mutex_trylock(mu);
        if (rc == 0) return 0;
        if (rc != EBUSY) return -1;
#if defined(__aarch64__)
        __asm__ __volatile__("yield");
#elif defined(__x86_64__) || defined(__i386__)
        __asm__ __volatile__("pause");
#endif
    }
    for (uint32_t i = 0; i < YON_SHM_LOCK_MS; i++) {
        int rc = pthread_mutex_trylock(mu);
        if (rc == 0) return 0;
        if (rc != EBUSY) return -1;
        usleep(1000);
    }
    return -1;
}

#define YON_MAX_SHM_STREAMS 64
typedef struct {
    int   fd;
    void *region;          /* mmap'd: header + buffer */
    size_t region_size;
    char  name[256];       /* inline, no heap allocation */
    int   in_use;          /* pool slot occupancy */
} yon_shm_stream_t;

/* Pool of shm-stream handles (no malloc per open). Pointers into this
 * BSS pool are stable; close() frees a slot by clearing in_use. */
static yon_shm_stream_t g_shm_stream_pool[YON_MAX_SHM_STREAMS];

/* Open (create or attach) a cross-process stream by name. create=1 makes it
 * if absent and initializes the header. slot_size/capacity are used only on
 * creation; on attach they are read from the existing header. */
yon_shm_stream_t *yon_rt_stream_shm_open(const char *name,
                                         uint32_t slot_size,
                                         uint32_t capacity,
                                         int create) {
    char shm_name[256];
    yon_rt_ipc_name(shm_name, sizeof(shm_name), 's', name);
    int flags = O_RDWR;
    if (create) flags |= O_CREAT;
    /* A create starts a FRESH stream: unlink any stale segment left by a prior
     * run. POSIX shm persists in the kernel namespace on macOS, untouched by a
     * filesystem rm, so without this its leftover header/counters/mutex would
     * leak in (is_new would be false and the reset below would be skipped). */
    if (create) shm_unlink(shm_name);
    int fd = shm_open(shm_name, flags, 0600);
    if (fd < 0) {
        /* the reason is the kernel's: perror may change errno (glibc does), and the
         * caller gives errno back as the reason of the refusal */
        int reason = errno;
        perror("[YON-RT stream-shm] shm_open");
        errno = reason;
        return NULL;
    }

    size_t region_size = sizeof(yon_shm_stream_hdr_t)
                        + (slot_size == 0u
                              ? (size_t)capacity            /* byte ring: capacity = ring bytes */
                              : (size_t)slot_size * (size_t)capacity);
    struct stat st;
    int is_new = 0;
    if (fstat(fd, &st) == 0 && (size_t)st.st_size < region_size) {
        is_new = 1;
        if (ftruncate(fd, (off_t)region_size) < 0) {
            perror("[YON-RT stream-shm] ftruncate");
            close(fd);
            if (create) shm_unlink(shm_name);
            return NULL;
        }
    }
    void *region = mmap(NULL, region_size, PROT_READ | PROT_WRITE,
                        MAP_SHARED, fd, 0);
    if (region == MAP_FAILED) {
        perror("[YON-RT stream-shm] mmap");
        close(fd);
        return NULL;
    }
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)region;
    if (is_new && create) {
        /* Init the PROCESS_SHARED mutex that guards the ring, then publish the
         * magic LAST so the fully-initialized header is what attachers see. */
        pthread_mutexattr_t ma;
        pthread_mutexattr_init(&ma);
        pthread_mutexattr_setpshared(&ma, PTHREAD_PROCESS_SHARED);
        pthread_mutex_init(&hdr->mu, &ma);
        pthread_mutexattr_destroy(&ma);
        if (yon_bell_init(&hdr->filled) != 0 || yon_bell_init(&hdr->drained) != 0) {
            munmap(region, region_size);
            close(fd);
            shm_unlink(shm_name);
            return NULL;
        }
        hdr->slot_size = slot_size;
        hdr->capacity = capacity;
        hdr->head = 0; hdr->tail = 0; hdr->count = 0;
        hdr->closed = 0; hdr->producers = 0;
        hdr->magic = YON_SHM_STREAM_MAGIC;   /* published last: init complete */
    }
    int pslot = -1;
    for (int i = 0; i < YON_MAX_SHM_STREAMS; i++)
        if (!g_shm_stream_pool[i].in_use) { pslot = i; break; }
    if (pslot < 0) {
        munmap(region, region_size);
        close(fd);
        errno = EMFILE;
        return NULL;   /* handle pool exhausted */
    }
    yon_shm_stream_t *s = &g_shm_stream_pool[pslot];
    s->fd = fd;
    s->region = region;
    s->region_size = region_size;
    snprintf(s->name, sizeof(s->name), "%s", shm_name);
    s->in_use = 1;
    if (create) yon_rt_world_register(shm_name);
    return s;
}

/* Emit a value across the process boundary. The header mutex serializes the
 * update. */
int yon_rt_stream_shm_emit(yon_shm_stream_t *s, const void *value_ptr) {
    if (!s) return -1;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    uint8_t *buf = (uint8_t *)s->region + sizeof(yon_shm_stream_hdr_t);
    if (yon_shm_hdr_lock(&hdr->mu) != 0) return -1;
    int rc;
    if (hdr->capacity == 0 || hdr->count >= hdr->capacity) {
        rc = -1;  /* invalid header (capacity 0, untrusted shm) or full */
    } else {
        memcpy(buf + (size_t)hdr->tail * hdr->slot_size, value_ptr,
               hdr->slot_size);
        hdr->tail = (hdr->tail + 1) % hdr->capacity;
        hdr->count++;
        rc = 0;
    }
    pthread_mutex_unlock(&hdr->mu);
    if (rc == 0) yon_bell_ring(&hdr->filled);
    return rc;
}

/* Await (consume) a value from another process. Returns -1 if empty. */
int yon_rt_stream_shm_await(yon_shm_stream_t *s, void *out_ptr) {
    if (!s) return -1;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    uint8_t *buf = (uint8_t *)s->region + sizeof(yon_shm_stream_hdr_t);
    if (yon_shm_hdr_lock(&hdr->mu) != 0) return -1;
    int rc;
    if (hdr->count == 0 || hdr->capacity == 0) {
        rc = -1;  /* empty, or invalid header (capacity 0, untrusted shm) -> no mod-by-zero */
    } else {
        memcpy(out_ptr, buf + (size_t)hdr->head * hdr->slot_size,
               hdr->slot_size);
        hdr->head = (hdr->head + 1) % hdr->capacity;
        hdr->count--;
        rc = 0;
    }
    pthread_mutex_unlock(&hdr->mu);
    if (rc == 0) yon_bell_ring(&hdr->drained);
    return rc;
}

/* ---- (3) Back-pressure: blocking variants. produce_blocking waits until there
 * is room (the consumer has drained enough); await_blocking waits until a value
 * is present. The wait is on the doorbells of the header: who waits reads the
 * bell, tries, and if it must wait sleeps until the bell changes (a short spin
 * first, then asleep on the bell, yon_bell_wait); who sends or takes rings.
 * A dead peer cannot hang us forever: a wait ends after YON_SHM_WAIT_MS
 * (-1, timeout). ---- */
#define YON_SHM_WAIT_MS   60000u      /* the bound of a blocking wait: 60 s */

int yon_rt_stream_shm_produce_blocking(yon_shm_stream_t *s, const void *value_ptr) {
    if (!s) return -1;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    int64_t deadline = yon_bell_deadline_ms(YON_SHM_WAIT_MS);
    for (;;) {
        uint32_t seen = yon_bell_count(&hdr->drained);
        if (yon_rt_stream_shm_emit(s, value_ptr) == 0) return 0;      /* sent */
        if (yon_bell_wait(&hdr->drained, seen, deadline) == 2) return -1;   /* timed out */
    }
}

/* The consumer is the last to need a stream's name: at the end of the stream,
 * and when it gives up on it (timeout, a loud error), it removes the name. The
 * mappings already open stay valid; nobody new can attach a finished stream. */
static int yon_shm_consumer_done(yon_shm_stream_t *s, int rc) {
    shm_unlink(s->name);
    return rc;
}

int yon_rt_stream_shm_await_blocking(yon_shm_stream_t *s, void *out_ptr) {
    if (!s) return -1;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    int64_t deadline = yon_bell_deadline_ms(YON_SHM_WAIT_MS);
    for (;;) {
        uint32_t seen = yon_bell_count(&hdr->filled);
        int rc = yon_rt_stream_shm_await(s, out_ptr);
        if (rc == 0) return 0;          /* got a value */
        /* If the producer has closed and the buffer is drained, this is a clean
         * end-of-stream, not a timeout: report it distinctly so the consumer
         * stops instead of spinning to the timeout. */
        if (yon_shm_hdr_lock(&hdr->mu) == 0) {
            int eof = (hdr->closed && hdr->count == 0);
            pthread_mutex_unlock(&hdr->mu);
            if (eof) return yon_shm_consumer_done(s, -2);   /* EOF: closed + empty */
        }
        if (yon_bell_wait(&hdr->filled, seen, deadline) == 2)  /* empty but open */
            return yon_shm_consumer_done(s, -1);   /* timed out (peer alive but silent) */
    }
}

/* Producer announces it will send no more: a clean shutdown so consumers can
 * distinguish end-of-stream from a stalled/dead peer (fault-tolerance,
 * same-machine).
 *
 * Death-watch NOTE: this close is deliberately NOT wired to
 * yon_rt_space_input_closed. The cross-process shm wire is not attributable to a
 * consumer Space HERE, for two independent reasons:
 *   (1) No id -> consumer map. An shm channel is named only by an integer id
 *       ("/y<world>s_id_<n>"); neither yon_shm_stream_t nor yon_shm_stream_hdr_t
 *       carries the consumer Space, so this site cannot name which Space's arc
 *       just ended.
 *   (2) Wrong process. close_write runs in the PRODUCER process, whose g_spaces[]
 *       table and heaps are a SEPARATE address space from the consumer's; the
 *       heap to reap lives in the consumer process, so decrementing/reaping here
 *       would touch the wrong process's registry.
 * The correct cross-process signal is consumer-side (the consumer's await
 * returning EOF -2 for the last of ITS input wires), a distinct mechanism that
 * is out of scope for this change. The in-process wire close
 * (yon_rt_stream_close) IS attributable — same process, target_heap_id known —
 * and is the path wired above. */
int yon_rt_stream_shm_close_write(yon_shm_stream_t *s) {
    if (!s) return -1;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    if (yon_shm_hdr_lock(&hdr->mu) != 0) return -1;
    hdr->closed = 1;
    pthread_mutex_unlock(&hdr->mu);
    yon_bell_ring(&hdr->filled);   /* a consumer asleep on an empty ring sees the end */
    return 0;
}

uint32_t yon_rt_stream_shm_size(yon_shm_stream_t *s) {
    if (!s) return 0;
    return ((yon_shm_stream_hdr_t *)s->region)->count;
}

void yon_rt_stream_shm_close(yon_shm_stream_t *s) {
    if (!s) return;
    munmap(s->region, s->region_size);
    close(s->fd);
    s->in_use = 0;
}

int yon_rt_stream_shm_unlink(const char *name) {
    char shm_name[256];
    yon_rt_ipc_name(shm_name, sizeof(shm_name), 's', name);
    return shm_unlink(shm_name);
}

/* ---- (4) Byte-ring variant for messages. A message channel is opened with
 * slot_size == 0; then `capacity` is the ring size in BYTES and
 * head/tail/count are byte offsets/counts. A message of any length crosses in
 * pieces: each record is [u32 head][piece], head = the piece's length, with
 * the top bit set when more pieces of the same message follow. Records are
 * written densely, wrapping at the buffer end by splitting the copy in two.
 * The header mutex + the closed flag give the same back-pressure and EOF
 * discipline as the slot ring. A message is bounded by the memory of the two
 * processes, not by the ring. ---- */
static int wbuf_reserve(yon_wire_buf_t *b, size_t extra);
#define YON_PIECE_MORE  0x80000000u
#define YON_PIECE_BYTES (16u * 1024u)   /* a quarter of the ring */

static void ring_put(uint8_t *buf, uint32_t cap, uint32_t at,
                     const void *src, uint32_t n) {
    uint32_t first = cap - at;
    if (first >= n) memcpy(buf + at, src, n);
    else {
        memcpy(buf + at, src, first);
        memcpy(buf, (const uint8_t *)src + first, n - first);
    }
}
static void ring_get(const uint8_t *buf, uint32_t cap, uint32_t at,
                     void *dst, uint32_t n) {
    uint32_t first = cap - at;
    if (first >= n) memcpy(dst, buf + at, n);
    else {
        memcpy(dst, buf + at, first);
        memcpy((uint8_t *)dst + first, buf, n - first);
    }
}

/* Emit one piece. rc 0 sent, -1 full (back-pressure), -3 a piece that can
 * never fit. */
static int shm_emit_piece(yon_shm_stream_t *s, const void *piece, uint32_t n,
                          int more) {
    if (!s) return -1;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    uint8_t *buf = (uint8_t *)s->region + sizeof(yon_shm_stream_hdr_t);
    uint32_t cap = hdr->capacity;
    if (n + 4u > cap) return -3;
    if (yon_shm_hdr_lock(&hdr->mu) != 0) return -1;
    int rc;
    if (cap - hdr->count < n + 4u) {
        rc = -1;
    } else {
        uint32_t head = n | (more ? YON_PIECE_MORE : 0u);
        ring_put(buf, cap, hdr->tail, &head, 4u);
        ring_put(buf, cap, (hdr->tail + 4u) % cap, piece, n);
        hdr->tail = (hdr->tail + 4u + n) % cap;
        hdr->count += 4u + n;
        rc = 0;
    }
    pthread_mutex_unlock(&hdr->mu);
    if (rc == 0) yon_bell_ring(&hdr->filled);
    return rc;
}

/* Await one piece, appended to b. rc 0 got a piece (*more says whether the
 * message goes on), -1 empty-but-open (retry), -2 EOF (closed+empty), -3 loud
 * error (a closed channel left a partial record = drift, or no memory). */
static int shm_await_piece(yon_shm_stream_t *s, yon_wire_buf_t *b, int *more) {
    if (!s) return -1;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    uint8_t *buf = (uint8_t *)s->region + sizeof(yon_shm_stream_hdr_t);
    uint32_t cap = hdr->capacity;
    if (yon_shm_hdr_lock(&hdr->mu) != 0) return -1;
    int rc;
    if (hdr->count < 4u) {
        if (hdr->count == 0u) rc = hdr->closed ? -2 : -1;
        else                  rc = hdr->closed ? -3 : -1;
    } else {
        uint32_t head;
        ring_get(buf, cap, hdr->head, &head, 4u);
        uint32_t n = head & ~YON_PIECE_MORE;
        if (hdr->count < 4u + n) {
            rc = hdr->closed ? -3 : -1;
        } else if (wbuf_reserve(b, n) != 0) {
            rc = -3;
        } else {
            ring_get(buf, cap, (hdr->head + 4u) % cap, b->p + b->len, n);
            b->len += n;
            hdr->head = (hdr->head + 4u + n) % cap;
            hdr->count -= 4u + n;
            *more = (head & YON_PIECE_MORE) != 0;
            rc = 0;
        }
    }
    pthread_mutex_unlock(&hdr->mu);
    if (rc == 0) yon_bell_ring(&hdr->drained);
    return rc;
}

/* Send a whole message, piece by piece, waiting for room. 0, or -1. */
int yon_rt_stream_shm_send_message(yon_shm_stream_t *s, const void *msg, size_t len) {
    if (!s) return -1;
    const uint8_t *p = (const uint8_t *)msg;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    int64_t deadline = yon_bell_deadline_ms(YON_SHM_WAIT_MS);
    size_t off = 0;
    do {
        uint32_t n = (uint32_t)(len - off < YON_PIECE_BYTES ? len - off : YON_PIECE_BYTES);
        int more = off + n < len;
        int rc;
        for (;;) {
            uint32_t seen = yon_bell_count(&hdr->drained);
            if ((rc = shm_emit_piece(s, p + off, n, more)) != -1) break;
            if (yon_bell_wait(&hdr->drained, seen, deadline) == 2) return -1;  /* full */
        }
        if (rc != 0) return -1;
        off += n;
    } while (off < len);
    return 0;
}

/* Receive a whole message into b (b->len is reset). 0 got one, -2 EOF, -3
 * loud error, -1 timeout. */
int yon_rt_stream_shm_recv_message(yon_shm_stream_t *s, yon_wire_buf_t *b) {
    if (!s) return -1;
    b->len = 0;
    yon_shm_stream_hdr_t *hdr = (yon_shm_stream_hdr_t *)s->region;
    int64_t deadline = yon_bell_deadline_ms(YON_SHM_WAIT_MS);
    int more = 1;
    while (more) {
        int rc;
        for (;;) {
            uint32_t seen = yon_bell_count(&hdr->filled);
            if ((rc = shm_await_piece(s, b, &more)) != -1) break;
            if (yon_bell_wait(&hdr->filled, seen, deadline) == 2)   /* empty but open */
                return yon_shm_consumer_done(s, -1);
        }
        if (rc == -2 && b->len != 0) return yon_shm_consumer_done(s, -3);  /* cut */
        if (rc != 0) return yon_shm_consumer_done(s, rc);
    }
    return 0;
}


/* ---- f64-id wrappers, so the frontend (which carries everything as f64) can
 * use cross-process streams the same way it uses intra-process ones. Handles
 * are kept in a small registry indexed by id; the id is carried as f64. The
 * stream NAME is derived from the id, so two processes that agree on the id
 * (e.g. by convention) attach to the same shared region. ---- */
static yon_shm_stream_t *g_shm_stream_handles[YON_MAX_SHM_STREAMS];
/* The f64 handle IS the channel id (nominal, e.g. a dispatch selector,
 * up to 23 bits); the table slot is found by scanning this map. Slot
 * and identity are separate: 64 simultaneous channels per process,
 * any id value. */
static uint32_t g_shm_stream_slot_ids[YON_MAX_SHM_STREAMS];
static int yon_rt_shm_slot_of(uint32_t id) {
    for (int i = 0; i < YON_MAX_SHM_STREAMS; i++)
        if (g_shm_stream_handles[i] && g_shm_stream_slot_ids[i] == id) return i;
    return -1;
}
static uint32_t g_n_shm_streams = 0;

/* An id opened again replaces the mapping it had: the old handle is unmapped
 * and its place in the pool given back before the new one is taken, so a
 * channel opened at every call (the rings of a typed call, on the server)
 * holds one handle, not one per call. */
static void yon_shm_stream_release_slot(int slot) {
    if (!g_shm_stream_handles[slot]) return;
    yon_rt_stream_shm_close(g_shm_stream_handles[slot]);
    g_shm_stream_handles[slot] = NULL;
}

/* A process done with a channel lets go of its handle and of its entry in the
 * map of ids; the channel itself stays, for the processes that still hold it. */
static void yon_shm_stream_release_id(uint32_t id) {
    int slot = yon_rt_shm_slot_of(id);
    if (slot >= 0) yon_shm_stream_release_slot(slot);
}

/* Open/attach a cross-process stream identified by an integer id. create=1
 * makes it. Returns the id as f64, or -1.0 on failure. Both processes call
 * with the same id to rendezvous on the same shared region. */
double yon_rt_stream_shm_open_f64(double id_f64, double create_f64) {
    uint32_t id = yon_u32(id_f64);
    int slot = yon_rt_shm_slot_of(id);
    if (slot < 0) {
        for (int i = 0; i < YON_MAX_SHM_STREAMS; i++)
            if (!g_shm_stream_handles[i]) { slot = i; break; }
    }
    if (slot < 0) { errno = EMFILE; return -1.0; }  /* 64 simultaneous channels exhausted */
    yon_shm_stream_release_slot(slot);
    char name[32];
    snprintf(name, sizeof(name), "id_%u", id);
    yon_shm_stream_t *s =
        yon_rt_stream_shm_open(name, sizeof(double), 256, (int)create_f64);
    if (!s) return -1.0;
    g_shm_stream_handles[slot] = s;
    g_shm_stream_slot_ids[slot] = id;
    if ((uint32_t)slot >= g_n_shm_streams) g_n_shm_streams = (uint32_t)slot + 1;
    return (double)id;
}

/* Sized variant: create/attach a channel whose slots are slot_size bytes wide,
 * for place-DTO frames. slot_size == 0 selects the byte ring (a dense
 * variable-frame channel of YON_WIRE_RING_BYTES bytes); the scalar f64 channel
 * is the slot_size == 8 case. On attach the existing header's geometry wins. */
#define YON_WIRE_RING_BYTES 65536u   /* 64KB dense byte ring for DTO frames */

double yon_rt_stream_shm_open_sized_f64(double id_f64, double create_f64,
                                        double slot_size_f64) {
    uint32_t id = yon_u32(id_f64);
    uint32_t ss = yon_u32(slot_size_f64);
    if (ss > 256u) return -1.0;
    int slot = yon_rt_shm_slot_of(id);
    if (slot < 0) {
        for (int i = 0; i < YON_MAX_SHM_STREAMS; i++)
            if (!g_shm_stream_handles[i]) { slot = i; break; }
    }
    if (slot < 0) { errno = EMFILE; return -1.0; }  /* every entry of the map is taken */
    yon_shm_stream_release_slot(slot);
    char name[32];
    snprintf(name, sizeof(name), "id_%u", id);
    yon_shm_stream_t *s =
        (ss == 0u)
          ? yon_rt_stream_shm_open(name, 0u, YON_WIRE_RING_BYTES, (int)create_f64)
          : yon_rt_stream_shm_open(name, ss, 256, (int)create_f64);
    if (!s) return -1.0;
    g_shm_stream_handles[slot] = s;
    g_shm_stream_slot_ids[slot] = id;
    if ((uint32_t)slot >= g_n_shm_streams) g_n_shm_streams = (uint32_t)slot + 1;
    return (double)id;
}

double Stream__make_shm_sized(double id, double create, double slot_size) {
    return yon_rt_stream_shm_open_sized_f64(id, create, slot_size);
}

double yon_rt_stream_shm_send_f64(double id_f64, double value) {
    uint32_t id = yon_u32(id_f64);
    int slot = yon_rt_shm_slot_of(id);
    if (slot < 0) return -1.0;
    return (double)yon_rt_stream_shm_emit(g_shm_stream_handles[slot], &value);
}

double yon_rt_stream_shm_recv_f64(double id_f64) {
    uint32_t id = yon_u32(id_f64);
    int slot = yon_rt_shm_slot_of(id);
    if (slot < 0) return -1.0;
    double out = 0.0;
    if (yon_rt_stream_shm_await(g_shm_stream_handles[slot], &out) != 0) return -1.0;
    return out;
}

/* Frontend-facing aliases (mirroring Stream__make/send/recv). */
double Stream__make_shm(double id, double create) { return yon_rt_stream_shm_open_f64(id, create); }double Stream__send_shm(double id, double v)       { return yon_rt_stream_shm_send_f64(id, v); }
double Stream__recv_shm(double id)                 { return yon_rt_stream_shm_recv_f64(id); }

/* Blocking (back-pressure) f64 wrappers + aliases. produce waits for room,
 * await waits for a value, both with a bounded timeout (-1 on timeout). */
double yon_rt_stream_shm_produce_f64(double id_f64, double value) {
    uint32_t id = yon_u32(id_f64);
    int slot = yon_rt_shm_slot_of(id);
    if (slot < 0) return -1.0;
    return (double)yon_rt_stream_shm_produce_blocking(g_shm_stream_handles[slot], &value);
}
double yon_rt_stream_shm_await_blocking_f64(double id_f64) {
    uint32_t id = yon_u32(id_f64);
    int slot = yon_rt_shm_slot_of(id);
    if (slot < 0) return -1.0;
    double out = 0.0;
    int rc = yon_rt_stream_shm_await_blocking(g_shm_stream_handles[slot], &out);
    if (rc == -2) return (double)0xFFFFFFFFu;  /* drained AND closed: the
                                                  unified EOF sentinel */
    if (rc != 0) return -1.0;
    return out;
}
double Stream__produce_shm(double id, double v) { return yon_rt_stream_shm_produce_f64(id, v); }
double Stream__await_shm(double id)             { return yon_rt_stream_shm_await_blocking_f64(id); }

/* Close the write side: id-based wrapper + alias. Consumers' await then returns
 * the EOF sentinel (-2 at C level) once the buffer drains, instead of timing
 * out — clean shutdown vs dead peer. */
double yon_rt_stream_shm_close_write_f64(double id_f64) {
    uint32_t id = yon_u32(id_f64);
    int slot = yon_rt_shm_slot_of(id);
    if (slot < 0) return -1.0;
    return (double)yon_rt_stream_shm_close_write(g_shm_stream_handles[slot]);
}
double Stream__close_shm(double id) { return yon_rt_stream_shm_close_write_f64(id); }

/* Subscription .stream: drain a completed shm channel into a local
 * stream, structurally closed; the stream methods then work unchanged.
 * One copy of the values, by design (v1). */
double Wire__subscription_stream(double chan_id) {
    char nm[64];
    snprintf(nm, sizeof(nm), "__sub_stream_%u", (unsigned)chan_id);
    double local = (double)yon_rt_stream_create(nm, 0, 8);
    if (local < 0.0) return -1.0;
    for (;;) {
        double v = yon_rt_stream_shm_await_blocking_f64(chan_id);
        if (v == (double)0xFFFFFFFFu || v == -1.0) break;
        yon_rt_stream_emit_f64(local, v);
    }
    yon_rt_stream_close((uint32_t)local);
    return local;
}

/* Subscription .stream for a place DTO: drain a completed shm channel whose
 * slots are n_bytes-wide place payloads, rebuild each in THIS process's heap
 * (yon_rt_section), and emit the local handle into a structurally closed local
 * stream. The wormhole's inbound half: content crosses, the object is born
 * anew here, the producer's handle never leaves its process. EOF is the
 * channel's structural close (await rc == -2), not a value sentinel. */
/* A 64-bit type root crosses a call as two exact 32-bit halves. */
static uint64_t yon_root_of_halves(double hi, double lo) {
    return ((uint64_t)(uint32_t)hi << 32) | (uint64_t)(uint32_t)lo;
}

/* The producers of this binary: the dispatch selector of each function that
 * returns a Wire<T>, the type root of T, and whether T is carried as frames
 * (anything but a number) or as numbers. A subscription is answered only
 * when the root the consumer awaits is the producer's own. */
#define YON_MAX_PRODUCERS 256u
static struct { uint32_t sel; uint64_t root; int framed; } g_producers[YON_MAX_PRODUCERS];
static uint32_t g_n_producers = 0;

void yon_rt_register_producer(double sel, double root_hi, double root_lo,
                              double framed) {
    if (g_n_producers >= YON_MAX_PRODUCERS) return;
    g_producers[g_n_producers].sel = (uint32_t)sel;
    g_producers[g_n_producers].root = yon_root_of_halves(root_hi, root_lo);
    g_producers[g_n_producers].framed = framed != 0.0;
    g_n_producers++;
}

static int yon_producer_find(uint32_t sel) {
    for (uint32_t i = 0; i < g_n_producers; i++)
        if (g_producers[i].sel == sel) return (int)i;
    return -1;
}

/* The answer of a subscription whose awaited type is not the producer's. */
#define YON_WIRE_TYPE_REFUSED (-3.0)

/* The consumer's end of the connection: a refused subscription is a declared
 * error, before any frame, never a stream of values of another type. */
double Wire__subscribed(double reply) {
    if (reply == YON_WIRE_TYPE_REFUSED) {
        yon_rt_refuse_with(YON_REFUSAL_SubscriptionRootsDiffer, 0, 0, 0);
    }
    return reply;
}

double Wire__subscription_stream_dto(double chan_id, double root_hi, double root_lo) {
    uint64_t expected = yon_root_of_halves(root_hi, root_lo);
    char nm[64];
    snprintf(nm, sizeof(nm), "__sub_stream_%u", (unsigned)chan_id);
    double local = (double)yon_rt_stream_create(nm, 0, 8);
    if (local < 0.0) return -1.0;
    int ch = yon_rt_shm_slot_of((uint32_t)chan_id);
    if (ch < 0) { yon_rt_stream_close((uint32_t)local); return -1.0; }
    ensure_init();
    yon_wire_buf_t msg = { 0 };
    for (;;) {
        int rc = yon_rt_stream_shm_recv_message(g_shm_stream_handles[ch], &msg);
        if (rc == -2) break;   /* EOF: the producer closed after its last value */
        double v;
        if (rc != 0
            || yon_rt_wire_decode(msg.p, msg.len, (uint32_t)yon_rt_space_current(), expected, &v) != 0) {
            /* a frame of another type, one that does not parse, or a channel
               cut short: a declared error, never a stream that silently ends */
            yon_rt_refuse_with(YON_REFUSAL_StreamValueNotRebuilt, 0, 0, 0);
        }
        yon_rt_stream_emit_f64(local, v);
    }
    yon_rt_wire_buf_free(&msg);
    yon_rt_stream_close((uint32_t)local);
    return local;
}
/* (the serve loop, spawn and registry live in the v2 section)     */
/* ============================================================== */
/* The generated binary provides __yon_dispatch(selector, a1..a4) -> result, a
 * switch over the package's public (non-internal) number functions (arity 0-4;
 * extra slots are ignored by lower-arity branches). The runtime owns the loop
 * and the process plumbing. */
extern double __yon_dispatch(double selector, double a1, double a2, double a3,
                             double a4);

/* argv is stashed at startup so the generated main can ask "am I a server?"
 * without threading argc/argv through the MLIR. */
static int    g_argc = 0;
static char **g_argv = NULL;
void yon_rt_set_args(int argc, char **argv) { g_argc = argc; g_argv = argv; }

/* Both glibc and macOS pass (argc, argv, envp) to ELF/Mach-O constructors:
 * capture them here so Args.count/get (and the /proc-less serve detection
 * fallback) work even though the generated MLIR main is () -> i32 and never
 * sees argc/argv. An explicit yon_rt_set_args later simply rewrites the
 * same data. */
__attribute__((constructor))
static void yon_rt_capture_args(int argc, char **argv, char **envp) {
    (void)envp;
    if (g_argc == 0 && argv) {
        g_argc = argc;
        g_argv = argv;
    }
    /* Fix the world instance at process start, before any Space is launched:
     * yon_rt_init runs only in programs that declare Spaces, and a server may
     * be forked before the first name is built. */
    (void)yon_rt_world_tag();
}

/* Process plumbing shared with the v2 section. */
#include <signal.h>
#include <sys/wait.h>

/* Single entry the generated main calls FIRST. If this process was launched
 * as a server (`--serve2 <SpaceName>`), run the v2 dispatch loop and exit —
 * never returning to the user main. Otherwise return immediately and let
 * main run normally. This keeps the generated MLIR to one call, with no
 * branching emitted by hand. */
int    yon_rt_should_serve2(char *out, size_t outsz);   /* fwd (v2, below) */
double yon_rt_rpc2_serve_loop(const char *space_name);  /* fwd (v2, below) */
void yon_rt_maybe_serve(void) {
    char nm[64];
    if (yon_rt_should_serve2(nm, sizeof(nm))) {
        yon_rt_rpc2_serve_loop(nm);
        exit(0);
    }
}




/* ============================================================== */
/* Idraulica v2 — actor-model RPC: named request mailbox +         */
/* private reply channels + PROCESS_SHARED mutex/cond wakeup       */
/* ============================================================== */
/* Design (docs/cross_package_design.md):
 *   1. Channel identity is the NOMINAL Space name within its world instance:
 *      /y<world>s_<Space> (yon_rt_ipc_name). Zero collisions by construction,
 *      also between two runs of one program; truncation+hash fallback only
 *      past the NAME_MAX budget.
 *   2. Server mux: ONE shared request queue per Space (multi-producer) +
 *      a PRIVATE reply channel per caller session (Erlang-mailbox style).
 *      The server stays single-threaded and sequential: no locks in the
 *      Space heap, deterministic transitions, serial arrow application.
 *      Head-of-line blocking is an accepted property of the model.
 *   3. Wakeup primitive: pthread_mutex_t + pthread_cond_t with
 *      PTHREAD_PROCESS_SHARED (portable Linux + macOS M1; sem_init
 *      pshared=1 is ENOSYS on macOS). Waits are TIMED slices with a
 *      liveness check, never unbounded — a dead peer cannot hang us, and
 *      we need no robust-mutex support (absent on macOS).
 *      The v1 `turn` token does not exist in this layer.
 *
 * Correlation: the request carries (session nonce, per-call seq). The
 * session nonce is 64-bit random (guards against PID recycling); the seq
 * disambiguates a late reply of a TIMED-OUT earlier call from the reply of
 * the current one (same session, same channel). A reply is accepted only
 * if both echo back.
 *
 * Timed waits use CLOCK_REALTIME absolute deadlines: portable to macOS,
 * where pthread_condattr_setclock(CLOCK_MONOTONIC) is unavailable. The
 * (accepted) caveat is sensitivity to wall-clock jumps; waits are short
 * slices, so the worst case is one early/late slice, re-checked. */

#include <pthread.h>
#include <time.h>
#include <errno.h>

#define YON_RPC2_REP_PREFIX  "/yon_reply_"
#define YON_RPC2_QUEUE_CAP   16u
#define YON_RPC2_MAGIC       0x52504332u      /* "RPC2" */
#define YON_RPC2_REP_MAGIC   0x52455032u      /* "REP2" */
#define YON_RPC2_VERSION     2u
#define YON_RPC2_SLICE_MS    100u             /* one timed-wait slice */
#define YON_RPC2_ENQ_TIMEOUT_MS 2000u         /* full-queue back-pressure cap */

/* Request slot (yon_rpc2_req_t): declared in yon_rt.h — fixed size, no
 * pointers, position-independent in SHM. */

/* Shared request mailbox: header + ring of request slots. */
typedef struct {
    uint32_t magic;            /* published LAST by the creator */
    uint32_t version;
    uint32_t epoch;            /* diagnostics; freshness = unlink+recreate */
    pid_t    server_pid;       /* liveness validation (kill(pid,0)/ESRCH) */
    pthread_mutex_t mu;        /* PROCESS_SHARED */
    pthread_cond_t  nonempty;  /* server waits here */
    pthread_cond_t  nonfull;   /* producers wait here (back-pressure) */
    uint32_t head, tail, count;
    uint32_t capacity;
    uint32_t closed;
    yon_rpc2_req_t slots[YON_RPC2_QUEUE_CAP];
} yon_rpc2_queue_t;

/* Private reply channel: single slot, owned by the caller session. */
typedef struct {
    uint32_t magic;
    uint32_t has_value;
    pthread_mutex_t mu;
    pthread_cond_t  filled;
    double   value;
    uint64_t nonce_echo;
    uint64_t seq_echo;
    uint32_t status;     /* YON_RPC2_ANSWERED, or why the server could not serve the call */
    int32_t  detail;     /* the reason of the kernel for that status (an errno), else 0 */
} yon_rpc2_reply_t;

/* the status of a reply: the call was served (its value is the answer), or the
 * server could not open the rings of the session (detail: the errno) */
#define YON_RPC2_ANSWERED          0u
#define YON_RPC2_RINGS_NOT_OPENED  1u

/* decision 1 fallback: nominal name (a stream of this world instance, the
 * Space's mailbox), truncation+fnv1a only past NAME_MAX. */
static void yon_rpc2_shm_name(char *out, size_t outsz, const char *name) {
    if (strlen(name) < 190) {
        yon_rt_ipc_name(out, outsz, 's', name);
        return;
    }
    uint32_t h = 2166136261u;
    for (const char *p = name; *p; p++) {
        h ^= (uint32_t)(unsigned char)*p;
        h *= 16777619u;
    }
    char cut[192];
    snprintf(cut, sizeof(cut), "%.160s_%08x", name, h);
    yon_rt_ipc_name(out, outsz, 's', cut);
}

static void yon_rpc2_deadline(struct timespec *ts, uint32_t ms) {
    clock_gettime(CLOCK_REALTIME, ts);
    ts->tv_sec  += (time_t)(ms / 1000u);
    ts->tv_nsec += (long)(ms % 1000u) * 1000000L;
    if (ts->tv_nsec >= 1000000000L) { ts->tv_sec++; ts->tv_nsec -= 1000000000L; }
}

static int yon_rpc2_past(const struct timespec *dl) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    return now.tv_sec > dl->tv_sec ||
           (now.tv_sec == dl->tv_sec && now.tv_nsec >= dl->tv_nsec);
}

/* Is a strictly earlier than b? Used to cap a fixed liveness slice at a
 * caller's (possibly much shorter) idle deadline. */
static int yon_rpc2_ts_earlier(const struct timespec *a, const struct timespec *b) {
    return a->tv_sec < b->tv_sec ||
           (a->tv_sec == b->tv_sec && a->tv_nsec < b->tv_nsec);
}

/* Liveness. Subtlety: a spawned server killed before we reap it is a
 * ZOMBIE of ours, and kill(zombie, 0) still returns 0 — kill-based liveness
 * is blind to zombies. So for our own children we ask waitpid(WNOHANG)
 * first: 0 = running; ==pid = it was a zombie (reaped here, dead);
 * ECHILD = not our child, fall back to kill(pid,0)/ESRCH. */
static int yon_rpc2_pid_alive(pid_t p) {
    if (p <= 0) return 1;  /* unknown yet: give the benefit of the doubt */
    int st;
    pid_t w = waitpid(p, &st, WNOHANG);
    if (w == p) return 0;              /* our zombie: reaped now — dead */
    if (w == 0) return 1;              /* our child, still running */
    return kill(p, 0) == 0 || errno != ESRCH;
}

/* Bounded mutex acquisition: trylock + 1ms sleeps until the deadline.
 * Rationale (decision 3): a peer can die WHILE HOLDING a PROCESS_SHARED
 * mutex; robust mutexes are absent on macOS, so an unbounded
 * pthread_mutex_lock could hang forever. Every lock in this layer is
 * bounded; a timeout is treated as a dead/corrupt channel, never spun on.
 * 0 = locked, -1 = timeout. */
static int yon_rpc2_lock_timed(pthread_mutex_t *mu, uint32_t timeout_ms) {
    struct timespec dl;
    yon_rpc2_deadline(&dl, timeout_ms);
    for (;;) {
        int rc = pthread_mutex_trylock(mu);
        if (rc == 0) return 0;
        if (rc != EBUSY) return -1;          /* invalid/corrupt mutex */
        if (yon_rpc2_past(&dl)) return -1;
        usleep(1000);
    }
}
#define YON_RPC2_LOCK_MS 2000u               /* lock-acquisition budget */

static int yon_rpc2_sync_init(pthread_mutex_t *mu,
                              pthread_cond_t *c1, pthread_cond_t *c2) {
    pthread_mutexattr_t ma;
    pthread_condattr_t  ca;
    if (pthread_mutexattr_init(&ma) != 0) return -1;
    pthread_mutexattr_setpshared(&ma, PTHREAD_PROCESS_SHARED);
    int rc = pthread_mutex_init(mu, &ma);
    pthread_mutexattr_destroy(&ma);
    if (rc != 0) return -1;
    if (pthread_condattr_init(&ca) != 0) return -1;
    pthread_condattr_setpshared(&ca, PTHREAD_PROCESS_SHARED);
    if (c1) rc |= pthread_cond_init(c1, &ca);
    if (c2) rc |= pthread_cond_init(c2, &ca);
    pthread_condattr_destroy(&ca);
    return rc == 0 ? 0 : -1;
}

/* Map an shm region of `size` bytes by name. O_CREAT|O_EXCL decides ONE
 * initializer even when several processes race to create; the losers attach
 * and wait for the published magic. *out_created reports the winner. */
static void *yon_rpc2_map(const char *shm_name, size_t size, int *out_created) {
    int created = 1;
    int fd = shm_open(shm_name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) {
        if (errno != EEXIST) return NULL;
        created = 0;
        fd = shm_open(shm_name, O_RDWR, 0600);
        if (fd < 0) return NULL;
        struct stat st;
        for (int i = 0; i < 5000; i++) {           /* creator may still size it */
            if (fstat(fd, &st) == 0 && (size_t)st.st_size >= size) break;
            usleep(1000);
        }
        if (fstat(fd, &st) != 0 || (size_t)st.st_size < size) {
            close(fd);
            return NULL;
        }
    } else if (ftruncate(fd, (off_t)size) < 0) {
        close(fd);
        shm_unlink(shm_name);
        return NULL;
    } else {
        yon_rt_world_register(shm_name);
    }
    void *r = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);  /* the mapping persists */
    if (r == MAP_FAILED) return NULL;
    if (out_created) *out_created = created;
    return r;
}

/* Map (create or attach) the mailbox of a Space. The creator initializes
 * with the given epoch and publishes the magic LAST; attachers wait for it.
 * out_created reports who won the O_EXCL creation race. */
static yon_rpc2_queue_t *yon_rpc2_queue_map_init(const char *space_name,
                                                 uint32_t epoch_hint,
                                                 int *out_created) {
    char nm[256];
    yon_rpc2_shm_name(nm, sizeof(nm), space_name);
    int created = 0;
    yon_rpc2_queue_t *q =
        (yon_rpc2_queue_t *)yon_rpc2_map(nm, sizeof(yon_rpc2_queue_t), &created);
    if (!q) return NULL;
    if (created) {
        /* region is zero-filled by ftruncate; init sync, publish magic LAST */
        q->version  = YON_RPC2_VERSION;
        q->epoch    = epoch_hint;
        q->capacity = YON_RPC2_QUEUE_CAP;
        if (yon_rpc2_sync_init(&q->mu, &q->nonempty, &q->nonfull) != 0) {
            munmap(q, sizeof(*q));
            shm_unlink(nm);
            return NULL;
        }
        __atomic_store_n(&q->magic, YON_RPC2_MAGIC, __ATOMIC_SEQ_CST);
    } else {
        int ok = 0;
        for (int i = 0; i < 5000; i++) {
            if (__atomic_load_n(&q->magic, __ATOMIC_SEQ_CST) == YON_RPC2_MAGIC) {
                ok = 1;
                break;
            }
            usleep(1000);
        }
        if (!ok) { munmap(q, sizeof(*q)); return NULL; }
    }
    if (out_created) *out_created = created;
    return q;
}

/* Open (create or attach) the request mailbox of a Space by NAME.
 * as_server=1 also claims server_pid for liveness validation. */
void *yon_rt_rpc2_queue_open(const char *space_name, int as_server) {
    yon_rpc2_queue_t *q = yon_rpc2_queue_map_init(space_name, 0, NULL);
    if (!q) return NULL;
    if (as_server) {
        if (yon_rpc2_lock_timed(&q->mu, YON_RPC2_LOCK_MS) != 0) {
            /* a predecessor died HOLDING the mutex: NEVER re-init in place
             * (decision 3). Surrender the object: unlink the name and
             * recreate virgin, epoch advanced. Stragglers' mappings of the
             * orphaned object stay valid; they recover by name. */
            char nm[256];
            yon_rpc2_shm_name(nm, sizeof(nm), space_name);
            uint32_t e_old = q->epoch;
            munmap(q, sizeof(*q));
            shm_unlink(nm);
            q = yon_rpc2_queue_map_init(space_name, e_old + 1, NULL);
            if (!q) return NULL;
            if (yon_rpc2_lock_timed(&q->mu, YON_RPC2_LOCK_MS) != 0) {
                munmap(q, sizeof(*q));
                return NULL;
            }
        }
        q->server_pid = getpid();
        pthread_mutex_unlock(&q->mu);
    }
    return q;
}

/* Diagnostic: current epoch of a mapped mailbox. */
uint32_t yon_rt_rpc2_queue_epoch(void *qh) {
    return qh ? ((yon_rpc2_queue_t *)qh)->epoch : 0u;
}

void yon_rt_rpc2_queue_close(void *qh) {
    if (qh) munmap(qh, sizeof(yon_rpc2_queue_t));
}

int yon_rt_rpc2_queue_unlink(const char *space_name) {
    char nm[256];
    yon_rpc2_shm_name(nm, sizeof(nm), space_name);
    return shm_unlink(nm);
}

/* Producer side: enqueue one request, back-pressuring on a full queue with
 * timed slices + liveness check. 0 on success, -1 on timeout/dead server. */
static int yon_rpc2_enqueue(yon_rpc2_queue_t *q, const yon_rpc2_req_t *req,
                            uint32_t timeout_ms) {
    if (!q) return -1;
    struct timespec dl;
    yon_rpc2_deadline(&dl, timeout_ms);
    if (yon_rpc2_lock_timed(&q->mu, timeout_ms) != 0) return -1;
    while (q->count >= q->capacity) {
        struct timespec slice;
        yon_rpc2_deadline(&slice, YON_RPC2_SLICE_MS);
        pthread_cond_timedwait(&q->nonfull, &q->mu, &slice);
        if (q->count < q->capacity) break;
        if (yon_rpc2_past(&dl) ||
            (q->server_pid != 0 && !yon_rpc2_pid_alive(q->server_pid))) {
            pthread_mutex_unlock(&q->mu);
            return -1;
        }
    }
    q->slots[q->tail] = *req;
    q->tail = (q->tail + 1) % q->capacity;
    q->count++;
    pthread_cond_signal(&q->nonempty);
    pthread_mutex_unlock(&q->mu);
    return 0;
}

/* Server side: block (timed slices) for one request. Returns argc >= 0, or
 * -1 on idle timeout (the existing idle-death policy of the serve loop). */
int yon_rt_rpc2_take(void *qh, yon_rpc2_req_t *out, uint32_t idle_ms) {
    yon_rpc2_queue_t *q = (yon_rpc2_queue_t *)qh;
    if (!q || !out) return -1;
    struct timespec dl;
    yon_rpc2_deadline(&dl, idle_ms);
    if (yon_rpc2_lock_timed(&q->mu, YON_RPC2_LOCK_MS) != 0) return -1;
    while (q->count == 0) {
        struct timespec slice;
        yon_rpc2_deadline(&slice, YON_RPC2_SLICE_MS);
        /* Cap the 100ms liveness slice at the caller's idle deadline: the spawn
         * collect passes idle_ms=2 (and 0 for the final drain), and must return
         * in ~idle_ms, not block a whole slice. Without this, two idle takes per
         * collect burned 2x100ms of fixed overhead on every spawn. For a large
         * idle_ms (the RPC serve loop) dl is far off, so the slice stands and
         * liveness is still re-checked every 100ms. */
        if (yon_rpc2_ts_earlier(&dl, &slice)) slice = dl;
        pthread_cond_timedwait(&q->nonempty, &q->mu, &slice);
        if (q->count > 0) break;
        if (yon_rpc2_past(&dl)) {
            pthread_mutex_unlock(&q->mu);
            return -1;
        }
    }
    *out = q->slots[q->head];
    q->head = (q->head + 1) % q->capacity;
    q->count--;
    pthread_cond_signal(&q->nonfull);
    pthread_mutex_unlock(&q->mu);
    return (int)out->argc;
}

/* Server side: write the result into the caller's PRIVATE reply channel,
 * named in the request itself. A missing channel means the caller is gone:
 * the request is dropped (-1), the server moves on. */
static int yon_rpc2_reply_status(const yon_rpc2_req_t *req, double result,
                                 uint32_t status, int32_t detail);
int yon_rt_rpc2_reply(const yon_rpc2_req_t *req, double result) {
    return yon_rpc2_reply_status(req, result, YON_RPC2_ANSWERED, 0);
}

static int yon_rpc2_reply_status(const yon_rpc2_req_t *req, double result,
                                 uint32_t status, int32_t detail) {
    if (!req || !req->reply_name[0]) return -1;
    int fd = shm_open(req->reply_name, O_RDWR, 0600);
    if (fd < 0) return -1;
    yon_rpc2_reply_t *rep = (yon_rpc2_reply_t *)
        mmap(NULL, sizeof(yon_rpc2_reply_t), PROT_READ | PROT_WRITE,
             MAP_SHARED, fd, 0);
    close(fd);
    if (rep == MAP_FAILED) return -1;
    if (__atomic_load_n(&rep->magic, __ATOMIC_SEQ_CST) != YON_RPC2_REP_MAGIC) {
        munmap(rep, sizeof(*rep));
        return -1;
    }
    if (yon_rpc2_lock_timed(&rep->mu, YON_RPC2_LOCK_MS) != 0) {
        munmap(rep, sizeof(*rep));
        return -1;                            /* caller-side corrupt: drop */
    }
    rep->value      = result;
    rep->nonce_echo = req->nonce;
    rep->seq_echo   = req->seq;
    rep->status     = status;
    rep->detail     = detail;
    rep->has_value  = 1;
    pthread_cond_signal(&rep->filled);
    pthread_mutex_unlock(&rep->mu);
    munmap(rep, sizeof(*rep));
    return 0;
}

/* ---- caller session: one nonce + one private reply channel per Space ---- */

static uint64_t yon_rpc2_random64(void) {
    uint64_t n = 0;
    FILE *f = fopen("/dev/urandom", "rb");
    if (f) {
        size_t got = fread(&n, 1, sizeof(n), f);
        fclose(f);
        if (got == sizeof(n) && n != 0) return n;
    }
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    n = ((uint64_t)ts.tv_sec * 1000000007ull) ^
        ((uint64_t)ts.tv_nsec << 17) ^
        ((uint64_t)getpid() * 2654435761ull);
    return n ? n : 1u;
}

typedef struct {
    char              space[64];
    pid_t             owner;        /* fork-safety: sessions do NOT survive fork */
    uint64_t          nonce;
    uint64_t          seq;          /* per-call, monotonic in the session */
    char              reply_name[128];
    yon_rpc2_reply_t *rep;
    yon_rpc2_queue_t *q;
    int               rings;        /* the session's argument and result rings are open */
    int               described;    /* the server has compared the description of the session */
    uint32_t          status;       /* the status of the last reply (YON_RPC2_ANSWERED, ...) */
    int32_t           detail;       /* and its reason */
} yon_rpc2_session_t;

#define YON_RPC2_MAX_SESSIONS 16
static yon_rpc2_session_t g_rpc2_sessions[YON_RPC2_MAX_SESSIONS];
static uint32_t g_rpc2_n_sessions = 0;

/* (Re)arm a session's identity: fresh nonce, fresh PRIVATE reply channel.
 * Used on first contact and after a fork (the child inherits the parent's
 * session table and reply mapping — sharing them would cross the replies of
 * two processes on one channel, so the child must mint its own). */
static void yon_rpc2_unlink_own_replies(void) {
    for (uint32_t i = 0; i < g_rpc2_n_sessions; i++) {
        yon_rpc2_session_t *s = &g_rpc2_sessions[i];
        if (s->owner != getpid()) continue;
        if (s->reply_name[0])
            shm_unlink(s->reply_name);   /* our PRIVATE channel: remove it */
        /* A mailbox WE created for a Space no server ever claimed
         * (server_pid still 0) is garbage: remove the name too. A claimed
         * mailbox belongs to its server, which unlinks it on shutdown. */
        if (s->q && s->q->server_pid == 0)
            yon_rt_rpc2_queue_unlink(s->space);
    }
}
static int g_rpc2_cleanup_registered = 0;

static int yon_rpc2_session_arm(yon_rpc2_session_t *s, const char *space) {
    s->owner = getpid();
    s->seq   = 0;
    s->described = 0;
    s->nonce = yon_rpc2_random64();
    /* macOS caps shm names at 31 characters (PSHMNAMLEN, slash included):
     * the world prefix "/y<tag>r_" (8) + 8 chars of Space + "_" + 12 hex of
     * nonce = max 29.
     * The name is only a unique rendezvous: CORRELATION uses the FULL
     * 64-bit nonce inside the payload (nonce_echo). */
    char rn[64];
    snprintf(rn, sizeof(rn), "%.8s_%012llx",
             space, (unsigned long long)(s->nonce & 0xFFFFFFFFFFFFull));
    yon_rt_ipc_name(s->reply_name, sizeof(s->reply_name), 'r', rn);
    int created = 0;
    s->rep = (yon_rpc2_reply_t *)
        yon_rpc2_map(s->reply_name, sizeof(yon_rpc2_reply_t), &created);
    if (!s->rep) return -1;
    if (created) {
        if (yon_rpc2_sync_init(&s->rep->mu, &s->rep->filled, NULL) != 0) {
            munmap(s->rep, sizeof(*s->rep));
            shm_unlink(s->reply_name);
            s->rep = NULL;
            return -1;
        }
        __atomic_store_n(&s->rep->magic, YON_RPC2_REP_MAGIC, __ATOMIC_SEQ_CST);
    }
    if (!g_rpc2_cleanup_registered) {
        atexit(yon_rpc2_unlink_own_replies);
        g_rpc2_cleanup_registered = 1;
    }
    return 0;
}

static yon_rpc2_session_t *yon_rpc2_session(const char *space) {
    for (uint32_t i = 0; i < g_rpc2_n_sessions; i++)
        if (strcmp(g_rpc2_sessions[i].space, space) == 0) {
            yon_rpc2_session_t *s = &g_rpc2_sessions[i];
            if (s->owner != getpid()) {
                /* we are a fork child: drop OUR VIEW of the parent's reply
                 * channel (the parent's mapping is untouched) and mint a
                 * fresh identity. The mailbox mapping stays: it is the
                 * shared multi-producer queue, valid across fork. */
                if (s->rep) munmap(s->rep, sizeof(*s->rep));
                s->rep = NULL;
                if (yon_rpc2_session_arm(s, space) != 0) return NULL;
            }
            return s;
        }
    if (g_rpc2_n_sessions >= YON_RPC2_MAX_SESSIONS) return NULL;
    yon_rpc2_session_t *s = &g_rpc2_sessions[g_rpc2_n_sessions];
    memset(s, 0, sizeof(*s));
    snprintf(s->space, sizeof(s->space), "%.63s", space);
    if (yon_rpc2_session_arm(s, space) != 0) return NULL;
    /* attach the mailbox (create if first: the later-spawned server attaches
     * to the same region — same convention as v1). */
    s->q = (yon_rpc2_queue_t *)yon_rt_rpc2_queue_open(space, 0);
    if (!s->q) {
        munmap(s->rep, sizeof(*s->rep));
        shm_unlink(s->reply_name);
        s->rep = NULL;
        return NULL;
    }
    g_rpc2_n_sessions++;
    return s;
}

/* ─── spawn { } collection primitive (step 4a) ──────────────────────────
 * See the header for the contract. Reuses the v2 PROCESS_SHARED queue
 * (yon_rpc2_queue_t) as the N-producers -> 1-consumer collection channel:
 * the parent is the consumer, the forked children are the producers. The
 * deadlock between the bounded (16-slot) queue and the join is avoided by
 * interleaving take() with a non-blocking WNOHANG reap in the parent, so the
 * parent is always draining and producers never block forever.
 *
 * Limit: a promoted value is one f64 (args[0]); rich types (strings, nested
 * places) will route through the DTO serialize path in a later step and are
 * not handled here. */
#define YON_SPAWN_MAX 64
typedef struct {
    int    role;          /* 0 = parent, 1 = child */
    int    index;         /* child index 0..n-1 (child only) */
    int    n;             /* replica count */
    void  *q;             /* yon_rpc2_queue_t* shared collection channel */
    char   name[96];      /* unique channel name */
    pid_t  pids[256];     /* parent only */
    int    n_spawned;     /* parent only */
    int    in_use;        /* pool slot occupancy */
} yon_spawn_ctx_t;

/* Pool of spawn contexts (was one calloc per spawn_open). The parent claims a
 * slot before fork; children inherit the copy. close() clears in_use.
 * YON_SPAWN_MAX is (identically) re-defined further below next to the id table. */
static yon_spawn_ctx_t g_spawn_pool[YON_SPAWN_MAX];

static unsigned g_yon_spawn_counter = 0u;

void *yon_rt_spawn_open(double n_replicas_f64) {
    int n = (int)n_replicas_f64;
    if (n <= 0) n = 1;
    if (n > 256) {
        fprintf(stderr, "[YON-RT spawn] n=%d exceeds max 256, clamping\n", n);
        n = 256;
    }
    int pslot = -1;
    for (int i = 0; i < YON_SPAWN_MAX; i++)
        if (!g_spawn_pool[i].in_use) { pslot = i; break; }
    if (pslot < 0) {
        fprintf(stderr, "[YON-RT spawn] context pool exhausted\n");
        return NULL;
    }
    yon_spawn_ctx_t *ctx = &g_spawn_pool[pslot];
    memset(ctx, 0, sizeof(*ctx));
    ctx->in_use = 1;
    ctx->n = n;
    /* macOS caps POSIX shm names at 31 chars (PSHMNAMLEN, slash included).
     * yon_rpc2_queue_map_init prepends "/y<world>s_" (8), leaving 23 for this
     * name. A longer name makes shm_open fail before fork on Darwin, and the
     * parent would fold an invalid stream (hang). Hex bounds the width:
     * pid <= 6 hex (PID_MAX), counter <= 8 hex (u32) => "sc_%x_%x" is
     * <= 18 chars, total <= 26. The reply_name cap follows the same rule. */
    snprintf(ctx->name, sizeof(ctx->name), "sc_%x_%x",
             (unsigned)getpid(), g_yon_spawn_counter++);
    /* Parent is the consumer: create and claim the queue BEFORE forking so the
     * children inherit the same PROCESS_SHARED mapping. */
    int created = 0;
    yon_rpc2_queue_t *q = yon_rpc2_queue_map_init(ctx->name, 0u, &created);
    if (!q) { ctx->in_use = 0; return NULL; }
    q->server_pid = (uint64_t)getpid();   /* children check parent liveness */
    ctx->q = q;
    for (int i = 0; i < n; i++) {
        char idx[16];
        snprintf(idx, sizeof(idx), "%d", i);
        setenv("YON_SPAWN_INDEX", idx, 1);   /* keep yon_rt_spawn_index() working */
        pid_t pid = fork();
        if (pid < 0) { perror("[YON-RT spawn] fork failed"); break; }
        if (pid == 0) {
            ctx->role = 1;   /* this is a post-fork private copy */
            ctx->index = i;
            return ctx;
        }
        ctx->pids[ctx->n_spawned++] = pid;
    }
    unsetenv("YON_SPAWN_INDEX");
    ctx->role = 0;
    return ctx;
}

double yon_rt_spawn_role(void *h) {
    yon_spawn_ctx_t *c = (yon_spawn_ctx_t *)h;
    return c ? (double)c->role : 0.0;
}

double yon_rt_spawn_index_of(void *h) {
    yon_spawn_ctx_t *c = (yon_spawn_ctx_t *)h;
    return c ? (double)c->index : -1.0;
}

void yon_rt_spawn_promote(void *h, double value) {
    yon_spawn_ctx_t *c = (yon_spawn_ctx_t *)h;
    if (!c || !c->q) return;
    yon_rpc2_req_t r;
    memset(&r, 0, sizeof(r));
    r.argc = 1u;
    r.args[0] = value;
    /* Generous timeout: the parent drains continuously, so back-pressure on
     * the 16-slot queue clears quickly. -1 (value dropped, loud) only if the
     * parent has died. */
    if (yon_rpc2_enqueue((yon_rpc2_queue_t *)c->q, &r, 10000u) != 0)
        fprintf(stderr, "[YON-RT spawn] promote dropped (parent gone?)\n");
}

void yon_rt_spawn_child_exit(void *h) {
    (void)h;
    _exit(0);   /* do NOT run the parent's continuation */
}

int yon_rt_spawn_join_collect(void *h, double *out, int cap) {
    yon_spawn_ctx_t *c = (yon_spawn_ctx_t *)h;
    if (!c || c->role != 0) return 0;
    int got = 0, reaped = 0;
    for (;;) {
        yon_rpc2_req_t r;
        int rc = yon_rt_rpc2_take(c->q, &r, 2u);   /* short idle slice */
        if (rc >= 0) {
            if (got < cap) out[got] = r.args[0];
            got++;
            continue;   /* keep draining while values are flowing */
        }
        /* Queue idle: reap any children that have exited (non-blocking). */
        for (int i = 0; i < c->n_spawned; i++) {
            if (c->pids[i] > 0) {
                int st = 0;
                if (waitpid(c->pids[i], &st, WNOHANG) == c->pids[i]) {
                    c->pids[i] = -1;
                    reaped++;
                }
            }
        }
        if (reaped >= c->n_spawned) {
            /* All children have exited: every value they will ever push is
             * already enqueued. Drain whatever remains, then stop. */
            int rc2 = yon_rt_rpc2_take(c->q, &r, 0u);
            if (rc2 >= 0) { if (got < cap) out[got] = r.args[0]; got++; continue; }
            break;
        }
    }
    return got;
}

void yon_rt_spawn_close(void *h) {
    yon_spawn_ctx_t *c = (yon_spawn_ctx_t *)h;
    if (!c) return;
    if (c->role == 0 && c->q) {
        yon_rt_rpc2_queue_close(c->q);
        yon_rt_rpc2_queue_unlink(c->name);
    }
    c->in_use = 0;
}

/* Parent bridge: drain+reap (same interleave as join_collect) but emit each
 * collected value directly into a fresh stream, then close it; returns the
 * stream id as f64. This is what the spawn expression evaluates to. Draining
 * straight into the stream avoids an intermediate buffer of unknown size. */
double yon_rt_spawn_join_stream(void *h) {
    yon_spawn_ctx_t *c = (yon_spawn_ctx_t *)h;
    if (!c || c->role != 0) return -1.0;
    double sid_f = yon_rt_stream_make_f64(0.0);   /* default heap */
    uint32_t sid = (uint32_t)sid_f;
    int reaped = 0;
    for (;;) {
        yon_rpc2_req_t r;
        int rc = yon_rt_rpc2_take(c->q, &r, 2u);
        if (rc >= 0) { double v = r.args[0]; yon_rt_stream_emit(sid, &v); continue; }
        for (int i = 0; i < c->n_spawned; i++) {
            if (c->pids[i] > 0) {
                int st = 0;
                if (waitpid(c->pids[i], &st, WNOHANG) == c->pids[i]) {
                    c->pids[i] = -1;
                    reaped++;
                }
            }
        }
        if (reaped >= c->n_spawned) {
            int rc2 = yon_rt_rpc2_take(c->q, &r, 0u);
            if (rc2 >= 0) { double v = r.args[0]; yon_rt_stream_emit(sid, &v); continue; }
            break;
        }
    }
    yon_rt_stream_close(sid);
    return sid_f;
}

/* ─── f64 id-based facade for the Core lowering ──────────────────────────
 * The Core layer traffics in f64, so a raw ctx pointer cannot ride through it.
 * Instead Spawn__open registers the ctx in a small fixed table and returns a
 * session id. fork() copies the table, so a child and the parent resolve the
 * same id to their own ctx copy. Names match the externs in emit_mlir, exactly
 * like the Stream__ wrappers below. */
#define YON_SPAWN_MAX 64
static yon_spawn_ctx_t *g_yon_spawn_tab[YON_SPAWN_MAX];

static yon_spawn_ctx_t *yon_spawn_by_id(double id_f) {
    int id = (int)id_f;
    if (id < 0 || id >= YON_SPAWN_MAX) return NULL;
    return g_yon_spawn_tab[id];
}

double Spawn__open(double n) {
    void *ctx = yon_rt_spawn_open(n);
    if (!ctx) return -1.0;
    int id = -1;
    for (int i = 0; i < YON_SPAWN_MAX; i++)
        if (!g_yon_spawn_tab[i]) { id = i; break; }  /* deterministic: same pre/post fork */
    if (id < 0) { yon_rt_spawn_close(ctx); return -1.0; }
    g_yon_spawn_tab[id] = (yon_spawn_ctx_t *)ctx;
    return (double)id;
}

double Spawn__role(double id)  { return yon_rt_spawn_role(yon_spawn_by_id(id)); }
double Spawn__index(double id) { return yon_rt_spawn_index_of(yon_spawn_by_id(id)); }
double Spawn__promote(double id, double v) { yon_rt_spawn_promote(yon_spawn_by_id(id), v); return 0.0; }
double Spawn__child_exit(double id) { yon_rt_spawn_child_exit(yon_spawn_by_id(id)); return 0.0; /* unreachable */ }
double Spawn__join_stream(double id) {
    yon_spawn_ctx_t *c = yon_spawn_by_id(id);
    double sid = yon_rt_spawn_join_stream(c);
    int i = (int)id;
    if (i >= 0 && i < YON_SPAWN_MAX) { yon_rt_spawn_close(c); g_yon_spawn_tab[i] = NULL; }
    return sid;
}

/* Caller side, the v2 core: enqueue the request in the Space's NAMED mailbox,
 * then wait on the private reply channel. -777.0 = unreachable/failed (the
 * language layer turns the sentinel into a clear English error; the in-band
 * sentinel itself is scheduled to become a framed status in a later layer). */
static double rpc2_call(const char *space_name, double selector,
                        double argc, const double *args,
                        uint32_t reply_timeout_ms,
                        void (*after_enqueue)(void *), void *ctx);

double yon_rt_rpc2_call_named(const char *space_name, double selector,
                              double argc, const double *args,
                              uint32_t reply_timeout_ms) {
    return rpc2_call(space_name, selector, argc, args, reply_timeout_ms, NULL, NULL);
}

/* One call: the request enqueued, then after_enqueue (a typed call sends its
 * framed arguments there, while the server reads them), then the reply. */
static double rpc2_call(const char *space_name, double selector,
                        double argc, const double *args,
                        uint32_t reply_timeout_ms,
                        void (*after_enqueue)(void *), void *ctx) {
    yon_rpc2_session_t *s = yon_rpc2_session(space_name);
    if (!s || !s->q || !s->rep) return -777.0;
    yon_rpc2_req_t req;
    memset(&req, 0, sizeof(req));
    s->status = YON_RPC2_ANSWERED;
    s->detail = 0;
    s->seq++;
    req.nonce    = s->nonce;
    req.seq      = s->seq;
    snprintf(req.reply_name, sizeof(req.reply_name), "%s", s->reply_name);
    req.selector = (uint32_t)selector;
    req.argc     = (uint32_t)argc;
    for (uint32_t i = 0; i < req.argc && i < 8u; i++) req.args[i] = args[i];

    if (yon_rpc2_enqueue(s->q, &req, YON_RPC2_ENQ_TIMEOUT_MS) != 0)
        return -777.0;
    if (after_enqueue) after_enqueue(ctx);

    struct timespec dl;
    yon_rpc2_deadline(&dl, reply_timeout_ms);
    if (yon_rpc2_lock_timed(&s->rep->mu, YON_RPC2_LOCK_MS) != 0)
        return -777.0;                        /* our own channel corrupt */
    for (;;) {
        if (s->rep->has_value) {
            /* correlation check: accept only OUR call's reply; a late reply
             * of a timed-out earlier call is consumed and discarded. */
            if (s->rep->nonce_echo == s->nonce && s->rep->seq_echo == s->seq) {
                double v = s->rep->value;
                s->status = s->rep->status;
                s->detail = s->rep->detail;
                s->rep->has_value = 0;
                pthread_mutex_unlock(&s->rep->mu);
                return v;
            }
            s->rep->has_value = 0;  /* stale: drop and keep waiting */
        }
        struct timespec slice;
        yon_rpc2_deadline(&slice, YON_RPC2_SLICE_MS);
        pthread_cond_timedwait(&s->rep->filled, &s->rep->mu, &slice);
        if (s->rep->has_value) continue;
        if (yon_rpc2_past(&dl)) break;
        pid_t srv = s->q->server_pid;  /* hint read; exactness not required */
        if (srv != 0 && !yon_rpc2_pid_alive(srv)) break;
    }
    pthread_mutex_unlock(&s->rep->mu);
    return -777.0;
}

#define YON_RPC2_TYPED 0x100u   /* argc of a typed request: this flag | the framed count */
#define YON_RPC2_DESCRIBE 0xFFFFFFFEu   /* reserved selector: the description of a session */
static void rpc2_serve_typed(const yon_rpc2_req_t *req);
static void rpc2_serve_description(const yon_rpc2_req_t *req);

/* ---- Strato 1: serve loop, name-keyed spawn/lifecycle, named invoke ---- */

/* Server dispatch loop over the v2 mailbox. Idle death after 60s of silence
 * (same policy as v1); reserved selector 0 = protocol shutdown. On both exit
 * paths the server unlinks ITS OWN mailbox: the next first contact recreates
 * a virgin channel (the epoch hygiene Strato 3 builds on). */
double yon_rt_rpc2_serve_loop(const char *space_name) {
    void *q = yon_rt_rpc2_queue_open(space_name, 1);
    if (!q) return -1.0;
    for (;;) {
        yon_rpc2_req_t req;
        int argc = yon_rt_rpc2_take(q, &req, 60000);
        if (argc < 0) break;                        /* idle: peer gone */
        if (req.selector == 0u) {                   /* protocol shutdown */
            yon_rt_rpc2_reply(&req, 0.0);
            break;
        }
        if (req.selector == 0xFFFFFFFFu) {
            /* SUBSCRIPTION (reserved selector): args = (producer_selector,
             * channel_id). Run the producer via the dispatch, obtaining the
             * local stream it returned; drain it (the structural-close
             * sentinel ends the drain); forward each value over the shm
             * channel with back-pressure; close the write side. Synchronous
             * in the loop, by design (v1): producers terminate. */
            double producer_sel = req.args[0];
            double chan_id = req.args[1];
            uint64_t awaited = yon_root_of_halves(req.args[2], req.args[3]);
            int pi = yon_producer_find((uint32_t)producer_sel);
            if (pi < 0 || g_producers[pi].root != awaited) {
                fprintf(stderr,
                        "error: wire: a subscription awaits type root %016llx, "
                        "and this producer's element has %016llx: refused\n",
                        (unsigned long long)awaited,
                        (unsigned long long)(pi < 0 ? 0 : g_producers[pi].root));
                yon_rt_rpc2_reply(&req, YON_WIRE_TYPE_REFUSED);
                continue;
            }
            int framed = g_producers[pi].framed;   /* 0 = numbers on the slot ring;
                                                        1 = frames on the byte ring */
            double attach = !framed
                ? yon_rt_stream_shm_open_f64(chan_id, 0.0)              /* scalar slot ring */
                : yon_rt_stream_shm_open_sized_f64(chan_id, 0.0, 0.0); /* byte ring attach */
            double local_sid = __yon_dispatch(producer_sel, 0.0, 0.0, 0.0, 0.0);
            /* the subscription is accepted before the values flow: a message
               larger than the ring needs the consumer draining while it is
               sent */
            yon_rt_rpc2_reply(&req, 0.0);
            if (attach >= 0.0 && local_sid >= 0.0) {
                int ch = yon_rt_shm_slot_of((uint32_t)chan_id);
                yon_wire_buf_t msg = { 0 };
                for (;;) {
                    double v = yon_rt_stream_await_f64(local_sid);
                    if (v == (double)0xFFFFFFFFu) break;
                    if (v == -1.0) break;  /* open-but-empty: producer misdeclared */
                    if (!framed) {
                        yon_rt_stream_shm_produce_f64(attach, v); /* scalar: unchanged */
                        continue;
                    }
                    if (ch < 0) break;
                    /* the value's frame, sent in pieces; a value that cannot
                     * be encoded sends a frame of no type, which the consumer
                     * refuses with a declared error instead of seeing a stream
                     * that ends early */
                    if (yon_rt_wire_encode(&msg, g_producers[pi].root, v) != 0) {
                        uint8_t none[YON_WIRE_HDR_BYTES] = { 0 };
                        yon_rt_stream_shm_send_message(g_shm_stream_handles[ch],
                                                       none, sizeof none);
                        break;
                    }
                    if (yon_rt_stream_shm_send_message(g_shm_stream_handles[ch],
                                                       msg.p, msg.len) != 0)
                        break;
                }
                yon_rt_wire_buf_free(&msg);
                yon_rt_stream_shm_close_write_f64(attach);
            }
            /* the subscription is over for the server: its handle of the
               channel goes, the consumer still holds the channel */
            yon_shm_stream_release_id((uint32_t)chan_id);
            continue;
        }
        if (req.selector == YON_RPC2_DESCRIBE) {
            rpc2_serve_description(&req);
            continue;
        }
        if (req.argc & YON_RPC2_TYPED) {
            rpc2_serve_typed(&req);
            continue;
        }
        double r = __yon_dispatch((double)req.selector,
                                  req.args[0], req.args[1],
                                  req.args[2], req.args[3]);
        yon_rt_rpc2_reply(&req, r);
    }
    yon_rt_rpc2_queue_close(q);
    yon_rt_rpc2_queue_unlink(space_name);
    return 0.0;
}

/* Name-keyed server registry: binary path + spawned pid per Space. */
typedef struct {
    char  space[64];
    char  path[256];
    pid_t pid;        /* 0 = not spawned by us */
} yon_rpc2_srv_t;

static yon_rpc2_srv_t g_rpc2_srv[YON_RPC2_MAX_SESSIONS];
static uint32_t g_rpc2_n_srv = 0;

static yon_rpc2_srv_t *yon_rpc2_srv_slot(const char *space, int create) {
    for (uint32_t i = 0; i < g_rpc2_n_srv; i++)
        if (strcmp(g_rpc2_srv[i].space, space) == 0) return &g_rpc2_srv[i];
    if (!create || g_rpc2_n_srv >= YON_RPC2_MAX_SESSIONS) return NULL;
    yon_rpc2_srv_t *s = &g_rpc2_srv[g_rpc2_n_srv++];
    memset(s, 0, sizeof(*s));
    snprintf(s->space, sizeof(s->space), "%.63s", space);
    return s;
}

/* Same YON_SRV_DIR override semantics as v1: the env var replaces the
 * directory of the conventional path, the basename is kept. */
void yon_rt_rpc2_register_space_binary(const char *space, const char *path) {
    yon_rpc2_srv_t *s = yon_rpc2_srv_slot(space, 1);
    if (!s) return;
    const char *dir = getenv("YON_SRV_DIR");
    if (dir && dir[0]) {
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        snprintf(s->path, sizeof(s->path), "%s/%s", dir, base);
    } else {
        snprintf(s->path, sizeof(s->path), "%.255s", path);
    }
}

/* Cascade lifecycle: at caller exit, protocol-shutdown every server we
 * spawned, then reap; SIGKILL as a last resort (mirrors the v1 policy that
 * was VERIFIED on the A->B->C composition). */
static void yon_rt_rpc2_shutdown_spawned(void) {
    for (uint32_t i = 0; i < g_rpc2_n_srv; i++) {
        yon_rpc2_srv_t *s = &g_rpc2_srv[i];
        if (s->pid <= 0) continue;
        yon_rt_rpc2_call_named(s->space, 0.0, 0.0, NULL, 1000);
        int status;
        int reaped = 0;
        for (int k = 0; k < 20; k++) {              /* up to 1s grace */
            pid_t w = waitpid(s->pid, &status, WNOHANG);
            if (w == s->pid ||
                (w < 0 && errno == ECHILD)) {       /* reaped (maybe elsewhere) */
                reaped = 1;
                break;
            }
            usleep(50000);
        }
        if (!reaped) { kill(s->pid, SIGKILL); waitpid(s->pid, &status, 0); }
        s->pid = 0;
    }
}
static int g_rpc2_shutdown_registered = 0;

/* Fork/exec the Space's registered binary in serve mode (`--serve2 <name>`).
 * Fail fast if no path is registered or the binary is missing. */
static double yon_rt_rpc2_spawn_server(const char *space) {
    yon_rpc2_srv_t *s = yon_rpc2_srv_slot(space, 0);
    if (!s || s->path[0] == 0) return -1.0;
    if (access(s->path, X_OK) != 0) return -1.0;
    pid_t pid = fork();
    if (pid < 0) return -1.0;
    if (pid == 0) {
        execl(s->path, s->path, "--serve2", s->space, (char *)NULL);
        _exit(127);
    }
    s->pid = pid;
    if (!g_rpc2_shutdown_registered) {
        atexit(yon_rt_rpc2_shutdown_spawned);
        g_rpc2_shutdown_registered = 1;
    }
    return (double)pid;
}

static yon_rpc2_session_t *yon_rpc2_session_find(const char *space) {
    for (uint32_t i = 0; i < g_rpc2_n_sessions; i++)
        if (strcmp(g_rpc2_sessions[i].space, space) == 0 &&
            g_rpc2_sessions[i].owner == getpid())
            return &g_rpc2_sessions[i];
    return NULL;
}

static int yon_rpc2_session_exists(const char *space) {
    for (uint32_t i = 0; i < g_rpc2_n_sessions; i++)
        if (strcmp(g_rpc2_sessions[i].space, space) == 0 &&
            g_rpc2_sessions[i].owner == getpid())
            return 1;
    return 0;
}

/* Core of the lowered cross-Space call, v2: NAMED Space, first-contact spawn,
 * v1 timeout policy (60s steady / 10s just-spawned / 3s unspawnable). */
/* Epoch recovery (decision 3): if the Space's server is CONFIRMED dead
 * (kill(pid,0) -> ESRCH on the claimed server_pid), surrender the orphaned
 * mailbox — NEVER re-init in place — and rendezvous on a VIRGIN channel
 * under the same nominal name, epoch advanced. Only the winner of the
 * O_EXCL re-creation race re-spawns the server (one server per Space);
 * losers simply retry on the fresh channel while it boots.
 * Returns 0 = no recovery applicable, 1 = recovered (retry warranted). */
static int yon_rpc2_recover(const char *space) {
    yon_rpc2_session_t *sess = yon_rpc2_session_find(space);
    if (!sess || !sess->q) return 0;
    pid_t srv_pid = sess->q->server_pid;
    if (srv_pid == 0 || yon_rpc2_pid_alive(srv_pid)) return 0;
    uint32_t e_old = sess->q->epoch;
    munmap(sess->q, sizeof(*sess->q));
    sess->q = NULL;
    char nm[256];
    yon_rpc2_shm_name(nm, sizeof(nm), space);
    shm_unlink(nm);                       /* idempotent across recoverers */
    int created = 0;
    sess->q = yon_rpc2_queue_map_init(space, e_old + 1, &created);
    if (!sess->q) return 0;
    /* If the dead server was OUR spawned child, reap the zombie before the
     * pid slot is overwritten (bounded: it just died, the zombie is there). */
    yon_rpc2_srv_t *srv = yon_rpc2_srv_slot(space, 0);
    if (srv && srv->pid > 0 && !yon_rpc2_pid_alive(srv->pid)) {
        int st;
        for (int k = 0; k < 20; k++) {
            pid_t w = waitpid(srv->pid, &st, WNOHANG);
            if (w == srv->pid || (w < 0 && errno == ECHILD)) break;
            usleep(10000);
        }
        srv->pid = 0;
    }
    if (created)
        yon_rt_rpc2_spawn_server(space);  /* the race winner re-spawns */
    return 1;
}

static double yon_rt_rpc2_invoke_named_n(const char *space, double op_selector,
                                         double argc, const double *args) {
    uint32_t reply_ms = 60000u;
    if (!yon_rpc2_session_exists(space)) {
        double pid = yon_rt_rpc2_spawn_server(space);
        reply_ms = (pid >= 0.0) ? 10000u : 3000u;
    }
    double r = yon_rt_rpc2_call_named(space, op_selector, argc, args, reply_ms);
    if (r == -777.0 && yon_rpc2_recover(space)) {
        /* virgin channel + (re)spawned server: one retry, spawn window */
        r = yon_rt_rpc2_call_named(space, op_selector, argc, args, 10000u);
    }
    if (r == -777.0) {
        yon_rpc2_srv_t *s = yon_rpc2_srv_slot(space, 0);
        if (s && s->path[0])
            fprintf(stderr, "error: cross-Space call failed — Space server '%s' "
                            "did not answer or the operation is not exported\n",
                    s->path);
        else
            fprintf(stderr, "error: cross-Space call failed — no server reachable "
                            "for Space '%s'\n", space);
    }
    return r;
}

/* Arity wrappers for the lowered code (the MLIR passes the Space name as a
 * pointer to a global string — nominal identity, decision 1). */
double yon_rt_rpc2_invoke_named0(const char *sp, double sel) {
    return yon_rt_rpc2_invoke_named_n(sp, sel, 0.0, NULL);
}
double yon_rt_rpc2_invoke_named(const char *sp, double sel, double x) {
    double a[1] = { x };
    return yon_rt_rpc2_invoke_named_n(sp, sel, 1.0, a);
}
double yon_rt_rpc2_invoke_named2(const char *sp, double sel, double x, double y) {
    double a[2] = { x, y };
    return yon_rt_rpc2_invoke_named_n(sp, sel, 2.0, a);
}
double yon_rt_rpc2_invoke_named3(const char *sp, double sel, double x, double y,
                                 double z) {
    double a[3] = { x, y, z };
    return yon_rt_rpc2_invoke_named_n(sp, sel, 3.0, a);
}
double yon_rt_rpc2_invoke_named4(const char *sp, double sel, double x, double y,
                                 double z, double w) {
    double a[4] = { x, y, z, w };
    return yon_rt_rpc2_invoke_named_n(sp, sel, 4.0, a);
}

int32_t yon_rt_space_current(void);

/* ---- Typed calls: arguments and result by their type ----
 *
 * The signature of an operation, as each side declares it, is an array of
 * i64: [0] the signature root (the hash of the roots of the result and of the
 * arguments), [1] the number of arguments n, [2] the result's type root, [3]
 * 1 if the result travels as a frame, then for each argument its type root
 * and 1 if it travels as a frame. A number travels as itself in the request;
 * any other value as a frame on the session's argument ring, and a framed
 * result on its result ring, both byte rings in pieces. The request carries
 * the caller's signature root; the server answers only when it is its own,
 * so two Spaces exchange a call only on the same types. */

static uint32_t rpc2_ring(const yon_rpc2_session_t *s, int result) {
    uint32_t base = (uint32_t)((s->nonce * 2654435761ull) >> 32) | 0x80000000u;
    return (base & ~1u) | (result ? 1u : 0u);
}

typedef struct {
    yon_rpc2_session_t *s;
    const uint64_t     *sig;
    const double       *args;
    int                 err;
} rpc2_args_t;

static void rpc2_send_args(void *p) {
    rpc2_args_t *c = (rpc2_args_t *)p;
    int ch = yon_rt_shm_slot_of(rpc2_ring(c->s, 0));
    yon_wire_buf_t msg = { 0 };
    for (uint64_t i = 0; i < c->sig[1]; i++) {
        if (!c->sig[5 + 2 * i]) continue;
        if (ch < 0 || yon_rt_wire_encode(&msg, c->sig[4 + 2 * i], c->args[i]) != 0
            || yon_rt_stream_shm_send_message(g_shm_stream_handles[ch], msg.p, msg.len) != 0) {
            c->err = 1;
            break;
        }
    }
    yon_rt_wire_buf_free(&msg);
}

/* ---- The description of a session ----
 *
 * The selector of an operation is a hash of its name, and the root of its
 * signature a hash of its types: no equality rests on a hash alone. When a
 * session opens, the caller sends once the description of every operation it
 * calls in that Space (its name, its selector, the words of its signature);
 * the server compares each with its own byte for byte, and answers 0, or the
 * place (from 1) of the first one it describes otherwise or does not have.
 * Then the selectors hold for that session. */

#define YON_MAX_OPS 256u
#define YON_OP_WORDS (4u + 2u * 4u)
static struct { uint32_t sel; char *name; uint64_t sig[YON_OP_WORDS]; } g_ops[YON_MAX_OPS];
static uint32_t g_n_ops = 0;

typedef struct { const char *space; uint32_t sel; const char *name; const uint64_t *sig; } rpc2_import_t;
static rpc2_import_t *g_imports = NULL;
static uint32_t g_n_imports = 0, g_cap_imports = 0;

/* An operation this program calls in another Space, with its description. */
void yon_rt_register_import(const char *space, double sel, const char *name, const uint64_t *sig) {
    if (g_n_imports == g_cap_imports) {
        uint32_t cap = g_cap_imports ? 2u * g_cap_imports : 16u;
        rpc2_import_t *q = realloc(g_imports, cap * sizeof *q);
        if (!q) yon_rt_refuse_with(YON_REFUSAL_KernelDidNotMap, errno, 0, 0);
        g_imports = q;
        g_cap_imports = cap;
    }
    g_imports[g_n_imports].space = space;
    g_imports[g_n_imports].sel = (uint32_t)sel;
    g_imports[g_n_imports].name = name;
    g_imports[g_n_imports].sig = sig;
    g_n_imports++;
}

typedef struct { uint8_t *p; size_t len, cap; } rpc2_bytes_t;

static int rpc2_put(rpc2_bytes_t *b, const void *x, size_t n) {
    if (b->len + n > b->cap) {
        size_t cap = b->cap ? b->cap : 256;
        while (cap < b->len + n) cap *= 2;
        uint8_t *q = realloc(b->p, cap);
        if (!q) return -1;
        b->p = q;
        b->cap = cap;
    }
    memcpy(b->p + b->len, x, n);
    b->len += n;
    return 0;
}

/* One operation's description: its length, its name and a zero, its selector,
 * the words of its signature. */
static int rpc2_describe(rpc2_bytes_t *b, const char *name, uint32_t sel, const uint64_t *sig) {
    uint64_t n = sig[1] < 4 ? sig[1] : 4;
    uint32_t words = 4u + 2u * (uint32_t)n;
    uint32_t len = (uint32_t)strlen(name) + 1u + 4u + 8u * words;
    return rpc2_put(b, &len, 4) || rpc2_put(b, name, strlen(name) + 1)
        || rpc2_put(b, &sel, 4) || rpc2_put(b, sig, 8u * words);
}

typedef struct {
    yon_rpc2_session_t *s;
    const rpc2_bytes_t *d;
    int                 err;
} rpc2_frame_t;

static uint32_t rpc2_ring(const yon_rpc2_session_t *s, int result);
int yon_rt_rpc2_with_rings(uint32_t ring_a, uint32_t ring_r, int framed,
                           void (*body)(void *ctx, int cha, int chr), void *ctx);

static void rpc2_send_description(void *p) {
    rpc2_frame_t *c = (rpc2_frame_t *)p;
    int ch = yon_rt_shm_slot_of(rpc2_ring(c->s, 0));
    if (ch < 0 || yon_rt_stream_shm_send_message(g_shm_stream_handles[ch], c->d->p, c->d->len) != 0)
        c->err = 1;
}

/* The caller's half: the description sent once, when the session opens. */
static void rpc2_describe_session(yon_rpc2_session_t *s, const char *space, uint32_t reply_ms) {
    rpc2_bytes_t d = { 0 };
    uint32_t *mine = malloc((g_n_imports ? g_n_imports : 1u) * sizeof *mine), n = 0;
    if (!mine) yon_rt_refuse_with(YON_REFUSAL_KernelDidNotMap, errno, 0, 0);
    for (uint32_t i = 0; i < g_n_imports; i++)
        if (strcmp(g_imports[i].space, space) == 0) {
            if (rpc2_describe(&d, g_imports[i].name, g_imports[i].sel, g_imports[i].sig) != 0) {
                free(d.p);
                free(mine);
                return;
            }
            mine[n++] = i;
        }
    if (n == 0) { s->described = 1; free(mine); return; }
    if (!s->rings) {
        if (yon_rt_stream_shm_open_sized_f64(rpc2_ring(s, 0), 1.0, 0.0) < 0.0
            || yon_rt_stream_shm_open_sized_f64(rpc2_ring(s, 1), 1.0, 0.0) < 0.0) {
            free(d.p);
            free(mine);
            return;
        }
        s->rings = 1;
    }
    double req[8] = { 0 };
    req[0] = (double)n;
    req[4] = (double)rpc2_ring(s, 0);
    req[5] = (double)rpc2_ring(s, 1);
    rpc2_frame_t ctx = { s, &d, 0 };
    double r = rpc2_call(space, (double)YON_RPC2_DESCRIBE, (double)(YON_RPC2_TYPED | 1u), req,
                         reply_ms, rpc2_send_description, &ctx);
    free(d.p);
    uint32_t at = (r >= 1.0 && r <= (double)n) ? mine[(uint32_t)r - 1u] : 0u;
    free(mine);
    if (ctx.err) return;
    if (r == 0.0) { s->described = 1; return; }
    if (r >= 1.0 && r <= (double)n)
        yon_rt_refuse_with(YON_REFUSAL_CallDescriptionsDiffer, yon_refusal_name(space),
                           yon_refusal_name(g_imports[at].name), 0);
}

/* The server's half: each description compared with its own, byte for byte. */
static void rpc2_serve_description_body(void *p, int cha, int chr) {
    (void)chr;
    const yon_rpc2_req_t *req = (const yon_rpc2_req_t *)p;
    yon_wire_buf_t msg = { 0 };
    double verdict = 0.0;
    if (cha < 0 || yon_rt_stream_shm_recv_message(g_shm_stream_handles[cha], &msg) != 0) {
        yon_rt_wire_buf_free(&msg);
        yon_rt_rpc2_reply(req, -1.0);
        return;
    }
    size_t off = 0;
    for (uint32_t k = 1; off + 4 <= msg.len; k++) {
        uint32_t len;
        memcpy(&len, msg.p + off, 4);
        const uint8_t *entry = msg.p + off + 4;
        size_t nl = len ? strnlen((const char *)entry, len) : 0;
        int same = 0;
        if (len >= nl + 1 + 4 && off + 4 + len <= msg.len) {
            uint32_t sel;
            memcpy(&sel, entry + nl + 1, 4);
            for (uint32_t i = 0; i < g_n_ops; i++)
                if (g_ops[i].sel == sel && g_ops[i].name) {
                    rpc2_bytes_t own = { 0 };
                    if (rpc2_describe(&own, g_ops[i].name, sel, g_ops[i].sig) == 0)
                        same = own.len == (size_t)len + 4 && memcmp(own.p, msg.p + off, own.len) == 0;
                    free(own.p);
                    break;
                }
        }
        if (!same) { verdict = (double)k; break; }
        off += 4 + (size_t)len;
    }
    yon_rt_wire_buf_free(&msg);
    if (verdict != 0.0)
        fprintf(stderr, "error: the description of operation %u of a session differs from "
                "this Space's: refused\n", (unsigned)verdict);
    yon_rt_rpc2_reply(req, verdict);
}

static void rpc2_serve_description(const yon_rpc2_req_t *req) {
    int err = yon_rt_rpc2_with_rings((uint32_t)req->args[4], (uint32_t)req->args[5], 1,
                                     rpc2_serve_description_body, (void *)req);
    if (err) {
        fprintf(stderr, "error: the rings of the session could not be opened for its "
                "description: %s\n", strerror(err));
        yon_rpc2_reply_status(req, 0.0, YON_RPC2_RINGS_NOT_OPENED, (int32_t)err);
    }
}

static void rpc2_refused(const char *space, double sel) {
    yon_rt_refuse_with(YON_REFUSAL_CallSignaturesDiffer, yon_refusal_name(space), (int64_t)sel, 0);
}

double yon_rt_rpc2_invoke_typed(const char *space, double sel, const uint64_t *sig,
                                double a1, double a2, double a3, double a4) {
    double user[4] = { a1, a2, a3, a4 };
    uint32_t reply_ms = 60000u;
    if (!yon_rpc2_session_exists(space)) {
        double pid = yon_rt_rpc2_spawn_server(space);
        reply_ms = (pid >= 0.0) ? 10000u : 3000u;
    }
    yon_rpc2_session_t *s = yon_rpc2_session(space);
    if (!s) return -777.0;
    if (!s->described) rpc2_describe_session(s, space, reply_ms);
    if (!s->described) {
        /* no call before the server has compared the description */
        fprintf(stderr, "error: cross-Space call failed — Space '%s' did not answer the "
                        "description of the session\n", space);
        return -777.0;
    }
    uint32_t framed = sig[3] ? 1u : 0u;
    for (uint64_t i = 0; i < sig[1]; i++) framed += sig[5 + 2 * i] ? 1u : 0u;
    if (framed && !s->rings) {
        if (yon_rt_stream_shm_open_sized_f64(rpc2_ring(s, 0), 1.0, 0.0) < 0.0
            || yon_rt_stream_shm_open_sized_f64(rpc2_ring(s, 1), 1.0, 0.0) < 0.0)
            return -777.0;
        s->rings = 1;
    }
    double req[8] = { 0 };
    for (uint64_t i = 0; i < sig[1] && i < 4; i++)
        req[i] = sig[5 + 2 * i] ? 0.0 : user[i];
    req[4] = (double)rpc2_ring(s, 0);
    req[5] = (double)rpc2_ring(s, 1);
    req[6] = (double)(uint32_t)(sig[0] >> 32);
    req[7] = (double)(uint32_t)sig[0];
    uint32_t n_framed_args = framed - (sig[3] ? 1u : 0u);
    rpc2_args_t ctx = { s, sig, user, 0 };
    double argc = (double)(YON_RPC2_TYPED | n_framed_args);
    double r = rpc2_call(space, sel, argc, req, reply_ms,
                         n_framed_args ? rpc2_send_args : NULL, &ctx);
    if (r == -777.0 && yon_rpc2_recover(space)) {
        ctx.err = 0;
        s->described = 0;
        rpc2_describe_session(s, space, 10000u);
        if (!s->described) {
            fprintf(stderr, "error: cross-Space call failed — Space '%s' did not answer the "
                            "description of the session\n", space);
            return -777.0;
        }
        r = rpc2_call(space, sel, argc, req, 10000u,
                      n_framed_args ? rpc2_send_args : NULL, &ctx);
    }
    if (s->status == YON_RPC2_RINGS_NOT_OPENED)
        yon_rt_refuse_with(YON_REFUSAL_CallRingsNotOpened, yon_refusal_name(space), (int64_t)sel,
                           (int64_t)s->detail);
    if (r == YON_WIRE_TYPE_REFUSED) rpc2_refused(space, sel);
    if (r == -777.0 || ctx.err) {
        fprintf(stderr, "error: cross-Space call failed — Space '%s' did not "
                        "answer or the operation is not exported\n", space);
        return -777.0;
    }
    if (!sig[3]) return r;
    /* the result, as a frame on the result ring */
    yon_wire_buf_t msg = { 0 };
    int ch = yon_rt_shm_slot_of(rpc2_ring(s, 1));
    double v;
    if (ch < 0 || yon_rt_stream_shm_recv_message(g_shm_stream_handles[ch], &msg) != 0
        || yon_rt_wire_decode(msg.p, msg.len, (uint32_t)yon_rt_space_current(), sig[2], &v) != 0) {
        yon_rt_refuse_with(YON_REFUSAL_CallResultNotRebuilt, (int64_t)sel, 0, 0);
    }
    yon_rt_wire_buf_free(&msg);
    return v;
}

/* The operations of a binary a typed call can reach: selector -> signature
 * (g_ops, above, with the name of each). */

/* One word of an operation's signature, as the lowered code registers it:
 * numbers only, the word as two 32-bit halves. */
void yon_rt_register_op_word(double sel, double i, double hi, double lo) {
    uint32_t k = 0;
    while (k < g_n_ops && g_ops[k].sel != (uint32_t)sel) k++;
    if (k == g_n_ops) {
        if (g_n_ops >= YON_MAX_OPS) return;
        g_ops[k].sel = (uint32_t)sel;
        g_ops[k].name = NULL;
        memset(g_ops[k].sig, 0, sizeof g_ops[k].sig);
        g_n_ops++;
    }
    if ((uint32_t)i < YON_OP_WORDS) g_ops[k].sig[(uint32_t)i] = yon_root_of_halves(hi, lo);
}

/* The bare name of an operation, the rest of its description: six of its bytes
 * at a time, as an exact number, the low byte first; the last part holds the
 * zero that ends it. */
void yon_rt_register_op_name(double sel, double i, double part) {
    for (uint32_t k = 0; k < g_n_ops; k++)
        if (g_ops[k].sel == (uint32_t)sel) {
            size_t at = 6u * (size_t)i;
            char *q = realloc(g_ops[k].name, at + 6u);
            if (!q) yon_rt_refuse_with(YON_REFUSAL_KernelDidNotMap, errno, 0, 0);
            uint64_t v = (uint64_t)part;
            for (int j = 0; j < 6; j++) { q[at + j] = (char)(v & 0xFFu); v >>= 8; }
            g_ops[k].name = q;
            return;
        }
}

static const uint64_t *rpc2_op(uint32_t sel) {
    for (uint32_t i = 0; i < g_n_ops; i++)
        if (g_ops[i].sel == sel) return g_ops[i].sig;
    return NULL;
}

/* The server's half of a call, with the rings of its session. The rings are
 * attached for the call, when it carries a frame, and let go after it: a
 * server keeps no handle of a session past its calls, so it serves any number
 * of sessions in its life. 0, or the reason the rings could not be opened (an
 * errno), and then `body` does not run. */
int yon_rt_rpc2_with_rings(uint32_t ring_a, uint32_t ring_r, int framed,
                           void (*body)(void *ctx, int cha, int chr), void *ctx) {
    int err = 0;
    if (framed) {
        errno = 0;
        if (yon_rt_stream_shm_open_sized_f64((double)ring_a, 0.0, 0.0) < 0.0
            || yon_rt_stream_shm_open_sized_f64((double)ring_r, 0.0, 0.0) < 0.0)
            err = errno ? errno : EMFILE;
    }
    if (!err) body(ctx, yon_rt_shm_slot_of(ring_a), yon_rt_shm_slot_of(ring_r));
    if (framed) {
        yon_shm_stream_release_id(ring_a);
        yon_shm_stream_release_id(ring_r);
    }
    return err;
}

typedef struct {
    const yon_rpc2_req_t *req;
    const uint64_t       *sig;
    uint32_t              n_framed;
    uint64_t              awaited;
} rpc2_serve_t;

static void rpc2_serve_typed_body(void *p, int cha, int chr) {
    const rpc2_serve_t *c = (const rpc2_serve_t *)p;
    const yon_rpc2_req_t *req = c->req;
    const uint64_t *sig = c->sig;
    yon_wire_buf_t msg = { 0 };
    if (!sig || sig[0] != c->awaited) {
        /* refused: the caller's framed arguments are read and dropped, so
           the ring is clean for its next call */
        for (uint32_t i = 0; i < c->n_framed && cha >= 0; i++)
            if (yon_rt_stream_shm_recv_message(g_shm_stream_handles[cha], &msg) != 0) break;
        yon_rt_wire_buf_free(&msg);
        fprintf(stderr, "error: a call to operation %u awaits signature root %016llx, "
                "and this Space declares %016llx: refused\n", (unsigned)req->selector,
                (unsigned long long)c->awaited, (unsigned long long)(sig ? sig[0] : 0));
        yon_rt_rpc2_reply(req, YON_WIRE_TYPE_REFUSED);
        return;
    }
    double a[4] = { req->args[0], req->args[1], req->args[2], req->args[3] };
    for (uint64_t i = 0; i < sig[1] && i < 4; i++) {
        if (!sig[5 + 2 * i]) continue;
        if (yon_rt_stream_shm_recv_message(g_shm_stream_handles[cha], &msg) != 0
            || yon_rt_wire_decode(msg.p, msg.len, (uint32_t)yon_rt_space_current(), sig[4 + 2 * i], &a[i]) != 0) {
            yon_rt_wire_buf_free(&msg);
            yon_rt_rpc2_reply(req, YON_WIRE_TYPE_REFUSED);
            return;
        }
    }
    double r = __yon_dispatch((double)req->selector, a[0], a[1], a[2], a[3]);
    if (!sig[3]) {
        yon_rt_wire_buf_free(&msg);
        yon_rt_rpc2_reply(req, r);
        return;
    }
    /* a framed result: answered first, then sent, so the caller drains a
       result longer than the ring while it is written */
    yon_rt_rpc2_reply(req, 0.0);
    if (yon_rt_wire_encode(&msg, sig[2], r) != 0) {
        uint8_t none[YON_WIRE_HDR_BYTES] = { 0 };
        yon_rt_stream_shm_send_message(g_shm_stream_handles[chr], none, sizeof none);
    } else {
        yon_rt_stream_shm_send_message(g_shm_stream_handles[chr], msg.p, msg.len);
    }
    yon_rt_wire_buf_free(&msg);
}

/* The server's half of a typed call. When the rings of the session cannot be
 * opened, the server says so, with the kernel's reason, and the caller is
 * refused with that reason (CallRingsNotOpened), not as a call of another
 * signature. */
static void rpc2_serve_typed(const yon_rpc2_req_t *req) {
    rpc2_serve_t c = { req, rpc2_op(req->selector), req->argc & 0xFFu,
                       yon_root_of_halves(req->args[6], req->args[7]) };
    int framed = c.n_framed > 0 || (c.sig && c.sig[3]);
    int err = yon_rt_rpc2_with_rings((uint32_t)req->args[4], (uint32_t)req->args[5], framed,
                                     rpc2_serve_typed_body, &c);
    if (err) {
        fprintf(stderr, "error: the rings of the session of a call to operation %u could not "
                "be opened: %s\n", (unsigned)req->selector, strerror(err));
        yon_rpc2_reply_status(req, 0.0, YON_RPC2_RINGS_NOT_OPENED, (int32_t)err);
    }
}

/* `--serve2 <SpaceName>` detection, mirroring yon_rt_should_serve (v1):
 * /proc/self/cmdline first, stashed argv fallback (macOS has no /proc).
 * Returns 1 and fills `out` if this process must serve in v2 mode. */
int yon_rt_should_serve2(char *out, size_t outsz) {
    FILE *f = fopen("/proc/self/cmdline", "rb");
    if (f) {
        char buf[4096];
        size_t n = fread(buf, 1, sizeof(buf) - 1, f);
        fclose(f);
        buf[n] = 0;
        size_t i = 0;
        while (i < n) {
            const char *arg = buf + i;
            size_t len = strlen(arg);
            if (strcmp(arg, "--serve2") == 0 && i + len + 1 < n) {
                snprintf(out, outsz, "%s", buf + i + len + 1);
                return 1;
            }
            i += len + 1;
        }
        return 0;
    }
    for (int i = 1; i + 1 < g_argc; i++)
        if (strcmp(g_argv[i], "--serve2") == 0) {
            snprintf(out, outsz, "%s", g_argv[i + 1]);
            return 1;
        }
    return 0;
}

/* ============================================================== */
/* Mattone B, Strato 1: cross-MACHINE stream over raw TCP          */
/* ============================================================== */
/* Same-machine used SHM. Across machines we use a raw TCP socket with a
 * deliberately tiny, hardened framing layer. We are NOT writing an HTTP server
 * parsing arbitrary input: we exchange fixed-size xheap slots. The frame is
 * simply [u32 length][length bytes]. The three golden rules are enforced here:
 *
 *   1. NO packet-driven allocation. The max slot size is known at compile time
 *      (YON_NET_MAX_SLOT). A frame declaring more is rejected and the
 *      connection is dropped as malicious — we never malloc what the wire says.
 *   2. Read into a FIXED stack buffer of YON_NET_MAX_SLOT bytes, never a
 *      wire-sized heap buffer.
 *   3. We transport raw value bytes (offsets/content), never pointers: the
 *      receiver validates structure, it does not execute anything from the wire.
 *
 * Security note (network, orthogonal): TCP is cleartext. Acceptable inside a
 * trusted network (VPC/LAN), exactly like a PostgreSQL cluster. Encryption is a
 * later, non-invasive add (TLS over the socket, or a WireGuard tunnel) that
 * changes no Space logic. */

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#define YON_NET_MAX_SLOT 256u   /* compile-time cap; mirrors the SHM slot cap */

/* Read exactly n bytes (handles short reads). Returns 0 on success, -1 on
 * EOF/error. n is bounded by the caller to <= YON_NET_MAX_SLOT. */
static int net_read_exact(int fd, void *buf, size_t n) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < n) {
        ssize_t r = read(fd, p + got, n - got);
        if (r <= 0) return -1;
        got += (size_t)r;
    }
    return 0;
}

static int net_write_exact(int fd, const void *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t put = 0;
    while (put < n) {
        ssize_t w = write(fd, p + put, n - put);
        if (w <= 0) return -1;
        put += (size_t)w;
    }
    return 0;
}

/* Server side (the consumer node): bind+listen on a port, accept ONE peer,
 * return the connected fd. Returns -1 on failure. */
int yon_rt_net_listen(uint16_t port) {
    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) { perror("[YON-NET] socket"); return -1; }
    int opt = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);
    if (bind(srv, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("[YON-NET] bind"); close(srv); return -1;
    }
    if (listen(srv, 1) < 0) { perror("[YON-NET] listen"); close(srv); return -1; }
    int fd = accept(srv, NULL, NULL);
    close(srv);
    if (fd < 0) { perror("[YON-NET] accept"); return -1; }
    return fd;
}

/* Client side (the producer node): connect to host:port, return the fd. */
int yon_rt_net_connect(const char *host, uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { perror("[YON-NET] socket"); return -1; }
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
        fprintf(stderr, "[YON-NET] bad host %s\n", host); close(fd); return -1;
    }
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("[YON-NET] connect"); close(fd); return -1;
    }
    return fd;
}

/* Send one frame: [u32 length][payload]. length is the caller's slot size,
 * which the caller guarantees <= YON_NET_MAX_SLOT. */
int yon_rt_net_send_frame(int fd, const void *payload, uint32_t length) {
    if (length > YON_NET_MAX_SLOT) {
        fprintf(stderr, "[YON-NET] refusing oversize send (%u)\n", length);
        return -1;
    }
    uint32_t net_len = htonl(length);
    if (net_write_exact(fd, &net_len, sizeof(net_len)) != 0) return -1;
    if (net_write_exact(fd, payload, length) != 0) return -1;
    return 0;
}

/* Receive one frame into a FIXED buffer. Golden rule #1: if the wire declares a
 * length beyond YON_NET_MAX_SLOT, we DROP the connection (return -1) and never
 * allocate. out_len receives the actual byte count. out_buf must be at least
 * YON_NET_MAX_SLOT bytes. */
int yon_rt_net_recv_frame(int fd, void *out_buf, uint32_t *out_len) {
    uint32_t net_len;
    if (net_read_exact(fd, &net_len, sizeof(net_len)) != 0) return -1;
    uint32_t length = ntohl(net_len);
    if (length > YON_NET_MAX_SLOT) {
        fprintf(stderr,
                "[YON-NET] frame length %u exceeds max %u -> dropping (malicious)\n",
                length, YON_NET_MAX_SLOT);
        return -1;  /* connection treated as hostile; caller closes fd */
    }
    if (net_read_exact(fd, out_buf, length) != 0) return -1;
    *out_len = length;
    return 0;
}

void yon_rt_net_close(int fd) { if (fd >= 0) close(fd); }

/* ── Strato 2+3: net-stream with the SHM stream's emit/await API ────────────
 *
 * Strato 2 (serialization) is trivial here: a value is a fixed-size double, so
 * serialization is a memcpy of sizeof(double) bytes — done inside send/recv.
 *
 * Strato 3 exposes the SAME id-f64 calling convention as the SHM stream, so a
 * Space writes cross-MACHINE exactly as it writes cross-process: make_net then
 * send_net/recv_net, mirroring make_shm/send_shm/recv_shm. The only extra
 * parameter is role+port: a server node listens, a client node connects. The
 * handle registry maps an id to the connected socket fd. */

#define YON_MAX_NET_STREAMS 64
static int g_net_stream_fds[YON_MAX_NET_STREAMS];
static int g_net_streams_init = 0;

static void net_streams_ensure_init(void) {
    if (g_net_streams_init) return;
    for (int i = 0; i < YON_MAX_NET_STREAMS; i++) g_net_stream_fds[i] = -1;
    g_net_streams_init = 1;
}

/* Open a net-stream identified by id. is_server=1 -> listen on `port` and
 * accept one peer; is_server=0 -> connect to 127.0.0.1:port (host is a
 * parameter to generalize later — the IP is just an argument). Returns id as
 * f64, or -1.0 on failure. Both sides agree on the same id by convention, as
 * with the SHM streams. */
double yon_rt_stream_net_open_f64(double id_f64, double port_f64,
                                  double is_server_f64) {
    net_streams_ensure_init();
    uint32_t id = yon_u32(id_f64);
    if (id >= YON_MAX_NET_STREAMS) return -1.0;
    uint16_t port = (uint16_t)port_f64;
    int fd = ((int)is_server_f64)
             ? yon_rt_net_listen(port)
             : yon_rt_net_connect("127.0.0.1", port);
    if (fd < 0) return -1.0;
    g_net_stream_fds[id] = fd;
    return (double)id;
}

/* Send a value across the machine boundary. Serialization = memcpy of the
 * double into the frame payload (Strato 2). */
double yon_rt_stream_net_send_f64(double id_f64, double value) {
    net_streams_ensure_init();
    uint32_t id = yon_u32(id_f64);
    if (id >= YON_MAX_NET_STREAMS || g_net_stream_fds[id] < 0) return -1.0;
    return (double)yon_rt_net_send_frame(g_net_stream_fds[id], &value,
                                         (uint32_t)sizeof(double));
}

/* Receive a value. Golden rules already enforced inside recv_frame. */
double yon_rt_stream_net_recv_f64(double id_f64) {
    net_streams_ensure_init();
    uint32_t id = yon_u32(id_f64);
    if (id >= YON_MAX_NET_STREAMS || g_net_stream_fds[id] < 0) return -1.0;
    uint8_t buf[YON_NET_MAX_SLOT];
    uint32_t len = 0;
    if (yon_rt_net_recv_frame(g_net_stream_fds[id], buf, &len) != 0) return -1.0;
    if (len != sizeof(double)) return -1.0;
    double out;
    memcpy(&out, buf, sizeof(double));
    return out;
}

double yon_rt_stream_net_close_f64(double id_f64) {
    net_streams_ensure_init();
    uint32_t id = yon_u32(id_f64);
    if (id >= YON_MAX_NET_STREAMS || g_net_stream_fds[id] < 0) return -1.0;
    yon_rt_net_close(g_net_stream_fds[id]);
    g_net_stream_fds[id] = -1;
    return 0.0;
}

/* Frontend-facing aliases, mirroring Stream__make_shm/send_shm/recv_shm. */
double Stream__make_net(double id, double port, double is_server) {
    return yon_rt_stream_net_open_f64(id, port, is_server);
}
double Stream__send_net(double id, double v) { return yon_rt_stream_net_send_f64(id, v); }
double Stream__recv_net(double id)           { return yon_rt_stream_net_recv_f64(id); }
double Stream__close_net(double id)          { return yon_rt_stream_net_close_f64(id); }


/* ============================================================== */
/* Stdlib coercions                                                */
/* ============================================================== */

/* String fusion: a text/String value is an xheap handle.
 * text_to_prop: absent (1) for the 0.0 failure sentinel or an empty string,
 * present (0) otherwise. */
uint8_t yon_rt_text_to_prop(double h) {
    const char *yon_ds_cstr_fwd(double);   /* defined later in this file */
    const char *s = h == 0.0 ? NULL : yon_ds_cstr_fwd(h);
    if (!s || s[0] == '\0') return 1;
    return 0;
}

uint8_t yon_rt_to_prop(int8_t b) { return b ? 0 : 1; }

/* ============================================================== */
/* Diagnostic                                                      */
/* ============================================================== */

uint32_t yon_rt_heap_occupancy(uint32_t heap_id) {
    ensure_init();
    if (heap_id >= g_n_spaces) return 0;
    return g_spaces[heap_id].occupancy;
}

/* ============================================================== */
/* Data structures — singleton xheap content-addressed             */
/* ============================================================== */

#include "xleech2_heap.h"

static yon_xheap_t *g_ds_heap = NULL;

static void ds_ensure_init(void) {
    if (!g_ds_heap) {
        /* All data structures (List, HashSet, HashMap, XSet, Merkle) share
         * the same xheap g_yon_heap, so content-addressing works
         * cross-structure and no structure exhausts a heap of its own. */
        extern yon_xheap_t *g_yon_heap;
        if (!g_yon_heap) {
            g_yon_heap = yon_xheap_create();
        }
        g_ds_heap = g_yon_heap;
    }
}

/* ---- HashMap / HashSet: persistent hash tries --------------------- */
/* A map is a value: put and add return a new map and leave the one they
 * were given as it was. It is a binary trie on the 32-bit hash of the key,
 * made of immutable nodes in the content-addressed heap; an update copies
 * the path from the root to the key and shares everything else.
 *
 * The trie of a key set does not depend on the order the keys went in: a
 * prefix holding no key is EMPTY, one whose keys all have the same hash is
 * a LEAF (a chain sorted by the keys' bits), any other a BRANCH on the next
 * hash bit. So two maps with the same entries are the same nodes: equal
 * maps are equal handles, as everywhere in the heap.
 *
 * A key is identified by its bits, the identity of the heap: -0.0 and 0.0
 * are two keys, a NaN is a key equal to itself. A set is a map whose values
 * are not read. A handle is the heapref of the root; 0.0 is the empty map. */

/* FNV-1a on the 8 bytes of the key's bit pattern. */
static uint32_t hash_f64(double key) {
    union { double d; uint64_t u; } conv;
    conv.d = key;
    uint32_t h = 2166136261u;
    for (int i = 0; i < 8; i++) {
        uint8_t b = (conv.u >> (i * 8)) & 0xFFu;
        h ^= b;
        h *= 16777619u;
    }
    return h;
}

static uint64_t key_bits(double k) { uint64_t u; memcpy(&u, &k, sizeof u); return u; }
static double bits_value(uint64_t u) { double d; memcpy(&d, &u, sizeof d); return d; }

/* The law of the FNV heap's nodes. A node lives in the content-addressed
 * heap and is deduplicated globally: the same content is the same node,
 * wherever it is built. So two equal collections are the same handle, and a
 * node may be shared by values that know nothing of each other. Hence no
 * write ever happens on a node, not even on one a single collection seems to
 * hold: a reuse in place would change a value somebody else holds, and the
 * identity of equal collections would be lost. */
static uint32_t fnv_put(const void *n, uint32_t sz) {
    uint32_t r = yon_xheap_put_chain(g_ds_heap, n, sz, YON_TAG_USER1);
    if (r == YON_HEAPREF_INVALID) {
        yon_rt_refuse_with(YON_REFUSAL_HeapExhausted, 0, 0, 0);
    }
    return r;
}
static const void *fnv_at(uint32_t ref) { return yon_xheap_payload_chain(ref); }
static uint32_t fnv_empty(void) {
    uint32_t e[4] = { 0, 0, 0, 0 };   /* the empty node: kind EMPTY, size 0 */
    return fnv_put(e, sizeof e);
}
static const yon_trie_store_t g_fnv_store = { fnv_put, fnv_at, fnv_empty };

/* The Leech heap's node store: no index by content, so the empty node is
 * made once, in each Space's store. */
static uint32_t leech_empty(void) {
    uint32_t e[4] = { 0, 0, 0, 0 };   /* kind EMPTY */
    return yon_leech_empty(e, sizeof e);
}
static const yon_trie_store_t g_leech_store = { yon_leech_put, yon_leech_at, leech_empty };

/* HashMap's route: the 32-bit FNV-1a hash of the key's bits. */
static yon_trie_route_t hash_route(uint64_t key) {
    yon_trie_route_t r = { hash_f64(bits_value(key)), 0 };
    return r;
}
static const yon_trie_router_t g_hash_router = { hash_route, 32, 32 };

/* XRelMap's route. A key whose bits are the coordinate of a type-2 point
 * (a LatticePoint always is) routes by its MPHF index, exactly: two points
 * never share a route. Any other key routes by the 64-bit FNV-1a hash of its
 * bits written in base 196560: the first digit is a point of the shell, the
 * rest follow; only keys whose whole hash agrees share a chain. Routing
 * decides where a key is looked for, never whether two keys are equal: that
 * is their bits. */
static yon_trie_route_t lattice_route(uint64_t key) {
    if (key < (1ull << 25)) {
        uint32_t idx = yon_mphf_index((uint32_t)key);   /* INVALID off the shell */
        if (idx != YON_MPHF_INVALID) { yon_trie_route_t r = { idx, 0 }; return r; }
    }
    uint64_t h = 14695981039346656037ull;
    for (int i = 0; i < 8; i++) { h ^= (key >> (i * 8)) & 0xFFu; h *= 1099511628211ull; }
    yon_trie_route_t r = { (uint32_t)(h % YON_LEECH_TYPE2_COUNT), h / YON_LEECH_TYPE2_COUNT };
    return r;
}
/* 18 bits of shell index, then the 47 bits of the rest of the hash */
static const yon_trie_router_t g_lattice_router = { lattice_route, 18, 18 + 47 };

const yon_trie_store_t  *yon_collections_fnv_store(void)      { ds_ensure_init(); return &g_fnv_store; }
const yon_trie_store_t  *yon_collections_leech_store(void)    { return &g_leech_store; }
const yon_trie_router_t *yon_collections_hash_router(void)    { return &g_hash_router; }
const yon_trie_router_t *yon_collections_lattice_router(void) { return &g_lattice_router; }

/* the root of a HashMap handle: 0.0 is the empty map, any other a heapref */
static uint32_t map_root(double handle) {
    if (handle == 0.0) return fnv_empty();
    if (!(handle > 0.0 && handle < 4294967296.0 && handle == (double)(uint32_t)handle)) {
        yon_rt_refuse_with(YON_REFUSAL_NotAMap, yon_refusal_real(handle), 0, 0);
    }
    (void)yon_trie_size(&g_fnv_store, (uint32_t)handle);   /* stops on what is not a node */
    return (uint32_t)handle;
}

double yon_rt_map_empty(void) {
    ds_ensure_init();
    return (double)fnv_empty();
}
double yon_rt_map_put(double map_id, double key, double value) {
    ds_ensure_init();
    return (double)yon_trie_put(&g_fnv_store, &g_hash_router, map_root(map_id),
                                key_bits(key), key_bits(value));
}
/* The value at a key the map holds. Asked of a key it does not hold, it
 * stops the program: an absent key has no value, not a 0.0 that would read
 * as one (the place's `get` asks `has` first and answers Absent). */
double yon_rt_map_value(double map_id, double key) {
    ds_ensure_init();
    uint64_t v;
    if (!yon_trie_find(&g_fnv_store, &g_hash_router, map_root(map_id), key_bits(key), &v)) {
        yon_rt_refuse_with(YON_REFUSAL_NoValueAtKey, yon_refusal_real(key), 0, 0);
    }
    return bits_value(v);
}
double yon_rt_map_contains(double map_id, double key) {
    ds_ensure_init();
    return yon_trie_find(&g_fnv_store, &g_hash_router, map_root(map_id), key_bits(key), NULL)
           ? 1.0 : 0.0;
}
double yon_rt_map_size(double map_id) {
    ds_ensure_init();
    return (double)yon_trie_size(&g_fnv_store, map_root(map_id));
}

/* ---- HashMap.to_stream: the values --------------------- */
static void cons_value(uint64_t k, uint64_t v, void *ctx) { (void)k; *(double *)ctx = yon_rt_cons_section(bits_value(v), *(double *)ctx); }
static void cons_key(uint64_t k, uint64_t v, void *ctx)   { (void)v; *(double *)ctx = yon_rt_cons_section(bits_value(k), *(double *)ctx); }
double yon_rt_map_to_list(double map_id) {
    ds_ensure_init();
    double list_id = YON_NIL_VALUE;
    yon_trie_each(&g_fnv_store, map_root(map_id), cons_value, &list_id);
    return list_id;
}

/* ---- HashSet: a map whose values are not read ----------- */
double yon_rt_hashset_empty(void) { return yon_rt_map_empty(); }
double yon_rt_hashset_add(double set_id, double elem) { return yon_rt_map_put(set_id, elem, 1.0); }
double yon_rt_hashset_contains(double set_id, double elem) { return yon_rt_map_contains(set_id, elem); }
double yon_rt_hashset_size(double set_id) { return yon_rt_map_size(set_id); }
double yon_rt_hashset_to_list(double set_id) {
    ds_ensure_init();
    double list_id = YON_NIL_VALUE;
    yon_trie_each(&g_fnv_store, map_root(set_id), cons_key, &list_id);
    return list_id;
}
/* union and intersection merge the two tries, reusing what they share */
double yon_rt_hashset_union(double a_id, double b_id) {
    ds_ensure_init();
    return (double)yon_trie_union(&g_fnv_store, &g_hash_router, map_root(a_id), map_root(b_id));
}
double yon_rt_hashset_intersect(double a_id, double b_id) {
    ds_ensure_init();
    return (double)yon_trie_intersect(&g_fnv_store, &g_hash_router, map_root(a_id), map_root(b_id));
}

/* ============================================================== */
/* IndexedHeapMap (FxIndexMap): insertion-ordered map, no malloc.   */
/* Three layers, all on g_ds_heap arena strips:                     */
/*   - keys interned via put_chain -> stable u32 key_ref (the "Fx")  */
/*   - entry strip: (key_ref, value) in insertion order              */
/*   - index strip: cap*2 u32 open-addressing slots (50% load),      */
/*     hash = Fibonacci-spread of key_ref (key_ref is sequential,    */
/*     so the multiply is necessary, not a plain mask).              */
/* Removal leaves tombstones; rehash compacts them. */
/* ============================================================== */
#define YON_IHMAP_MAX        256u
#define YON_IHMAP_INIT_CAP   16u          /* power of two */
#define YON_IHMAP_INVALID    0xFFFFFFFFu
#define YON_IHMAP_TOMBSTONE  0xFFFFFFFEu

typedef struct {
    uint32_t key_ref;     /* interned HeapRef; TOMBSTONE = dead entry */
    double   value;
} yon_ihmap_entry_t;

typedef struct {
    uint32_t index_off;   /* strip: (capacity*2) u32 index slots          */
    uint32_t entry_off;   /* strip: capacity yon_ihmap_entry_t, in order  */
    uint32_t capacity;    /* power of two                                 */
    uint32_t n;           /* positions used (live + tombstones)           */
    uint32_t live;        /* live entries (n minus tombstones)            */
    uint32_t is_used;
} yon_ihmap_t;

static yon_ihmap_t g_ihmaps[YON_IHMAP_MAX];
static uint32_t g_n_ihmaps = 0;

static inline uint32_t ihmap_fx(uint32_t key_ref, uint32_t mask) {
    /* Fibonacci (Knuth) multiplicative hashing: multiply by floor(2^32/phi)
     * and take the HIGH bits of the 32-bit product, which carry the mix.
     * High bits (>> 32-k) are robust at every table size; the low bits
     * (& mask) would degenerate whenever the constant is == 1 mod m
     * (e.g. A mod 8 == 1). mask = m-1 = k set bits, so popcount(mask) = k. */
    uint32_t k = (uint32_t)__builtin_popcount(mask);
    return (key_ref * 2654435761u) >> (32u - k);
}
static uint32_t *ihmap_index(const yon_ihmap_t *m) {
    return (uint32_t *)yon_xheap_strip_at(g_ds_heap, m->index_off);
}
static yon_ihmap_entry_t *ihmap_entries(const yon_ihmap_t *m) {
    return (yon_ihmap_entry_t *)yon_xheap_strip_at(g_ds_heap, m->entry_off);
}
/* Intern a double key into the content-addressed heap -> stable u32 ref. */
static uint32_t ihmap_intern(double key) {
    return yon_xheap_put_chain(g_ds_heap, &key, (uint32_t)sizeof(double), YON_TAG_USER1);
}
static yon_ihmap_t *ihmap_lookup(double map_id) {
    if (map_id < 0.5) return NULL;
    uint32_t shifted = (uint32_t)map_id;
    if (shifted == 0 || shifted > g_n_ihmaps) return NULL;
    yon_ihmap_t *m = &g_ihmaps[shifted - 1];
    return m->is_used ? m : NULL;
}

double yon_rt_ihmap_empty(void) {
    ds_ensure_init();
    ensure_init();
    if (g_n_ihmaps >= YON_IHMAP_MAX) {
        fprintf(stderr, "[YON-RT] ihmap_empty: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_ihmaps++;
    yon_ihmap_t *m = &g_ihmaps[id];
    m->capacity = YON_IHMAP_INIT_CAP;
    uint32_t index_slots = m->capacity * 2u;
    m->index_off = yon_xheap_strip_alloc(g_ds_heap,
                       index_slots * (uint32_t)sizeof(uint32_t));
    m->entry_off = yon_xheap_strip_alloc(g_ds_heap,
                       m->capacity * (uint32_t)sizeof(yon_ihmap_entry_t));
    if (m->index_off == 0 || m->entry_off == 0) {
        fprintf(stderr, "[YON-RT] ihmap_empty: arena exhausted\n");
        g_n_ihmaps--;
        return 0.0;
    }
    uint32_t *idx = ihmap_index(m);
    for (uint32_t i = 0; i < index_slots; i++) idx[i] = YON_IHMAP_INVALID;
    m->n = 0;
    m->live = 0;
    m->is_used = 1;
    return (double)(id + 1);
}

/* Place (key_ref -> pos) into a fresh/grown index via Fx open-addressing. */
static void ihmap_index_put(uint32_t *idx, uint32_t mask,
                            uint32_t key_ref, uint32_t pos) {
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        if (idx[s] == YON_IHMAP_INVALID || idx[s] == YON_IHMAP_TOMBSTONE) {
            idx[s] = pos;
            return;
        }
    }
}

/* Double capacity, compact out tombstones, rebuild the index. */
static int ihmap_grow(yon_ihmap_t *m) {
    uint32_t new_cap = m->capacity * 2u;
    uint32_t new_index_slots = new_cap * 2u;
    uint32_t ni_off = yon_xheap_strip_alloc(g_ds_heap,
                          new_index_slots * (uint32_t)sizeof(uint32_t));
    uint32_t ne_off = yon_xheap_strip_alloc(g_ds_heap,
                          new_cap * (uint32_t)sizeof(yon_ihmap_entry_t));
    if (ni_off == 0 || ne_off == 0) return 0;
    uint32_t *nidx = (uint32_t *)yon_xheap_strip_at(g_ds_heap, ni_off);
    yon_ihmap_entry_t *nent = (yon_ihmap_entry_t *)yon_xheap_strip_at(g_ds_heap, ne_off);
    for (uint32_t i = 0; i < new_index_slots; i++) nidx[i] = YON_IHMAP_INVALID;
    yon_ihmap_entry_t *oent = ihmap_entries(m);
    uint32_t new_mask = new_index_slots - 1u;
    uint32_t w = 0;
    for (uint32_t i = 0; i < m->n; i++) {
        if (oent[i].key_ref == YON_IHMAP_TOMBSTONE) continue;
        nent[w] = oent[i];
        ihmap_index_put(nidx, new_mask, nent[w].key_ref, w);
        w++;
    }
    yon_xheap_strip_trim(g_ds_heap, m->index_off, 0u,
                         (m->capacity * 2u) * (uint32_t)sizeof(uint32_t));
    yon_xheap_strip_trim(g_ds_heap, m->entry_off, 0u,
                         m->capacity * (uint32_t)sizeof(yon_ihmap_entry_t));
    m->index_off = ni_off;
    m->entry_off = ne_off;
    m->capacity = new_cap;
    m->n = w;
    m->live = w;
    return 1;
}

double yon_rt_ihmap_insert(double map_id, double key, double value) {
    ds_ensure_init();
    yon_ihmap_t *m = (map_id < 0.5) ? NULL : ihmap_lookup(map_id);
    if (!m) {
        double nid = yon_rt_ihmap_empty();
        m = ihmap_lookup(nid);
        if (!m) return 0.0;
        map_id = nid;
    }
    uint32_t key_ref = ihmap_intern(key);
    uint32_t *idx = ihmap_index(m);
    uint32_t mask = (m->capacity * 2u) - 1u;
    yon_ihmap_entry_t *ent = ihmap_entries(m);
    /* probe: update in place if the key is already present */
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t pos = idx[s];
        if (pos == YON_IHMAP_INVALID) break;        /* not present */
        if (pos == YON_IHMAP_TOMBSTONE) continue;
        if (ent[pos].key_ref == key_ref) {
            ent[pos].value = value;
            return map_id;
        }
    }
    /* append to the order strip; grow if the dense array is full */
    if (m->n >= m->capacity) {
        if (!ihmap_grow(m)) return map_id;          /* degrade, never lie */
        idx  = ihmap_index(m);
        mask = (m->capacity * 2u) - 1u;
        ent  = ihmap_entries(m);
    }
    uint32_t pos = m->n;
    ent[pos].key_ref = key_ref;
    ent[pos].value   = value;
    ihmap_index_put(idx, mask, key_ref, pos);
    m->n++;
    m->live++;
    return map_id;
}

double yon_rt_ihmap_get(double map_id, double key) {
    ds_ensure_init();
    yon_ihmap_t *m = ihmap_lookup(map_id);
    if (!m) return 0.0;
    uint32_t key_ref = ihmap_intern(key);
    uint32_t *idx = ihmap_index(m);
    uint32_t mask = (m->capacity * 2u) - 1u;
    yon_ihmap_entry_t *ent = ihmap_entries(m);
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t pos = idx[s];
        if (pos == YON_IHMAP_INVALID) return 0.0;
        if (pos == YON_IHMAP_TOMBSTONE) continue;
        if (ent[pos].key_ref == key_ref) return ent[pos].value;
    }
    return 0.0;
}

double yon_rt_ihmap_contains(double map_id, double key) {
    ds_ensure_init();
    yon_ihmap_t *m = ihmap_lookup(map_id);
    if (!m) return 0.0;
    uint32_t key_ref = ihmap_intern(key);
    uint32_t *idx = ihmap_index(m);
    uint32_t mask = (m->capacity * 2u) - 1u;
    yon_ihmap_entry_t *ent = ihmap_entries(m);
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t pos = idx[s];
        if (pos == YON_IHMAP_INVALID) return 0.0;
        if (pos == YON_IHMAP_TOMBSTONE) continue;
        if (ent[pos].key_ref == key_ref) return 1.0;
    }
    return 0.0;
}

double yon_rt_ihmap_remove(double map_id, double key) {
    ds_ensure_init();
    yon_ihmap_t *m = ihmap_lookup(map_id);
    if (!m) return 0.0;
    uint32_t key_ref = ihmap_intern(key);
    uint32_t *idx = ihmap_index(m);
    uint32_t mask = (m->capacity * 2u) - 1u;
    yon_ihmap_entry_t *ent = ihmap_entries(m);
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t pos = idx[s];
        if (pos == YON_IHMAP_INVALID) return 0.0;   /* not present */
        if (pos == YON_IHMAP_TOMBSTONE) continue;
        if (ent[pos].key_ref == key_ref) {
            ent[pos].key_ref = YON_IHMAP_TOMBSTONE; /* dead entry  */
            idx[s] = YON_IHMAP_TOMBSTONE;           /* index tombstone */
            m->live--;
            return 1.0;
        }
    }
    return 0.0;
}

double yon_rt_ihmap_size(double map_id) {
    yon_ihmap_t *m = ihmap_lookup(map_id);
    if (!m) return 0.0;
    return (double)m->live;
}

/* Insertion-order accessors (raw position 0..n-1). A tombstoned slot
 * returns 0.0; callers iterate 0..entry_count and skip via contains/get
 * or by tracking liveness. entry_count includes not-yet-compacted holes. */
double yon_rt_ihmap_entry_count(double map_id) {
    yon_ihmap_t *m = ihmap_lookup(map_id);
    if (!m) return 0.0;
    return (double)m->n;
}
double yon_rt_ihmap_value_at(double map_id, double pos_d) {
    yon_ihmap_t *m = ihmap_lookup(map_id);
    if (!m) return 0.0;
    uint32_t pos = (uint32_t)pos_d;
    if (pos >= m->n) return 0.0;
    yon_ihmap_entry_t *ent = ihmap_entries(m);
    if (ent[pos].key_ref == YON_IHMAP_TOMBSTONE) return 0.0;
    return ent[pos].value;
}
double yon_rt_ihmap_key_at(double map_id, double pos_d) {
    yon_ihmap_t *m = ihmap_lookup(map_id);
    if (!m) return 0.0;
    uint32_t pos = (uint32_t)pos_d;
    if (pos >= m->n) return 0.0;
    yon_ihmap_entry_t *ent = ihmap_entries(m);
    if (ent[pos].key_ref == YON_IHMAP_TOMBSTONE) return 0.0;
    /* de-intern: the key_ref's payload is the original 8-byte double */
    const void *p = yon_xheap_payload_chain(ent[pos].key_ref);
    if (!p) return 0.0;
    double key;
    memcpy(&key, p, sizeof(double));
    return key;
}

/* ============================================================== */
/* MemoTable: memoization cache, no insertion order. Same Fx        */
/* interning + Fibonacci open-addressing as IndexedHeapMap, but a    */
/* single strip of (key_ref, value) slots -> one pointer hop, no     */
/* separate order array. For the prover's result cache. No malloc.   */
/* Load factor 70% (denser than the indexed map; lookup-heavy). */
/* ============================================================== */
#define YON_MEMO_MAX        256u
#define YON_MEMO_INIT_CAP   64u           /* power of two */

typedef struct {
    uint32_t key_ref;     /* INVALID = empty, TOMBSTONE = deleted */
    double   value;
} yon_memo_slot_t;

typedef struct {
    uint32_t slots_off;   /* strip: capacity yon_memo_slot_t       */
    uint32_t capacity;    /* power of two                          */
    uint32_t used;        /* live + tombstones (for load factor)   */
    uint32_t live;        /* live entries (for size)               */
    uint32_t is_used;
} yon_memo_t;

static yon_memo_t g_memos[YON_MEMO_MAX];
static uint32_t g_n_memos = 0;

static yon_memo_slot_t *memo_slots(const yon_memo_t *t) {
    return (yon_memo_slot_t *)yon_xheap_strip_at(g_ds_heap, t->slots_off);
}
static yon_memo_t *memo_lookup(double id) {
    if (id < 0.5) return NULL;
    uint32_t shifted = (uint32_t)id;
    if (shifted == 0 || shifted > g_n_memos) return NULL;
    yon_memo_t *t = &g_memos[shifted - 1];
    return t->is_used ? t : NULL;
}

double yon_rt_memo_empty(void) {
    ds_ensure_init();
    ensure_init();
    if (g_n_memos >= YON_MEMO_MAX) {
        fprintf(stderr, "[YON-RT] memo_empty: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_memos++;
    yon_memo_t *t = &g_memos[id];
    t->capacity = YON_MEMO_INIT_CAP;
    t->slots_off = yon_xheap_strip_alloc(g_ds_heap,
                       t->capacity * (uint32_t)sizeof(yon_memo_slot_t));
    if (t->slots_off == 0) {
        fprintf(stderr, "[YON-RT] memo_empty: arena exhausted\n");
        g_n_memos--;
        return 0.0;
    }
    yon_memo_slot_t *sl = memo_slots(t);
    for (uint32_t i = 0; i < t->capacity; i++) sl[i].key_ref = YON_IHMAP_INVALID;
    t->used = 0;
    t->live = 0;
    t->is_used = 1;
    return (double)(id + 1);
}

static int memo_grow(yon_memo_t *t) {
    uint32_t new_cap = t->capacity * 2u;
    uint32_t off = yon_xheap_strip_alloc(g_ds_heap,
                       new_cap * (uint32_t)sizeof(yon_memo_slot_t));
    if (off == 0) return 0;
    yon_memo_slot_t *ns = (yon_memo_slot_t *)yon_xheap_strip_at(g_ds_heap, off);
    for (uint32_t i = 0; i < new_cap; i++) ns[i].key_ref = YON_IHMAP_INVALID;
    yon_memo_slot_t *os = memo_slots(t);
    uint32_t new_mask = new_cap - 1u;
    for (uint32_t i = 0; i < t->capacity; i++) {
        uint32_t kr = os[i].key_ref;
        if (kr == YON_IHMAP_INVALID || kr == YON_IHMAP_TOMBSTONE) continue;
        uint32_t h = ihmap_fx(kr, new_mask);
        for (uint32_t j = 0; j <= new_mask; j++) {
            uint32_t s = (h + j) & new_mask;
            if (ns[s].key_ref == YON_IHMAP_INVALID) { ns[s] = os[i]; break; }
        }
    }
    yon_xheap_strip_trim(g_ds_heap, t->slots_off, 0u,
                         t->capacity * (uint32_t)sizeof(yon_memo_slot_t));
    t->slots_off = off;
    t->capacity = new_cap;
    t->used = t->live;
    return 1;
}

double yon_rt_memo_put(double id, double key, double value) {
    ds_ensure_init();
    yon_memo_t *t = (id < 0.5) ? NULL : memo_lookup(id);
    if (!t) {
        double nid = yon_rt_memo_empty();
        t = memo_lookup(nid);
        if (!t) return 0.0;
        id = nid;
    }
    if ((uint64_t)t->used * 10u >= (uint64_t)t->capacity * 7u) {
        (void)memo_grow(t);
    }
    uint32_t key_ref = ihmap_intern(key);
    yon_memo_slot_t *sl = memo_slots(t);
    uint32_t mask = t->capacity - 1u;
    uint32_t h = ihmap_fx(key_ref, mask);
    uint32_t first_free = YON_IHMAP_INVALID;   /* first tombstone to reuse */
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t kr = sl[s].key_ref;
        if (kr == YON_IHMAP_INVALID) {
            uint32_t dst = (first_free != YON_IHMAP_INVALID) ? first_free : s;
            sl[dst].key_ref = key_ref;
            sl[dst].value   = value;
            t->live++;
            if (first_free == YON_IHMAP_INVALID) t->used++;   /* fresh slot */
            return id;
        }
        if (kr == YON_IHMAP_TOMBSTONE) {
            if (first_free == YON_IHMAP_INVALID) first_free = s;
            continue;
        }
        if (kr == key_ref) { sl[s].value = value; return id; }  /* update */
    }
    if (first_free != YON_IHMAP_INVALID) {        /* all probed, reuse tombstone */
        sl[first_free].key_ref = key_ref;
        sl[first_free].value   = value;
        t->live++;
        return id;
    }
    return id;
}

double yon_rt_memo_get(double id, double key) {
    ds_ensure_init();
    yon_memo_t *t = memo_lookup(id);
    if (!t) return 0.0;
    uint32_t key_ref = ihmap_intern(key);
    yon_memo_slot_t *sl = memo_slots(t);
    uint32_t mask = t->capacity - 1u;
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t kr = sl[s].key_ref;
        if (kr == YON_IHMAP_INVALID) return 0.0;
        if (kr == YON_IHMAP_TOMBSTONE) continue;
        if (kr == key_ref) return sl[s].value;
    }
    return 0.0;
}

double yon_rt_memo_contains(double id, double key) {
    ds_ensure_init();
    yon_memo_t *t = memo_lookup(id);
    if (!t) return 0.0;
    uint32_t key_ref = ihmap_intern(key);
    yon_memo_slot_t *sl = memo_slots(t);
    uint32_t mask = t->capacity - 1u;
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t kr = sl[s].key_ref;
        if (kr == YON_IHMAP_INVALID) return 0.0;
        if (kr == YON_IHMAP_TOMBSTONE) continue;
        if (kr == key_ref) return 1.0;
    }
    return 0.0;
}

double yon_rt_memo_remove(double id, double key) {
    ds_ensure_init();
    yon_memo_t *t = memo_lookup(id);
    if (!t) return 0.0;
    uint32_t key_ref = ihmap_intern(key);
    yon_memo_slot_t *sl = memo_slots(t);
    uint32_t mask = t->capacity - 1u;
    uint32_t h = ihmap_fx(key_ref, mask);
    for (uint32_t i = 0; i <= mask; i++) {
        uint32_t s = (h + i) & mask;
        uint32_t kr = sl[s].key_ref;
        if (kr == YON_IHMAP_INVALID) return 0.0;
        if (kr == YON_IHMAP_TOMBSTONE) continue;
        if (kr == key_ref) { sl[s].key_ref = YON_IHMAP_TOMBSTONE; t->live--; return 1.0; }
    }
    return 0.0;
}

double yon_rt_memo_size(double id) {
    yon_memo_t *t = memo_lookup(id);
    if (!t) return 0.0;
    return (double)t->live;
}

/* ============================================================== */
/* Deque: double-ended queue, ring buffer on an arena strip.        */
/* capacity is a power of two so wraparound is a mask. No malloc.    */
/* ============================================================== */
#define YON_DEQUE_MAX       256u
#define YON_DEQUE_INIT_CAP  16u           /* power of two */

typedef struct {
    uint32_t buf_off;    /* strip: capacity doubles (ring)  */
    uint32_t capacity;   /* power of two                    */
    uint32_t head;       /* index of the front element      */
    uint32_t count;      /* elements present                */
    uint32_t is_used;
} yon_deque_t;

static yon_deque_t g_deques[YON_DEQUE_MAX];
static uint32_t g_n_deques = 0;

static double *deque_buf(const yon_deque_t *d) {
    return (double *)yon_xheap_strip_at(g_ds_heap, d->buf_off);
}
static yon_deque_t *deque_lookup(double id) {
    if (id < 0.5) return NULL;
    uint32_t s = (uint32_t)id;
    if (s == 0 || s > g_n_deques) return NULL;
    yon_deque_t *d = &g_deques[s - 1];
    return d->is_used ? d : NULL;
}

double yon_rt_deque_empty(void) {
    ds_ensure_init();
    ensure_init();
    if (g_n_deques >= YON_DEQUE_MAX) {
        fprintf(stderr, "[YON-RT] deque_empty: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_deques++;
    yon_deque_t *d = &g_deques[id];
    d->capacity = YON_DEQUE_INIT_CAP;
    d->buf_off = yon_xheap_strip_alloc(g_ds_heap,
                     d->capacity * (uint32_t)sizeof(double));
    if (d->buf_off == 0) {
        fprintf(stderr, "[YON-RT] deque_empty: arena exhausted\n");
        g_n_deques--;
        return 0.0;
    }
    d->head = 0; d->count = 0; d->is_used = 1;
    return (double)(id + 1);
}

static int deque_grow(yon_deque_t *d) {
    uint32_t new_cap = d->capacity * 2u;
    uint32_t off = yon_xheap_strip_alloc(g_ds_heap,
                       new_cap * (uint32_t)sizeof(double));
    if (off == 0) return 0;
    double *nb = (double *)yon_xheap_strip_at(g_ds_heap, off);
    double *ob = deque_buf(d);
    uint32_t mask = d->capacity - 1u;
    for (uint32_t i = 0; i < d->count; i++)   /* linearize from head */
        nb[i] = ob[(d->head + i) & mask];
    yon_xheap_strip_trim(g_ds_heap, d->buf_off, 0u,
                         d->capacity * (uint32_t)sizeof(double));
    d->buf_off = off; d->capacity = new_cap; d->head = 0;
    return 1;
}

double yon_rt_deque_push_back(double id, double v) {
    ds_ensure_init();
    yon_deque_t *d = (id < 0.5) ? NULL : deque_lookup(id);
    if (!d) {
        double nid = yon_rt_deque_empty();
        d = deque_lookup(nid);
        if (!d) return 0.0;
        id = nid;
    }
    if (d->count >= d->capacity) {
        if (!deque_grow(d)) return id;
    }
    double *b = deque_buf(d);
    uint32_t mask = d->capacity - 1u;
    b[(d->head + d->count) & mask] = v;
    d->count++;
    return id;
}

double yon_rt_deque_push_front(double id, double v) {
    ds_ensure_init();
    yon_deque_t *d = (id < 0.5) ? NULL : deque_lookup(id);
    if (!d) {
        double nid = yon_rt_deque_empty();
        d = deque_lookup(nid);
        if (!d) return 0.0;
        id = nid;
    }
    if (d->count >= d->capacity) {
        if (!deque_grow(d)) return id;
    }
    double *b = deque_buf(d);
    uint32_t mask = d->capacity - 1u;
    d->head = (d->head + mask) & mask;        /* (head - 1) mod capacity */
    b[d->head] = v;
    d->count++;
    return id;
}

double yon_rt_deque_pop_front(double id) {
    yon_deque_t *d = deque_lookup(id);
    if (!d || d->count == 0) return 0.0;
    double *b = deque_buf(d);
    uint32_t mask = d->capacity - 1u;
    double v = b[d->head];
    d->head = (d->head + 1u) & mask;
    d->count--;
    return v;
}

double yon_rt_deque_pop_back(double id) {
    yon_deque_t *d = deque_lookup(id);
    if (!d || d->count == 0) return 0.0;
    double *b = deque_buf(d);
    uint32_t mask = d->capacity - 1u;
    double v = b[(d->head + d->count - 1u) & mask];
    d->count--;
    return v;
}

double yon_rt_deque_peek_front(double id) {
    yon_deque_t *d = deque_lookup(id);
    if (!d || d->count == 0) return 0.0;
    return deque_buf(d)[d->head];
}
double yon_rt_deque_peek_back(double id) {
    yon_deque_t *d = deque_lookup(id);
    if (!d || d->count == 0) return 0.0;
    uint32_t mask = d->capacity - 1u;
    return deque_buf(d)[(d->head + d->count - 1u) & mask];
}
double yon_rt_deque_size(double id) {
    yon_deque_t *d = deque_lookup(id);
    return d ? (double)d->count : 0.0;
}

/* ============================================================== */
/* PriorityQueue: binary min-heap on an arena strip. No malloc.     */
/* The double value is its own priority; pop_min removes the least. */
/* ============================================================== */
#define YON_PQ_MAX       256u
#define YON_PQ_INIT_CAP  16u

typedef struct {
    uint32_t buf_off;    /* strip: capacity doubles (binary heap) */
    uint32_t capacity;
    uint32_t count;
    uint32_t is_used;
} yon_pq_t;

static yon_pq_t g_pqs[YON_PQ_MAX];
static uint32_t g_n_pqs = 0;

static double *pq_buf(const yon_pq_t *q) {
    return (double *)yon_xheap_strip_at(g_ds_heap, q->buf_off);
}
static yon_pq_t *pq_lookup(double id) {
    if (id < 0.5) return NULL;
    uint32_t s = (uint32_t)id;
    if (s == 0 || s > g_n_pqs) return NULL;
    yon_pq_t *q = &g_pqs[s - 1];
    return q->is_used ? q : NULL;
}

double yon_rt_pq_empty(void) {
    ds_ensure_init();
    ensure_init();
    if (g_n_pqs >= YON_PQ_MAX) {
        fprintf(stderr, "[YON-RT] pq_empty: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_pqs++;
    yon_pq_t *q = &g_pqs[id];
    q->capacity = YON_PQ_INIT_CAP;
    q->buf_off = yon_xheap_strip_alloc(g_ds_heap,
                     q->capacity * (uint32_t)sizeof(double));
    if (q->buf_off == 0) {
        fprintf(stderr, "[YON-RT] pq_empty: arena exhausted\n");
        g_n_pqs--;
        return 0.0;
    }
    q->count = 0;
    q->is_used = 1;
    return (double)(id + 1);
}

static int pq_grow(yon_pq_t *q) {
    uint32_t new_cap = q->capacity * 2u;
    uint32_t off = yon_xheap_strip_alloc(g_ds_heap,
                       new_cap * (uint32_t)sizeof(double));
    if (off == 0) return 0;
    double *nb = (double *)yon_xheap_strip_at(g_ds_heap, off);
    double *ob = pq_buf(q);
    for (uint32_t i = 0; i < q->count; i++) nb[i] = ob[i];
    yon_xheap_strip_trim(g_ds_heap, q->buf_off, 0u,
                         q->capacity * (uint32_t)sizeof(double));
    q->buf_off = off;
    q->capacity = new_cap;
    return 1;
}

double yon_rt_pq_push(double id, double v) {
    ds_ensure_init();
    yon_pq_t *q = (id < 0.5) ? NULL : pq_lookup(id);
    if (!q) {
        double nid = yon_rt_pq_empty();
        q = pq_lookup(nid);
        if (!q) return 0.0;
        id = nid;
    }
    if (q->count >= q->capacity) {
        if (!pq_grow(q)) return id;
    }
    double *b = pq_buf(q);
    uint32_t i = q->count;
    b[i] = v;
    while (i > 0) {                       /* sift up */
        uint32_t p = (i - 1u) / 2u;
        if (b[p] <= b[i]) break;
        double t = b[p]; b[p] = b[i]; b[i] = t;
        i = p;
    }
    q->count++;
    return id;
}

double yon_rt_pq_pop_min(double id) {
    yon_pq_t *q = pq_lookup(id);
    if (!q || q->count == 0) return 0.0;
    double *b = pq_buf(q);
    double mn = b[0];
    q->count--;
    b[0] = b[q->count];
    uint32_t i = 0;
    for (;;) {                            /* sift down */
        uint32_t l = 2u * i + 1u, r = 2u * i + 2u, sm = i;
        if (l < q->count && b[l] < b[sm]) sm = l;
        if (r < q->count && b[r] < b[sm]) sm = r;
        if (sm == i) break;
        double t = b[sm]; b[sm] = b[i]; b[i] = t;
        i = sm;
    }
    return mn;
}

double yon_rt_pq_peek_min(double id) {
    yon_pq_t *q = pq_lookup(id);
    if (!q || q->count == 0) return 0.0;
    return pq_buf(q)[0];
}
double yon_rt_pq_size(double id) {
    yon_pq_t *q = pq_lookup(id);
    return q ? (double)q->count : 0.0;
}

/* ============================================================== */
/* XRelFrame: a partition of the type-2 shell, represented by its   */
/* canonical projection c, which sends a point to the representative */
/* of its class: the member with the smallest MPHF index. So         */
/* c(c(v)) = c(v). A frame is a value, its handle the table          */
/* MPHF index -> index of the representative, mapped once and never  */
/* written after it is built.                                        */
/*   discrete: the finest frame, each point its own class; c is the  */
/*     identity and has no table (handle 0).                         */
/*   whole: the coarsest frame, one class.                           */
/*   curtis: the frame of the 26 Curtis octads, precomputed.         */
/*   refine(f, r): each class of f split by the type of v ^ r, the   */
/*     meet of f with the partition by r. Refining the discrete      */
/*     frame leaves it discrete. There is no bound on the number of  */
/*     references: a class is the pair (class in f, type), not a     */
/*     packed tuple.                                                 */
/* The sign never changes a type, so a frame made from references    */
/* holds v and -v in one class: it is at best as fine as +-v.        */
/* ============================================================== */

typedef struct { uint64_t cls; uint32_t idx; } xframe_ci_t;
static int xframe_ci_cmp(const void *a, const void *b) {
    const xframe_ci_t *x = (const xframe_ci_t *)a;
    const xframe_ci_t *y = (const xframe_ci_t *)b;
    if (x->cls != y->cls) return (x->cls > y->cls) - (x->cls < y->cls);
    return (x->idx > y->idx) - (x->idx < y->idx);
}

static const uint32_t g_xframe_whole[YON_LEECH_TYPE2_COUNT];   /* all zero: one class */

int64_t yon_rt_xframe_discrete(void) { return 0; }
int64_t yon_rt_xframe_whole(void)    { return (int64_t)(intptr_t)g_xframe_whole; }
int64_t yon_rt_xframe_curtis(void)   { return (int64_t)(intptr_t)YON_CURTIS_CANON_IDX; }

int64_t yon_rt_xframe_refine(int64_t f, int64_t r) {
    extern uint32_t gen_leech2_type(uint64_t);
    if (f == 0) return 0;
    const uint32_t *parent = (const uint32_t *)(intptr_t)f;
    uint32_t ref = (uint32_t)r & YON_XCOORD_VALID_MASK;
    uint32_t n = YON_LEECH_TYPE2_COUNT;
    xframe_ci_t *ci = (xframe_ci_t *)yon_map((size_t)n * sizeof(xframe_ci_t));
    for (uint32_t i = 0; i < n; i++) {
        uint32_t v = yon_mphf_unindex(i);
        uint32_t t = gen_leech2_type((uint64_t)((v ^ ref) & YON_XCOORD_VALID_MASK)) & 0x7u;
        ci[i].cls = ((uint64_t)parent[i] << 3) | t;
        ci[i].idx = i;
    }
    qsort(ci, n, sizeof(xframe_ci_t), xframe_ci_cmp);
    uint32_t *canon = (uint32_t *)yon_map((size_t)n * sizeof(uint32_t));
    for (uint32_t g = 0; g < n;) {
        uint32_t rep = ci[g].idx, h = g;   /* the first of a class has the smallest index */
        while (h < n && ci[h].cls == ci[g].cls) canon[ci[h++].idx] = rep;
        g = h;
    }
    yon_unmap(ci, (size_t)n * sizeof(xframe_ci_t));
    return (int64_t)(intptr_t)canon;
}

int64_t yon_rt_xframe_canon(int64_t f, int64_t p) {
    if (f == 0) return p;
    const uint32_t *canon = (const uint32_t *)(intptr_t)f;
    uint32_t idx = yon_mphf_index((uint32_t)p & YON_XCOORD_VALID_MASK);
    return (int64_t)yon_mphf_unindex(canon[idx]);
}

/* ============================================================== */
/* XRelMap / XRelSet: the collections of the Leech heap. The same   */
/* semantics as HashMap / HashSet (a map from keys to values, a set */
/* without duplicates; values: set and add return a new collection) */
/* on the one trie of yon_trie.c, with the Leech node store and the */
/* lattice route: a LatticePoint key by its index on the shell, any */
/* other key by the hash of its bits. A key is identified by its    */
/* bits. A handle is the name of the root plus one; 0.0 is the empty */
/* collection. A set is a map whose values are not read.            */
/* ============================================================== */
/* A handle names a node of one Space's store: (Space << 37 | name) + 1, an
 * exact integer below 2^53 inside the f64 (never a pattern of bits, so no
 * NaN and == compares names). Read in another Space it is a declared error,
 * never a node of that Space read by mistake. */
#define XREL_NAME_BITS 37u
static uint32_t xrel_root(double handle) {
    if (handle == 0.0) return leech_empty();
    if (!(handle >= 1.0 && handle <= 9007199254740992.0 && handle == (double)(uint64_t)handle)) {
        yon_rt_refuse_with(YON_REFUSAL_NotACollection, yon_refusal_real(handle), 0, 0);
    }
    uint64_t h = (uint64_t)handle - 1u;
    uint32_t space = (uint32_t)(h >> XREL_NAME_BITS);
    uint64_t k = h & ((1ull << XREL_NAME_BITS) - 1u);
    if (space != yon_leech_current()) {
        yon_rt_refuse_with(YON_REFUSAL_CollectionOfAnotherSpace, space, yon_leech_current(), 0);
    }
    if (k > 0xFFFFFFFFull || yon_leech_at((uint32_t)k) == NULL) {
        yon_rt_refuse_with(YON_REFUSAL_NotACollection, yon_refusal_real(handle), 0, 0);
    }
    return (uint32_t)k;
}
static double xrel_handle(uint32_t root) {
    return (double)((((uint64_t)yon_leech_current()) << XREL_NAME_BITS) | root) + 1.0;
}

double yon_rt_xrelmap_empty(void) { return xrel_handle(leech_empty()); }
double yon_rt_xrelmap_set(double m, double key, double value) {
    return xrel_handle(yon_trie_put(&g_leech_store, &g_lattice_router, xrel_root(m),
                                    key_bits(key), key_bits(value)));
}
double yon_rt_xrelmap_has(double m, double key) {
    return yon_trie_find(&g_leech_store, &g_lattice_router, xrel_root(m), key_bits(key), NULL)
           ? 1.0 : 0.0;
}
/* The value at a key the map holds; for a key it does not hold it stops the
 * program (the place's `get` asks `has` first and answers Absent). */
double yon_rt_xrelmap_value(double m, double key) {
    uint64_t v;
    if (!yon_trie_find(&g_leech_store, &g_lattice_router, xrel_root(m), key_bits(key), &v)) {
        yon_rt_refuse_with(YON_REFUSAL_NoValueAtKey, yon_refusal_real(key), 0, 0);
    }
    return bits_value(v);
}
double yon_rt_xrelmap_size(double m) {
    return (double)yon_trie_size(&g_leech_store, xrel_root(m));
}

double yon_rt_xrelset_empty(void) { return yon_rt_xrelmap_empty(); }
double yon_rt_xrelset_add(double s, double x) { return yon_rt_xrelmap_set(s, x, 1.0); }
double yon_rt_xrelset_contains(double s, double x) { return yon_rt_xrelmap_has(s, x); }
double yon_rt_xrelset_size(double s) { return yon_rt_xrelmap_size(s); }
/* union and intersection merge the two tries, reusing what they share */
double yon_rt_xrelset_union(double a, double b) {
    return xrel_handle(yon_trie_union(&g_leech_store, &g_lattice_router, xrel_root(a), xrel_root(b)));
}
double yon_rt_xrelset_intersect(double a, double b) {
    return xrel_handle(yon_trie_intersect(&g_leech_store, &g_lattice_router, xrel_root(a), xrel_root(b)));
}

/* ============================================================== */
/* XTower: stateless stabilizer-tower classifier for a single      */
/* type-2 point along the nested chain Co0 > N > M24 > id.         */
/*   level 0 (Co0):  1 class      -> always 0                       */
/*   level 1 (N):    3 classes    -> subtype shape {0x20,0x21,0x22} */
/*   level 2 (M24):  12 classes   -> pure M24 orbit                 */
/*   level 3 (id):   196560       -> MPHF index                     */
/* Each level refines the previous: a subgroup's orbits split the   */
/* group's orbits (M24 subset N subset Co0), so the chain is a true */
/* refinement. Pure geometric projection: no state, no allocation,  */
/* no arena. If persistence of pruning is ever needed it is layered */
/* on top via XRelMap, never inside this module.                    */
/* ============================================================== */
#define YON_XTOWER_DEPTH 4u

extern uint32_t gen_leech2_subtype(uint64_t v2);
extern uint32_t yon_leech_m24_orbit_pure(uint32_t point);

/* Class of a type-2 point at the given tower level; -1 if not type-2. */
double yon_rt_xtower_class(double point, double level) {
    uint32_t v = (uint32_t)point & 0x1FFFFFFu;
    uint32_t st = gen_leech2_subtype((uint64_t)v);
    if ((st >> 4) != 2u) return -1.0;                       /* not type-2 */
    uint32_t lvl = (level < 0.0) ? 0u : (uint32_t)level;
    switch (lvl) {
        case 0:  return 0.0;                                /* Co0: one class */
        case 1:  return (double)(st & 0xFu);                /* N: shape 0/1/2 */
        case 2:  return (double)yon_leech_m24_orbit_pure(v);/* M24: 0..11 */
        default: return (double)yon_mphf_index((yon_xcoord_t)v); /* identity */
    }
}

/* 1.0 if a and b fall in the same class at the given level (same branch up
 * to that depth, by refinement); -1.0 if either is not type-2. */
double yon_rt_xtower_same_branch(double a, double b, double level) {
    double ca = yon_rt_xtower_class(a, level);
    double cb = yon_rt_xtower_class(b, level);
    if (ca < 0.0 || cb < 0.0) return -1.0;
    return (ca == cb) ? 1.0 : 0.0;
}

/* Number of classes at a level: 1 / 3 / 12 / 196560. */
double yon_rt_xtower_width(double level) {
    uint32_t lvl = (level < 0.0) ? 0u : (uint32_t)level;
    switch (lvl) {
        case 0:  return 1.0;
        case 1:  return 3.0;
        case 2:  return 12.0;
        default: return (double)YON_LEECH_TYPE2_COUNT;
    }
}

/* Depth of the tower (number of levels, Co0..id). */
double yon_rt_xtower_depth(void) { return (double)YON_XTOWER_DEPTH; }

/* ============================================================== */
/* XSimplex: stateless classifier for a configuration of type-2    */
/* points by the multiset of its pairwise edge subtypes            */
/* subtype(v_i ^ v_j). Co2-invariant: g fixing the vertices' frame */
/* leaves each subtype unchanged. The edge invariant is the full   */
/* leech2 subtype (12 classes realized for a pair of type-2),       */
/* mapped to a dense index 0..11; this is strictly finer than the  */
/* coarse type (4 shells) and is leech2-native (no sign lift). The */
/* sign (real scalar product) is a complementary refinement added  */
/* later by the cartesian lift. Pure projection, no state, no       */
/* allocation.                                                     */
/*   pair:     edge class in 0..11 (dense subtype)                 */
/*   triangle: canonical key of the sorted 3-edge multiset         */
/* ============================================================== */

/* Dense map of the 12 subtypes realized by v^w (v,w type-2) to 0..11.
 * Entry 0 means "not one of the 12" (default); stored value is index+1. */
static const unsigned char XSIMPLEX_ST[256] = {
    [0x00] = 1,  [0x20] = 2,  [0x21] = 3,  [0x22] = 4,
    [0x31] = 5,  [0x33] = 6,  [0x34] = 7,  [0x40] = 8,
    [0x42] = 9,  [0x43] = 10, [0x44] = 11, [0x48] = 12,
};

static int xsimplex_is_t2(uint32_t v) {
    return (gen_leech2_subtype((uint64_t)v) >> 4) == 2u;
}
/* Dense subtype class 0..11 of the edge a^b, or -1 if outside the 12. */
static int xsimplex_edge(uint32_t a, uint32_t b) {
    uint32_t st = gen_leech2_subtype((uint64_t)((a ^ b) & 0x1FFFFFFu)) & 0xFFu;
    int d = XSIMPLEX_ST[st];
    return d == 0 ? -1 : d - 1;
}

/* Edge class of a pair (v,w): dense subtype(v^w) in 0..11; -1 if not both
 * type-2 or the subtype is outside the realized 12. */
double yon_rt_xsimplex_pair(double vd, double wd) {
    uint32_t v = (uint32_t)vd & 0x1FFFFFFu, w = (uint32_t)wd & 0x1FFFFFFu;
    if (!xsimplex_is_t2(v) || !xsimplex_is_t2(w)) return -1.0;
    return (double)xsimplex_edge(v, w);
}

/* Triangle class of (u,v,w): canonical key of the sorted multiset of the three
 * pairwise edge subtypes (each 0..11), packed as e0*144 + e1*12 + e2; -1 if any
 * vertex is not type-2 or any edge is outside the 12. Vertex-permutation- and
 * Co2-invariant. */
double yon_rt_xsimplex_triangle(double ud, double vd, double wd) {
    uint32_t u = (uint32_t)ud & 0x1FFFFFFu, v = (uint32_t)vd & 0x1FFFFFFu,
             w = (uint32_t)wd & 0x1FFFFFFu;
    if (!xsimplex_is_t2(u) || !xsimplex_is_t2(v) || !xsimplex_is_t2(w)) return -1.0;
    int e0 = xsimplex_edge(u, v), e1 = xsimplex_edge(v, w), e2 = xsimplex_edge(u, w);
    if (e0 < 0 || e1 < 0 || e2 < 0) return -1.0;
    int t;
    if (e0 > e1) { t = e0; e0 = e1; e1 = t; }
    if (e1 > e2) { t = e1; e1 = e2; e2 = t; }
    if (e0 > e1) { t = e0; e0 = e1; e1 = t; }
    return (double)(e0 * 144 + e1 * 12 + e2);  /* canonical sorted key */
}

/* Holonomy of the triangle (u,v,w): sgn<u,v>*sgn<v,w>*sgn<w,u>, in {-1,0,1}.
 * The per-edge sign is gauge (flipping a vertex's representative flips the two
 * edges meeting it), so the product over the cycle is gauge-free, hence
 * Co0-invariant (verified: 0 deviations over 2e6 random triangles, while the
 * single-edge sign deviates ~26% of the time, by pure global sign). Returns 0
 * if any edge product vanishes (<.,.>=0) or a vertex is not a decodable
 * type-2. */
extern int yon_leech2_signed_product(uint32_t v, uint32_t w);

double yon_rt_xsimplex_omega(double ud, double vd, double wd) {
    uint32_t u = (uint32_t)ud & 0x1FFFFFFu, v = (uint32_t)vd & 0x1FFFFFFu,
             w = (uint32_t)wd & 0x1FFFFFFu;
    if (!xsimplex_is_t2(u) || !xsimplex_is_t2(v) || !xsimplex_is_t2(w)) return 0.0;
    int a = yon_leech2_signed_product(u, v);
    int b = yon_leech2_signed_product(v, w);
    int c = yon_leech2_signed_product(w, u);
    int s = ((a > 0) - (a < 0)) * ((b > 0) - (b < 0)) * ((c > 0) - (c < 0));
    return (double)s;
}

/* Fine triangle class: the Co2-invariant subtype key refined by the
 * Co0-invariant holonomy. Packed as triangle_key*3 + (omega+1), so omega in
 * {-1,0,1} maps to {0,1,2}. -1 if the plain triangle is invalid. */
double yon_rt_xsimplex_triangle_fine(double ud, double vd, double wd) {
    double tri = yon_rt_xsimplex_triangle(ud, vd, wd);
    if (tri < 0.0) return -1.0;
    double om = yon_rt_xsimplex_omega(ud, vd, wd);
    return tri * 3.0 + (om + 1.0);
}

double yon_rt_xsimplex_pair_width(void)     { return 12.0; }  /* dense subtypes */
double yon_rt_xsimplex_triangle_width(void) { return 95.0; }  /* realized keys (sampled) */
double yon_rt_xsimplex_triangle_fine_width(void) { return 144.0; }  /* subtype x holonomy (sampled) */

/* ============================================================== */
/* XSimplex histogram container: a shape spectrum over the finite   */
/* alphabet of Co0/Co2 edge classes, living entirely on the Leech.  */
/* Each of the 12 edge classes gets a canonical type-2 REPRESENTATIVE */
/* -- the MPHF-minimal point r such that edge(anchor, r) = class --   */
/* and the per-class count lives inline in that representative's      */
/* arena slot via put_repr/get_repr, the same lattice store XRelMap   */
/* uses. No inline C array: the key is a point of Lambda_2, the value */
/* sits on the xheap-backed arena. The public index 0..11 is only the */
/* interface; the datum lives on the lattice. O(1) add and read.      */
/* ============================================================== */
#define YON_XSIMPLEX_HIST_MAX     256u
#define YON_XSIMPLEX_EDGE_CLASSES 12

/* canonical type-2 representative of each edge class, derived from the lattice */
static uint32_t g_xsimplex_edge_rep[YON_XSIMPLEX_EDGE_CLASSES];
static int      g_xsimplex_edge_rep_ready = 0;

static void xsimplex_edge_reps_init(void) {
    if (g_xsimplex_edge_rep_ready) return;
    for (int c = 0; c < YON_XSIMPLEX_EDGE_CLASSES; c++) g_xsimplex_edge_rep[c] = 0xFFFFFFFFu;
    uint32_t anchor = (uint32_t)yon_mphf_unindex(0);   /* fixed type-2 anchor */
    int found = 0;
    for (uint32_t i = 1; i < YON_LEECH_TYPE2_COUNT && found < YON_XSIMPLEX_EDGE_CLASSES; i++) {
        uint32_t r = (uint32_t)yon_mphf_unindex(i);
        double cd = yon_rt_xsimplex_pair((double)anchor, (double)r);
        if (cd < 0.0) continue;
        int c = (int)cd;
        if (c >= 0 && c < YON_XSIMPLEX_EDGE_CLASSES && g_xsimplex_edge_rep[c] == 0xFFFFFFFFu) {
            g_xsimplex_edge_rep[c] = r; found++;
        }
    }
    g_xsimplex_edge_rep_ready = 1;
}

typedef struct {
    ds_arena_t *arena;   /* lattice slot store: rep(class) -> count, inline repr */
    uint32_t    is_used;
} yon_xsimplex_hist_t;

static yon_xsimplex_hist_t g_xsimplex_hist[YON_XSIMPLEX_HIST_MAX];
static uint32_t g_n_xsimplex_hist = 0;

static yon_xsimplex_hist_t *xsimplex_hist_lookup(double id) {
    if (id < 0.5) return NULL;
    uint32_t s = (uint32_t)id;
    if (s == 0 || s > g_n_xsimplex_hist) return NULL;
    yon_xsimplex_hist_t *h = &g_xsimplex_hist[s - 1];
    return h->is_used ? h : NULL;
}

double yon_rt_xsimplex_empty(void) {
    ds_ensure_init();
    xsimplex_edge_reps_init();
    if (g_n_xsimplex_hist >= YON_XSIMPLEX_HIST_MAX) {
        fprintf(stderr, "[YON-RT] xsimplex_empty: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_xsimplex_hist++;
    yon_xsimplex_hist_t *h = &g_xsimplex_hist[id];
    h->arena = yon_arena_create(g_ds_heap);
    h->is_used = 1;
    return (double)(id + 1);
}

/* read the count of edge class c from its representative's lattice slot */
static uint64_t xsimplex_bin_get(yon_xsimplex_hist_t *h, int c) {
    uint32_t rep = g_xsimplex_edge_rep[c];
    if (rep == 0xFFFFFFFFu) return 0;
    uint64_t count = 0;
    return yon_arena_get_value(h->arena, (yon_xcoord_t)rep, &count) ? count : 0;
}

/* add the pair (a,b): classify its edge (0..11), bump that class's lattice slot.
 * Edges outside the realized 12 (or not both type-2) are ignored. Returns id. */
double yon_rt_xsimplex_add(double id, double ad, double bd) {
    yon_xsimplex_hist_t *h = xsimplex_hist_lookup(id);
    if (!h) return 0.0;
    double cls = yon_rt_xsimplex_pair(ad, bd);   /* 0..11, or -1.0 */
    if (cls >= 0.0) {
        int c = (int)cls;
        if (c >= 0 && c < YON_XSIMPLEX_EDGE_CLASSES) {
            uint32_t rep = g_xsimplex_edge_rep[c];
            if (rep != 0xFFFFFFFFu) {
                uint64_t cur = xsimplex_bin_get(h, c);
                yon_arena_put_value(h->arena, (yon_xcoord_t)rep, cur + 1);
            }
        }
    }
    return id;
}

double yon_rt_xsimplex_count(double id, double kd) {
    yon_xsimplex_hist_t *h = xsimplex_hist_lookup(id);
    if (!h) return 0.0;
    int k = (int)kd;
    if (k < 0 || k >= YON_XSIMPLEX_EDGE_CLASSES) return 0.0;
    return (double)xsimplex_bin_get(h, k);
}

double yon_rt_xsimplex_dominant(double id) {
    yon_xsimplex_hist_t *h = xsimplex_hist_lookup(id);
    if (!h) return -1.0;
    int best = -1; uint64_t bc = 0;
    for (int c = 0; c < YON_XSIMPLEX_EDGE_CLASSES; c++) {
        uint64_t v = xsimplex_bin_get(h, c);
        if (v > bc) { bc = v; best = c; }
    }
    return (double)best;
}

double yon_rt_xsimplex_size(double id) {
    yon_xsimplex_hist_t *h = xsimplex_hist_lookup(id);
    if (!h) return 0.0;
    uint64_t tot = 0;
    for (int c = 0; c < YON_XSIMPLEX_EDGE_CLASSES; c++) tot += xsimplex_bin_get(h, c);
    return (double)tot;
}



/* ============================================================== */
/* FrozenMap: immutable map with FKS two-level perfect hashing,     */
/* built from an IndexedHeapMap. O(1) worst-case lookup (two        */
/* multiply-shift hashes, no probing). All tables on arena strips,  */
/* no malloc. Level 1 sends n keys into m=pow2(n) buckets with sum  */
/* of squares <= 4n; each bucket of b keys gets a b^2-slot table     */
/* with a collision-free second hash. Read-only after build.        */
/* ============================================================== */
#define YON_FROZEN_MAX  256u

typedef struct {
    uint32_t l2_off;     /* offset (in entries) into the level-2 strip */
    uint32_t shift2;     /* 64 - log2(s_i); 64 = single-slot (pos 0)   */
    uint64_t a2;         /* odd multiplier for this bucket             */
} yon_fks_bucket_t;

typedef struct {
    uint32_t buckets_off;  /* strip: m yon_fks_bucket_t          */
    uint32_t l2_off;       /* strip: total yon_ihmap_entry_t     */
    uint32_t m;            /* level-1 bucket count (power of two) */
    uint32_t shift1;       /* 64 - log2(m)                       */
    uint64_t a1;           /* level-1 odd multiplier             */
    uint32_t n;            /* live entries                       */
    uint32_t is_used;
} yon_frozen_t;

static yon_frozen_t g_frozens[YON_FROZEN_MAX];
static uint32_t g_n_frozens = 0;

static uint64_t fks_rng(uint64_t *st) {           /* splitmix64 */
    uint64_t z = (*st += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}
static uint32_t fks_pow2_ceil(uint32_t x) {
    uint32_t p = 1u;
    while (p < x) p <<= 1;
    return p;
}
static uint32_t fks_log2(uint32_t p) {
    uint32_t b = 0u;
    while ((1u << b) < p) b++;
    return b;
}
static yon_fks_bucket_t *frozen_buckets(const yon_frozen_t *f) {
    return (yon_fks_bucket_t *)yon_xheap_strip_at(g_ds_heap, f->buckets_off);
}
static yon_ihmap_entry_t *frozen_l2(const yon_frozen_t *f) {
    return (yon_ihmap_entry_t *)yon_xheap_strip_at(g_ds_heap, f->l2_off);
}
static yon_frozen_t *frozen_lookup(double id) {
    if (id < 0.5) return NULL;
    uint32_t s = (uint32_t)id;
    if (s == 0 || s > g_n_frozens) return NULL;
    yon_frozen_t *f = &g_frozens[s - 1];
    return f->is_used ? f : NULL;
}

/* level-2 position: shift2 == 64 means a single-slot bucket (pos 0),
 * avoiding an undefined >> 64. */
static inline uint32_t fks_pos(uint32_t key_ref, uint64_t a2, uint32_t shift2) {
    if (shift2 >= 64u) return 0u;
    return (uint32_t)(((uint64_t)key_ref * a2) >> shift2);
}

double yon_rt_frozen_from_indexed(double src_id) {
    ds_ensure_init();
    ensure_init();
    yon_ihmap_t *src = ihmap_lookup(src_id);
    if (!src) return 0.0;
    if (g_n_frozens >= YON_FROZEN_MAX) {
        fprintf(stderr, "[YON-RT] frozen: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_frozens++;
    yon_frozen_t *f = &g_frozens[id];
    uint32_t n = src->live;
    f->n = n;

    if (n == 0) {
        f->m = 1u; f->shift1 = 64u; f->a1 = 1ull;
        f->buckets_off = yon_xheap_strip_alloc(g_ds_heap, (uint32_t)sizeof(yon_fks_bucket_t));
        f->l2_off = yon_xheap_strip_alloc(g_ds_heap, (uint32_t)sizeof(yon_ihmap_entry_t));
        yon_fks_bucket_t *bk0 = frozen_buckets(f);
        bk0[0].l2_off = 0u; bk0[0].shift2 = 64u; bk0[0].a2 = 1ull;
        f->is_used = 1;
        return (double)(id + 1);
    }

    /* copy live (key_ref, value) into a temp strip */
    uint32_t keys_off = yon_xheap_strip_alloc(g_ds_heap,
                            n * (uint32_t)sizeof(yon_ihmap_entry_t));
    yon_ihmap_entry_t *ek = (yon_ihmap_entry_t *)yon_xheap_strip_at(g_ds_heap, keys_off);
    {
        yon_ihmap_entry_t *se = ihmap_entries(src);
        uint32_t w = 0;
        for (uint32_t i = 0; i < src->n; i++) {
            if (se[i].key_ref != YON_IHMAP_TOMBSTONE) ek[w++] = se[i];
        }
    }

    uint32_t m = fks_pow2_ceil(n);
    uint32_t shift1 = 64u - fks_log2(m);
    uint32_t cnt_off = yon_xheap_strip_alloc(g_ds_heap, m * (uint32_t)sizeof(uint32_t));
    uint32_t *cnt = (uint32_t *)yon_xheap_strip_at(g_ds_heap, cnt_off);

    /* level 1: retry a1 until sum of bucket-square sizes <= 4n */
    uint64_t rng = 0x243F6A8885A308D3ull ^ ((uint64_t)id << 40);
    uint64_t a1 = 1ull;
    for (;;) {
        a1 = fks_rng(&rng) | 1ull;
        for (uint32_t i = 0; i < m; i++) cnt[i] = 0u;
        for (uint32_t i = 0; i < n; i++) {
            uint32_t b = (uint32_t)(((uint64_t)ek[i].key_ref * a1) >> shift1);
            cnt[b]++;
        }
        uint64_t sumsq = 0;
        for (uint32_t i = 0; i < m; i++) sumsq += (uint64_t)cnt[i] * cnt[i];
        if (sumsq <= 4ull * n) break;
    }

    /* level-2 layout: each bucket gets pow2(b^2) slots */
    uint32_t buckets_off = yon_xheap_strip_alloc(g_ds_heap,
                               m * (uint32_t)sizeof(yon_fks_bucket_t));
    yon_fks_bucket_t *bk = (yon_fks_bucket_t *)yon_xheap_strip_at(g_ds_heap, buckets_off);
    uint32_t total = 0;
    for (uint32_t i = 0; i < m; i++) {
        uint32_t bi = cnt[i];
        uint32_t s = (bi <= 1u) ? bi : fks_pow2_ceil(bi * bi);
        bk[i].l2_off = total;
        bk[i].shift2 = (s <= 1u) ? 64u : (64u - fks_log2(s));
        bk[i].a2 = 1ull;
        total += s;
    }
    uint32_t l2_off = yon_xheap_strip_alloc(g_ds_heap,
                          (total ? total : 1u) * (uint32_t)sizeof(yon_ihmap_entry_t));
    yon_ihmap_entry_t *l2 = (yon_ihmap_entry_t *)yon_xheap_strip_at(g_ds_heap, l2_off);
    for (uint32_t i = 0; i < total; i++) l2[i].key_ref = YON_IHMAP_INVALID;

    /* Group entry indices by their level-1 bucket in a single O(n) counting
     * pass, so the fill below walks each bucket's own members only and the
     * build is O(n) rather than re-scanning all n keys per bucket. */
    uint32_t starts_off = yon_xheap_strip_alloc(g_ds_heap, m * (uint32_t)sizeof(uint32_t));
    uint32_t cur_off    = yon_xheap_strip_alloc(g_ds_heap, m * (uint32_t)sizeof(uint32_t));
    uint32_t order_off  = yon_xheap_strip_alloc(g_ds_heap, n * (uint32_t)sizeof(uint32_t));
    uint32_t *starts = (uint32_t *)yon_xheap_strip_at(g_ds_heap, starts_off);
    uint32_t *cur    = (uint32_t *)yon_xheap_strip_at(g_ds_heap, cur_off);
    uint32_t *order  = (uint32_t *)yon_xheap_strip_at(g_ds_heap, order_off);
    { uint32_t acc0 = 0;
      for (uint32_t i = 0; i < m; i++) { starts[i] = acc0; cur[i] = acc0; acc0 += cnt[i]; } }
    for (uint32_t i = 0; i < n; i++) {
        uint32_t b = (uint32_t)(((uint64_t)ek[i].key_ref * a1) >> shift1);
        order[cur[b]++] = i;
    }

    /* fill each bucket with a collision-free a2 */
    for (uint32_t bi = 0; bi < m; bi++) {
        uint32_t bcount = cnt[bi];
        if (bcount == 0u) continue;
        uint32_t s = (bcount <= 1u) ? bcount : fks_pow2_ceil(bcount * bcount);
        uint32_t shift2 = bk[bi].shift2;
        uint32_t base = bk[bi].l2_off;
        uint32_t gstart = starts[bi];
        for (;;) {
            uint64_t a2 = fks_rng(&rng) | 1ull;
            for (uint32_t j = 0; j < s; j++) l2[base + j].key_ref = YON_IHMAP_INVALID;
            int ok = 1;
            for (uint32_t t = 0; t < bcount; t++) {
                uint32_t i = order[gstart + t];
                uint32_t pos = fks_pos(ek[i].key_ref, a2, shift2);
                if (l2[base + pos].key_ref != YON_IHMAP_INVALID) { ok = 0; break; }
                l2[base + pos] = ek[i];
            }
            if (ok) { bk[bi].a2 = a2; break; }
        }
    }

    /* trim the temp strips (counts, grouping, key copy); best-effort whole pages */
    yon_xheap_strip_trim(g_ds_heap, order_off, 0u, n * (uint32_t)sizeof(uint32_t));
    yon_xheap_strip_trim(g_ds_heap, cur_off, 0u, m * (uint32_t)sizeof(uint32_t));
    yon_xheap_strip_trim(g_ds_heap, starts_off, 0u, m * (uint32_t)sizeof(uint32_t));
    yon_xheap_strip_trim(g_ds_heap, cnt_off, 0u, m * (uint32_t)sizeof(uint32_t));
    yon_xheap_strip_trim(g_ds_heap, keys_off, 0u, n * (uint32_t)sizeof(yon_ihmap_entry_t));

    f->buckets_off = buckets_off;
    f->l2_off = l2_off;
    f->m = m;
    f->shift1 = shift1;
    f->a1 = a1;
    f->is_used = 1;
    return (double)(id + 1);
}

double yon_rt_frozen_get(double id, double key) {
    ds_ensure_init();
    yon_frozen_t *f = frozen_lookup(id);
    if (!f || f->n == 0) return 0.0;
    uint32_t kr = ihmap_intern(key);
    yon_fks_bucket_t *bk = frozen_buckets(f);
    uint32_t b1 = (uint32_t)(((uint64_t)kr * f->a1) >> f->shift1);
    yon_fks_bucket_t *bb = &bk[b1];
    uint32_t pos = fks_pos(kr, bb->a2, bb->shift2);
    yon_ihmap_entry_t *e = &frozen_l2(f)[bb->l2_off + pos];
    return (e->key_ref == kr) ? e->value : 0.0;
}

double yon_rt_frozen_contains(double id, double key) {
    ds_ensure_init();
    yon_frozen_t *f = frozen_lookup(id);
    if (!f || f->n == 0) return 0.0;
    uint32_t kr = ihmap_intern(key);
    yon_fks_bucket_t *bk = frozen_buckets(f);
    uint32_t b1 = (uint32_t)(((uint64_t)kr * f->a1) >> f->shift1);
    yon_fks_bucket_t *bb = &bk[b1];
    uint32_t pos = fks_pos(kr, bb->a2, bb->shift2);
    yon_ihmap_entry_t *e = &frozen_l2(f)[bb->l2_off + pos];
    return (e->key_ref == kr) ? 1.0 : 0.0;
}

double yon_rt_frozen_size(double id) {
    yon_frozen_t *f = frozen_lookup(id);
    return f ? (double)f->n : 0.0;
}

/* ---- XSet -------------------------------------------------------- */
/* MPHF-backed set: elements are type-2 xcoords of the 24D Leech lattice.
 * Backing: a bitmap of 196560 bits (= 24570 bytes = ~24 KB) per set.
 *
 * Operations:
 *   add(s, xcoord)        : bit[mphf_index(xcoord)] = 1                 O(1)
 *   contains(s, xcoord)   : bit[mphf_index(xcoord)] == 1                O(1)
 *   size(s)               : popcount over the 3072 uint64 chunks         O(196560/64)
 *   union(s1, s2)         : parallel bit-OR over 3072 uint64             O(3072)
 *   intersect(s1, s2)     : parallel bit-AND over 3072 uint64            O(3072)
 *   to_list(s)            : iterate bits, yields the original xcoords    O(196560)
 *
 * Limit: xcoord must be a valid type-2 vector (checked via MPHF). A non-type-2
 * value -> add is ignored (silently). */

#define YON_MPHF_INVALID UINT32_MAX

#define YON_XSET_N_BITS    196560u

/* The XSet bitmap holds exactly one bit per type-2 vector of the Leech
 * lattice. That count is not a magic number: it is the kissing number,
 * theta_coeff(2) of the Leech theta series (Theta = E_12 - (65520/691) Delta,
 * a weight-12 modular form), verified independently in
 * frontend/test_leech_theta.ml through Ramanujan's sigma_11 and tau. If the
 * bitmap size ever drifts from the theorem, the build fails right here rather
 * than corrupting indexing silently. The count itself is defined once in
 * leech_theta.h. */
_Static_assert(YON_XSET_N_BITS == YON_LEECH_TYPE2_COUNT,
    "XSet bitmap size drifted from the Leech kissing number (theta_coeff 2 = 196560)");

#define YON_XSET_N_CHUNKS  (YON_XSET_N_BITS / 64u + 1u)   /* 3072 + 1 padding */
#define YON_XSET_MAX_SETS  256u

typedef struct {
    uint64_t bits[YON_XSET_N_CHUNKS];
    uint32_t n_entries;  /* cached popcount, recomputed lazily */
    uint32_t is_used;
    uint32_t cache_valid;
} ds_xset_t;

/* The XSet pool is mmap-backed (never a static array, never malloc): a private
 * anonymous map, kernel-zeroed so every bitmap starts empty at no cost. Shared
 * memory is the sole exception to mmap-always, and XSets live inside one Space. */
static ds_xset_t *g_xsets = NULL;
static uint32_t g_n_xsets = 0;

static void xset_pool_ensure(void) {
    if (g_xsets) return;
    g_xsets = (ds_xset_t *)yon_map(sizeof(ds_xset_t) * YON_XSET_MAX_SETS);
}

double yon_rt_xset_empty(void) {
    xset_pool_ensure();
    if (g_n_xsets >= YON_XSET_MAX_SETS) {
        fprintf(stderr, "[YON-RT] xset_empty: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_xsets++;
    ds_xset_t *xs = &g_xsets[id];
    memset(xs->bits, 0, sizeof(xs->bits));
    xs->n_entries = 0;
    xs->is_used = 1;
    xs->cache_valid = 1;
    return (double)(id + 1);
}

static ds_xset_t *xset_lookup(double set_id) {
    if (set_id < 0.5) return NULL;
    uint32_t shifted = (uint32_t)set_id;
    if (shifted == 0 || shifted > g_n_xsets) return NULL;
    if (!g_xsets) return NULL;
    ds_xset_t *xs = &g_xsets[shifted - 1];
    if (!xs->is_used) return NULL;
    return xs;
}

double yon_rt_xset_add(double set_id, double xcoord_f64) {
    ds_xset_t *xs = (set_id < 0.5) ? NULL : xset_lookup(set_id);
    if (!xs) {
        double new_id = yon_rt_xset_empty();
        xs = xset_lookup(new_id);
        if (!xs) return 0.0;
        set_id = new_id;
    }
    /* xcoord as f64 -> uint32. Range 0..2^25 fits exactly in f64. */
    uint32_t xc = yon_u32(xcoord_f64);
    uint32_t idx = yon_mphf_index(xc);
    if (idx == YON_MPHF_INVALID) {
        /* non type-2 xcoord -> silently ignore. */
        return set_id;
    }
    uint64_t mask = 1ULL << (idx & 63);
    if (!(xs->bits[idx >> 6] & mask)) {
        xs->bits[idx >> 6] |= mask;
        xs->cache_valid = 0;
    }
    return set_id;
}

double yon_rt_xset_contains(double set_id, double xcoord_f64) {
    ds_xset_t *xs = xset_lookup(set_id);
    if (!xs) return 0.0;
    uint32_t xc = yon_u32(xcoord_f64);
    uint32_t idx = yon_mphf_index(xc);
    if (idx >= YON_LEECH_TYPE2_COUNT) return 0.0;
    uint64_t mask = 1ULL << (idx & 63);
    return (xs->bits[idx >> 6] & mask) ? 1.0 : 0.0;
}

double yon_rt_xset_size(double set_id) {
    ds_xset_t *xs = xset_lookup(set_id);
    if (!xs) return 0.0;
    if (!xs->cache_valid) {
        uint32_t n = 0;
        for (uint32_t i = 0; i < YON_XSET_N_CHUNKS; i++) {
            n += (uint32_t)__builtin_popcountll(xs->bits[i]);
        }
        xs->n_entries = n;
        xs->cache_valid = 1;
    }
    return (double)xs->n_entries;
}

double yon_rt_xset_union(double a_id, double b_id) {
    ds_xset_t *a = xset_lookup(a_id);
    ds_xset_t *b = xset_lookup(b_id);
    if (!a || !b) return 0.0;
    double res_id = yon_rt_xset_empty();
    ds_xset_t *r = xset_lookup(res_id);
    if (!r) return 0.0;
    for (uint32_t i = 0; i < YON_XSET_N_CHUNKS; i++) {
        r->bits[i] = a->bits[i] | b->bits[i];
    }
    r->cache_valid = 0;
    return res_id;
}

double yon_rt_xset_intersect(double a_id, double b_id) {
    ds_xset_t *a = xset_lookup(a_id);
    ds_xset_t *b = xset_lookup(b_id);
    if (!a || !b) return 0.0;
    double res_id = yon_rt_xset_empty();
    ds_xset_t *r = xset_lookup(res_id);
    if (!r) return 0.0;
    for (uint32_t i = 0; i < YON_XSET_N_CHUNKS; i++) {
        r->bits[i] = a->bits[i] & b->bits[i];
    }
    r->cache_valid = 0;
    return res_id;
}

double yon_rt_xset_to_list(double set_id) {
    ds_xset_t *xs = xset_lookup(set_id);
    if (!xs) return YON_NIL_VALUE;
    double list_id = YON_NIL_VALUE;
    for (uint32_t idx = 0; idx < YON_XSET_N_BITS; idx++) {
        uint64_t mask = 1ULL << (idx & 63);
        if (xs->bits[idx >> 6] & mask) {
            uint32_t xc = yon_mphf_unindex(idx);
            list_id = yon_rt_cons_section((double)xc, list_id);
        }
    }
    return list_id;
}


/* ---- DAG ------------------------------------------------------ */

typedef struct {
    double label;
    uint32_t child1_slot;
    uint32_t child2_slot;
    uint32_t arity;  /* 0=leaf, 2=binary */
    uint32_t pad;
} ds_merkle_node_t;

/* nodeN multi-arity per S_n canonicalization. */
typedef struct {
    double label;
    uint32_t arity;     /* 3 o 4 */
    uint32_t pad;
    uint32_t children[4];  /* slot indices, up to 4 children */
} ds_merkle_nodeN_t;

/* Sort the n children ascending in place (n=3 or n=4). */
static void sort_children_3(uint32_t a[3]) {
    if (a[0] > a[1]) { uint32_t t = a[0]; a[0] = a[1]; a[1] = t; }
    if (a[1] > a[2]) { uint32_t t = a[1]; a[1] = a[2]; a[2] = t; }
    if (a[0] > a[1]) { uint32_t t = a[0]; a[0] = a[1]; a[1] = t; }
}
static void sort_children_4(uint32_t a[4]) {
    /* insertion sort, 4 elem */
    for (int i = 1; i < 4; i++) {
        uint32_t key = a[i];
        int j = i - 1;
        while (j >= 0 && a[j] > key) { a[j+1] = a[j]; j--; }
        a[j+1] = key;
    }
}

/* A child of a node is always a handle: the heapref of another node. A value
 * travels as a leaf, whose label is its exact f64, and the node holds the
 * leaf's handle. Anything else offered as a child (a fraction, a negative, a
 * value past 2^32, a slot that is not a node) is a broken invariant of the
 * caller: it stops the program, it is never cast. */
static uint32_t merkle_child_handle(double child) {
    if (child >= 0.0 && child < 4294967296.0 && child == (double)(uint32_t)child) {
        const yon_xheap_slot_t *s = yon_xheap_get_chain((uint32_t)child);
        if (s && (s->tag == YON_TAG_USER2 || s->tag == YON_TAG_USER3))
            return (uint32_t)child;
    }
    yon_rt_refuse_with(YON_REFUSAL_ChildNotANode, yon_refusal_real(child), 0, 0);
}

/* The one reading of a node's layout. A leaf and a binary node share
 * ds_merkle_node_t (tag USER2); a node of 3 or 4 children stores
 * ds_merkle_nodeN_t (tag USER3). Every reader goes through here, so it reads
 * what the constructor wrote. Returns the arity (0 for a leaf), -1 if the
 * slot is not a node. */
static int merkle_view(uint32_t slot, double *label, uint32_t children[4]) {
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return -1;
    const void *p = yon_xheap_slot_payload_any(s);
    if (!p) return -1;
    if (s->tag == YON_TAG_USER3) {
        const ds_merkle_nodeN_t *n = (const ds_merkle_nodeN_t *)p;
        *label = n->label;
        for (uint32_t i = 0; i < n->arity && i < 4; i++) children[i] = n->children[i];
        return (int)n->arity;
    }
    if (s->tag == YON_TAG_USER2) {
        const ds_merkle_node_t *n = (const ds_merkle_node_t *)p;
        *label = n->label;
        children[0] = n->child1_slot;
        children[1] = n->child2_slot;
        return (int)n->arity;
    }
    return -1;
}

double yon_rt_merkle_leaf(double label) {
    ds_ensure_init();
    ds_merkle_node_t node;
    node.label = label;
    node.child1_slot = 0;
    node.child2_slot = 0;
    node.arity = 0;
    node.pad = 0;
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &node, sizeof(node), YON_TAG_USER2);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

yon_section_t yon_rt_arm_section(const void *bytes, uint32_t n_bytes) {
    ds_ensure_init();
    uint32_t ref = yon_xheap_put_chain(g_ds_heap, bytes, n_bytes, YON_TAG_USER1);
    if (ref == YON_HEAP_SLOT_INVALID) {
        yon_rt_refuse_with(YON_REFUSAL_HeapExhausted, 0, 0, 0);
    }
    return yon_section_pack(YON_SECTION_FNV_CHAIN, ref);
}

double yon_rt_merkle_node2(double label, double child1, double child2) {
    ds_ensure_init();
    /* Order preserved. Correct for the general case and for non-commutative
     * operators: node2(MINUS,a,b) != node2(MINUS,b,a). The commutative quotient
     * (sorting the children) is in the explicit variant
     * merkle_node2_commutative, chosen by the frontend only for known
     * commutative operators (and/or/+). No magic table in the runtime:
     * commutativity is expressed by the choice of function, not by a parameter
     * or a set of hardcoded labels. */
    uint32_t c1 = merkle_child_handle(child1);
    uint32_t c2 = merkle_child_handle(child2);
    ds_merkle_node_t node;
    node.label = label;
    node.child1_slot = c1;
    node.child2_slot = c2;
    node.arity = 2;
    node.pad = 0;
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &node, sizeof(node), YON_TAG_USER2);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

double yon_rt_merkle_node2_commutative(double label, double child1, double child2) {
    ds_ensure_init();
    /* S_2 commutative quotient: for commutative operators (and/or/+),
     * node2_comm(L, a, b) and node2_comm(L, b, a) produce the same slot
     * (content-address) by ordering the two children before hashing. Exact
     * canonicalization of the S_2 orbit over the 2 positions — zero parameters,
     * a deterministic decision (comparison of the slots). Use only when L is
     * commutative: the frontend guarantees it by construction. */
    uint32_t c1 = merkle_child_handle(child1);
    uint32_t c2 = merkle_child_handle(child2);
    ds_merkle_node_t node;
    node.label = label;
    if (c1 <= c2) { node.child1_slot = c1; node.child2_slot = c2; }
    else          { node.child1_slot = c2; node.child2_slot = c1; }
    node.arity = 2;
    node.pad = 0;
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &node, sizeof(node), YON_TAG_USER2);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

/* node3 / node4 with S_n canonicalize-by-sort.
 *
 * node3(L, a, b, c) and all 6 of its S_3 permutations produce the same xheap
 * slot (orbit hash under S_3). node4(L, a, b, c, d) likewise for the 24 S_4
 * permutations.
 *
 * A separate XHEAP tag (YON_TAG_USER3) to avoid hash collisions with binary
 * node2. */
double yon_rt_merkle_node3(double label, double c1, double c2, double c3) {
    ds_ensure_init();
    uint32_t ch[3] = {merkle_child_handle(c1), merkle_child_handle(c2),
                      merkle_child_handle(c3)};
    sort_children_3(ch);
    ds_merkle_nodeN_t node;
    node.label = label;
    node.arity = 3;
    node.pad = 0;
    node.children[0] = ch[0];
    node.children[1] = ch[1];
    node.children[2] = ch[2];
    node.children[3] = 0;
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &node, sizeof(node), YON_TAG_USER3);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

double yon_rt_merkle_node4(double label, double c1, double c2,
                           double c3, double c4) {
    ds_ensure_init();
    uint32_t ch[4] = {merkle_child_handle(c1), merkle_child_handle(c2),
                      merkle_child_handle(c3), merkle_child_handle(c4)};
    sort_children_4(ch);
    ds_merkle_nodeN_t node;
    node.label = label;
    node.arity = 4;
    node.pad = 0;
    node.children[0] = ch[0];
    node.children[1] = ch[1];
    node.children[2] = ch[2];
    node.children[3] = ch[3];
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &node, sizeof(node), YON_TAG_USER3);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

double yon_rt_merkle_label(double node_id) {
    ds_ensure_init();
    double label; uint32_t ch[4];
    if (merkle_view(merkle_child_handle(node_id), &label, ch) < 0) return -1.0;
    return label;
}

double yon_rt_merkle_child(double node_id, double child_idx) {
    ds_ensure_init();
    double label; uint32_t ch[4];
    int arity = merkle_view(merkle_child_handle(node_id), &label, ch);
    if (!(child_idx >= 0.0 && child_idx < (double)arity
          && child_idx == (double)(int)child_idx)) {
        yon_rt_refuse_with(YON_REFUSAL_ChildOutOfRange, yon_refusal_real(child_idx), arity < 0 ? 0 : arity, 0);
    }
    return (double)ch[(int)child_idx];
}

double yon_rt_merkle_equal(double a, double b) {
    /* Content-addressing: two identical DAGs have an identical slot. Deep
     * equality = pointer equality. This is the point of the Merkle tree. */
    return (a == b) ? 1.0 : 0.0;
}

/* ---- Merkle DAG.to_stream --------------------------------------- */
/* Yields the labels of the LEAVES via a left-first DFS. Dynamic iterative stack
 * (initial depth 256, grows as needed). For DAGs with sharing, content-addressing means the same
 * slot is naturally not visited more than once (each slot has a single label,
 * leaf or node). */

#define YON_MERKLE_DFS_MAX 256u

double yon_rt_merkle_to_list(double root_id) {
    ds_ensure_init();
    double list_id = YON_NIL_VALUE;
    if (root_id == 0.0) return list_id;
    /* DYNAMIC stack: a fixed bound would silently drop the children past
     * it. The Merkle DAG is acyclic by
     * construction (children are allocated before parents), so the visit
     * terminates; the stack only has to be able to grow. */
    ensure_init();
    uint32_t cap = YON_MERKLE_DFS_MAX;
    uint32_t off = yon_xheap_strip_alloc(g_yon_heap, cap * (uint32_t)sizeof(uint32_t));
    if (off == 0) return list_id;
    uint32_t *stack = (uint32_t *)yon_xheap_strip_at(g_yon_heap, off);
    int sp = 0;
    stack[sp++] = merkle_child_handle(root_id);
    while (sp > 0) {
        if ((uint32_t)sp + 4 >= cap) {
            uint32_t nc = cap * 2;
            uint32_t noff = yon_xheap_strip_alloc(g_yon_heap, nc * (uint32_t)sizeof(uint32_t));
            if (noff == 0) break;
            uint32_t *ns = (uint32_t *)yon_xheap_strip_at(g_yon_heap, noff);
            memcpy(ns, stack, cap * sizeof(uint32_t));
            yon_xheap_strip_trim(g_yon_heap, off, 0u, cap * (uint32_t)sizeof(uint32_t));
            stack = ns; off = noff; cap = nc;
        }
        uint32_t slot = stack[--sp];
        double label; uint32_t ch[4];
        int arity = merkle_view(slot, &label, ch);
        if (arity < 0) continue;
        if (arity == 0) {
            /* Leaf: emit label */
            list_id = yon_rt_cons_section(label, list_id);
        } else {
            /* DFS: push the last child first, to visit the first one FIRST
               (LIFO). */
            for (int i = arity - 1; i >= 0; i--) stack[sp++] = ch[i];
        }
    }
    yon_xheap_strip_trim(g_yon_heap, off, 0u, cap * (uint32_t)sizeof(uint32_t));
    return list_id;
}

/* ============================================================== */
/* S6 — Leech G_24 sign-flip canonicalization */
/* ============================================================== */

extern uint32_t mat24_syndrome(uint32_t v1, uint32_t u_tetrad);

/* yon_rt_leech_sign_canonical: canonicalize a 24-bit sign pattern under the
 * Golay code G_24 orbit, return an xheap slot.
 *
 * Algorithm:
 *   1. mat24_syndrome(s, 0) returns the syndrome of s = the canonical cocode
 *      rep for the equivalence class s + G_24
 *   2. Two sign patterns s1, s2 in the same G_24 orbit (s1 = s2 XOR c for
 *      c in G_24) have the same syndrome
 *   3. Hash (label, syndrome) as the xheap payload
 *
 * Result: orbit hash under (Z/2)^12 sign-flip via G_24. Structural collapse up
 * to 4096x for sign patterns in the same orbit.
 *
 * Parameters:
 *   label: user-defined double tag (to distinguish contexts)
 *   signs_24bit: 24-bit bitmask of the sign pattern (range 0 .. 2^24-1)
 *
 * NB: signs_24bit > 2^24 is masked to 24 bits (the rest is ignored). */
double yon_rt_leech_sign_canonical(double label, double signs_24bit) {
    ds_ensure_init();
    uint32_t s = ((uint32_t)signs_24bit) & 0xFFFFFFu;  /* 24-bit mask */
    uint32_t canonical = mat24_syndrome(s, 0);

    /* Payload struct: (label_f64, canonical_u32, padding_u32 = 0).
     * Content-addressed: same (label, canonical) -> same slot. */
    struct {
        double label;
        uint32_t canonical;
        uint32_t pad;
    } payload;
    payload.label = label;
    payload.canonical = canonical;
    payload.pad = 0;
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &payload, sizeof(payload),
                                  YON_TAG_USER1);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

/* Expose the canonical syndrome (debug / verification). */
double yon_rt_leech_syndrome(double signs_24bit) {
    uint32_t s = ((uint32_t)signs_24bit) & 0xFFFFFFu;
    return (double)mat24_syndrome(s, 0);
}

/* orbit_id label-invariant.
 *
 * Differenza da sign_canonical:
 *   sign_canonical(label, signs) -> slot depends on (label, canonical)
 *   orbit_id(signs)              -> slot depends ONLY on canonical
 *
 * All signs in the same G_24 orbit produce the same slot, regardless of the
 * label. Useful as a universal "orbit ID". */
double yon_rt_leech_orbit_id(double signs_24bit) {
    ds_ensure_init();
    uint32_t s = ((uint32_t)signs_24bit) & 0xFFFFFFu;
    uint32_t canonical = mat24_syndrome(s, 0);
    /* Minimal payload: only the canonical syndrome. */
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &canonical, sizeof(canonical),
                                  YON_TAG_USER1);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

/* M_24 Mathieu group orbit canonical.
 *
 * For G_24 codewords, M_24 has 5 distinct orbits distinguishable by the weight
 * of the codeword:
 *   weight 0   -> orbit {0}
 *   weight 8   -> 759 octads (1 M_24 orbit)
 *   weight 12  -> 2576 dodecads (1 M_24 orbit, but split into 2 under M_22 etc.)
 *   weight 16  -> 759 octad complements (1 orbit)
 *   weight 24  -> {all-ones}
 *
 * For vectors not in G_24 (non-zero syndrome), discriminate with (codeword
 * weight gcode_weight, cocode weight cocode_weight).
 *
 * The full Co_0 orbit would require iterating xi; this step is the M_24 base.
 *
 * Algorithm:
 *   1. syndrome = mat24_syndrome(v)
 *   2. gpart = v ^ syndrome  => is a G_24 codeword
 *   3. w_g = gcode_weight(gpart)
 *   4. w_c = cocode_weight(syndrome)
 *   5. canonical = (w_g << 8) | w_c
 *   6. hash the slot of canonical
 *
 * Returns the xheap slot of the orbit ID. */
extern uint32_t mat24_gcode_weight(uint32_t v1);
extern uint32_t mat24_cocode_weight(uint32_t c1);

double yon_rt_leech_m24_orbit(double v_f64) {
    extern uint32_t yon_leech_m24_orbit_pure(uint32_t point);
    ds_ensure_init();
    /* full xcoord (incl. the sign bit) — the MPHF is over 25-bit leech2, so we
     * must NOT mask to 24 bits. */
    uint32_t v = yon_u32(v_f64);
    uint32_t canonical = yon_leech_m24_orbit_pure(v);  /* pure M24 orbit in [0,12), or INVALID */
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &canonical, sizeof(canonical),
                                  YON_TAG_USER1);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)slot;
}

/* Expose weight stats for debugging. */
double yon_rt_leech_gcode_weight(double v_24bit) {
    uint32_t v = ((uint32_t)v_24bit) & 0xFFFFFFu;
    uint32_t synd = mat24_syndrome(v, 0);
    uint32_t gpart = v ^ synd;
    return (double)__builtin_popcount(gpart);
}

double yon_rt_leech_cocode_weight(double v_24bit) {
    uint32_t v = ((uint32_t)v_24bit) & 0xFFFFFFu;
    uint32_t synd = mat24_syndrome(v, 0);
    return (double)__builtin_popcount(synd);
}

/* The Conway xi operator.
 *
 * xi has ORDER 3 in Co_0, it is NOT an involution. Conway 1968:
 * Co_0 = <N, xi> where N = (Z/2)^12 : M_24 and xi has order 3.
 *
 * Empirical check:
 *   xi^0(v) = v
 *   xi^1(v) = xi(v)
 *   xi^2(v) = xi(xi(v))  != v in general
 *   xi^3(v) = v          (= identity, order 3)
 *
 * gen_xi_op_xi(v, exp):
 *   v: Leech vector mod 2 in Leech2 format (bits 0-11 cocode, bits 12-23 gcode)
 *   exp: the exponent. exp=1 applies xi, exp=2 applies xi^2, exp=0/3 return v.
 *
 * Yon wrapper: applies xi once (exp=1). */
extern uint32_t gen_xi_op_xi(uint32_t v, uint32_t exp);

double yon_rt_leech_xi_apply(double v_24bit) {
    uint32_t v = ((uint32_t)v_24bit) & 0xFFFFFFu;
    uint32_t v_xi = gen_xi_op_xi(v, 1);
    return (double)v_xi;
}

/* Co_0 canonical step: combines the M_24 orbit + the xi orbit (order 3).
 *
 * Honest: the full Co_0 orbit hash requires closing the <N, xi> orbit
 * iteratively, which is costly (may require ~10^6 iterations in the worst
 * case).
 *
 * This version applies:
 *   1. Compute the M_24 orbit of v, xi(v), xi^2(v)  (three elements of the xi
 *      orbit)
 *   2. Canonical = min(M_24_orbit(v), M_24_orbit(xi v), M_24_orbit(xi^2 v))
 *
 * It captures the equivalence class under the subgroup <xi> . M_24, but not
 * the full Co_0 orbit (which requires iterative closure of N and xi).
 *
 * The full Co_0 orbit would require iteration to convergence with cycle
 * detection. */
double yon_rt_leech_co0_step(double v_24bit) {
    /* Exact Co_0: an alias of yon_rt_leech_co0_canonical_exact (defined in the
     * HSH module), a closed algebraic reduction via reduce_type2: zero
     * parameters, exact. */
    extern double yon_rt_leech_co0_canonical_exact(double);
    return yon_rt_leech_co0_canonical_exact(v_24bit);
}

/* Embed an (up to 12-bit) character vector as a type-2 Leech point, so that
 * XSimplex.of2 can classify the RELATION between two vectors. This is the
 * PURPOSE-BUILT map of the taxonomy experiment: of2 of two embeddings reflects
 * the vectors' BIT PATTERN, not the byte-representation a raw content-address
 * would use. Whether Hamming distance survives into the of2 subtype is an
 * EMPIRICAL question, gated by regression/book/jp/probe_embed_maps, never assumed.
 *
 * `mode` selects how the bits become a point q in R^24 before quantizing to the
 * nearest type-2 (norm-4) vector (yon_leech2_quantize):
 *   0 duplicate : q[2k]=q[2k+1] = (bit_k ? +1 : -1), k<12          (all 24 coords)
 *   1 golay     : gv = mat24_gcode_to_vect(bits & 0xFFF);
 *                 q[k] = ((gv>>k)&1 ? -1 : +1), k<24               (codeword signs)
 *   2 sparse    : q[k] = (bit_k ? +1 : -1) for k<12, q[k]=0 for k>=12
 *   3 linear    : (bits & 0xFFF) << 12 straight into the gcode field, NO
 *                 quantizer (a linear GF(2) map; see the mode==3 branch below).
 * Modes 0/1/2 return the xcoord of the nearest type-2 point (a valid of2
 * input); mode 3 returns the raw linear embedding. These modes ARE the
 * candidate maps; one build gates all of them. */
double yon_rt_leech_embed_bits(double bits_f, double mode_f) {
    extern uint32_t yon_leech2_quantize(const double *q);
    extern uint32_t mat24_gcode_to_vect(uint32_t v1);
    uint32_t bits = (uint32_t)bits_f;
    int mode = (int)mode_f;
    if (mode == 3) {
        /* LINEAR gcode embedding: the 12 character bits go straight into the
         * leech2 gcode field (bits 12-23), with NO quantizer. The map is linear
         * over GF(2), so embed(v) ^ embed(w) = embed(v ^ w): the subtype of the
         * difference then reads WHICH characters differ (the symmetric difference,
         * via the Golay code), not how many. Pair it with Leech.pair_subtype (the
         * raw subtype of a^b, no type-2 gate) — that is the structure-reading map
         * mode 0 could not be, because mode 0 / the quantizer are non-linear and
         * collapse to the popcount (the evolutionary grade, not the clade). */
        return (double)((bits & 0xFFFu) << 12);
    }
    double q[24];
    if (mode == 1) {
        uint32_t gv = mat24_gcode_to_vect(bits & 0xFFFu) & 0xFFFFFFu;
        for (int k = 0; k < 24; k++) q[k] = ((gv >> k) & 1u) ? -1.0 : 1.0;
    } else if (mode == 2) {
        for (int k = 0; k < 12; k++) q[k] = ((bits >> k) & 1u) ? 1.0 : -1.0;
        for (int k = 12; k < 24; k++) q[k] = 0.0;
    } else {
        for (int k = 0; k < 12; k++) {
            double s = ((bits >> k) & 1u) ? 1.0 : -1.0;
            q[2 * k] = s; q[2 * k + 1] = s;
        }
    }
    return (double)(uint32_t)yon_leech2_quantize(q);
}

/* Leech.point(idx): the idx-th type-2 point via the MPHF unindex, a bijection
 * [0,196560) -> type-2 xcoords. Where Leech.embed is many-to-one (a neighbourhood
 * of inputs collapses to one nearest point), this enumerates DISTINCT lattice
 * points by index. idx is taken mod 196560 so any input stays in range. */
double yon_rt_leech_point(double idx_f) {
    extern uint32_t yon_mphf_unindex(uint32_t idx);
    uint32_t idx = ((uint32_t)idx_f) % 196560u;
    return (double)yon_mphf_unindex(idx);
}

/* Raw leech2 subtype of the difference a^b, WITHOUT the type-2 gate that
 * XSimplex.of2 imposes (of2 returns -1 unless both inputs are type-2). With the
 * linear gcode embedding (Leech.embed mode 3), embed(v)^embed(w) = (v^w)<<12, so
 * this returns gen_leech2_subtype((v^w)<<12) & 0xFF: a STRUCTURAL function of
 * WHICH characters differ (the Golay codeword of the symmetric difference),
 * defined for every pair whether or not the points are type-2. The honest reader
 * of the linear map — the one that sees the clade, not the grade. */
double yon_rt_leech_pair_subtype(double a_f, double b_f) {
    extern uint32_t gen_leech2_subtype(uint64_t v2);
    uint32_t a = (uint32_t)a_f, b = (uint32_t)b_f;
    uint32_t d = (a ^ b) & 0x1FFFFFFu;
    return (double)(gen_leech2_subtype((uint64_t)d) & 0xFFu);
}

/* ============================================================
 * Co_0 canonicalization: exact closed-form reduction via reduce_type2
 * (HSH module). No heuristic, no parameter.
 * ============================================================ */

double yon_rt_leech_co0_canonical(double v_24bit) {
    /* One-argument signature: exact closed reduction. */
    extern double yon_rt_leech_co0_canonical_exact(double);
    return yon_rt_leech_co0_canonical_exact(v_24bit);
}

double yon_rt_leech_co0_orbit_size(double v_24bit, double max_iter_d) {
    (void)v_24bit; (void)max_iter_d;  /* computes nothing: always returns 0 */
    return 0.0;
}

/* same_orbit check.
 *
 * Returns 1.0 if s1 and s2 are in the same G_24 orbit (that is, s1 XOR s2 is a
 * G_24 codeword), 0.0 otherwise.
 *
 * Equivalent to: syndrome(s1) == syndrome(s2). */
double yon_rt_leech_same_orbit(double signs_a, double signs_b) {
    uint32_t a = ((uint32_t)signs_a) & 0xFFFFFFu;
    uint32_t b = ((uint32_t)signs_b) & 0xFFFFFFu;
    if (mat24_syndrome(a, 0) == mat24_syndrome(b, 0)) return 1.0;
    return 0.0;
}

/* ============================================================== */
/* LatticePoint: a point of the type-2 shell, carried as its 25-bit
 * coordinate in an int64. The language makes one only where it is one: the
 * characteristic map of the shell (is_point) and the MPHF bijection between
 * the shell and [0, 196560) (is_index / at_index / index). */
static int lattice_integral(double n, double lo, double hi) {
    return n == n && n >= lo && n < hi && n == (double)(int64_t)n;
}
double yon_rt_lattice_is_point(double n) {
    if (!lattice_integral(n, 0.0, (double)(YON_XCOORD_VALID_MASK) + 1.0)) return 0.0;
    return yon_xcoord_is_type2((yon_xcoord_t)(uint32_t)n) ? 1.0 : 0.0;
}
int64_t yon_rt_lattice_unchecked_coordinate(double n) { return (int64_t)n; }
double yon_rt_lattice_is_index(double i) {
    return lattice_integral(i, 0.0, (double)YON_LEECH_TYPE2_COUNT) ? 1.0 : 0.0;
}
int64_t yon_rt_lattice_unchecked_index(double i) {
    return (int64_t)yon_mphf_unindex((uint32_t)i);
}
double yon_rt_lattice_index(int64_t p) {
    return (double)yon_mphf_index((yon_xcoord_t)(uint32_t)p);
}
double yon_rt_lattice_orbit(int64_t p) {
    return (double)yon_arena_orbit_of((yon_xcoord_t)(uint32_t)p);
}

/* ============================================================== */
/* Co_0 transport (Curtis method): explicit group-element certificate.
 *
 * Two type-2 Leech vectors are ALWAYS in the same Co_0 orbit (transitivity).
 * transport(v, w) builds the word sigma in Co_0 with v * sigma == w (mod 2),
 * via reduce_type2 on each (the certificate mmgroup computes) composed as
 * sigma = g_v * g_w^{-1}. The word is stored in a pool; the id is returned.
 * apply(x, id) applies the stored word to x.
 *
 * NOTE: sigma exists for ANY pair of type-2 vectors. It is a witness of a
 * *logical* equivalence only when the Co_0 action is meaningful on the domain
 * (M_24-structured); otherwise it is a (correct but empty) orbit transport. */
#define YON_TRANSPORT_MAX     256u
#define YON_TRANSPORT_WORDLEN  64u
typedef struct {
    uint32_t word[YON_TRANSPORT_WORDLEN];
    uint32_t len;
    uint32_t used;
} ds_transport_t;
static ds_transport_t g_transports[YON_TRANSPORT_MAX];
static uint32_t g_n_transports = 0;

double yon_rt_leech_transport(double v_f64, double w_f64) {
    extern int32_t gen_leech2_reduce_type2(uint32_t, uint32_t *);
    extern uint32_t mm_group_mul_words(uint32_t *, uint32_t, uint32_t *, uint32_t, int32_t);
    if (g_n_transports >= YON_TRANSPORT_MAX) {
        fprintf(stderr, "[YON-RT] leech_transport: pool exhausted\n");
        return 0.0;
    }
    uint32_t v = (yon_u32(v_f64)) & 0xFFFFFFu;
    uint32_t w = (yon_u32(w_f64)) & 0xFFFFFFu;
    uint32_t gv[32], gw[32];
    int32_t lv = gen_leech2_reduce_type2(v, gv);
    int32_t lw = gen_leech2_reduce_type2(w, gw);
    if (lv < 0 || lw < 0) return 0.0;   /* not type-2: no transport */
    uint32_t id = g_n_transports++;
    ds_transport_t *t = &g_transports[id];
    uint32_t ls = mm_group_mul_words(t->word, 0, gv, (uint32_t)lv, 1);   /* sigma = g_v */
    ls = mm_group_mul_words(t->word, ls, gw, (uint32_t)lw, -1);          /* sigma *= g_w^{-1} */
    t->len = ls;
    t->used = 1;
    return (double)(id + 1);
}

double yon_rt_leech_transport_apply(double x_f64, double transport_id_f64) {
    extern uint32_t gen_leech2_op_word_leech2(uint32_t, uint32_t *, uint32_t, uint32_t);
    if (transport_id_f64 < 0.5) return 0.0;
    uint32_t id = yon_u32(transport_id_f64);
    if (id == 0 || id > g_n_transports) return 0.0;
    ds_transport_t *t = &g_transports[id - 1];
    if (!t->used) return 0.0;
    uint32_t x = (yon_u32(x_f64)) & 0xFFFFFFu;
    uint32_t res = gen_leech2_op_word_leech2(x, t->word, t->len, 0);
    return (double)(res & 0xFFFFFFu);
}

/* ============================================================== */
/* Phased memory: observe payload via geom_morphism                */
/* ============================================================== */

/* Allocation: a single double in the global xheap (the singleton ds_heap).
 * Content-addressed: the same value -> the same slot.
 *
 * Important: the real slot_index is shifted +1 in the return to distinguish
 * "physical slot 0" from "not allocated" (both would otherwise be 0).
 * observe() decrements -1 before the get. */
double yon_rt_observe_alloc(double value) {
    ds_ensure_init();
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, &value, sizeof(double), YON_TAG_FACT);
    if (slot == YON_HEAP_SLOT_INVALID) return 0.0;
    return (double)(slot + 1);
}

/* Observe via geom_morphism: apply the pull (f^*) based on gm_kind.
 * Numeric convention:
 *   0 = identity (no transform)
 *   1 = scale10  (x10)
 *   2 = scale100 (x100)
 *   3 = cents    (/100)
 *   4 = negate (-x)
 *   5 = double (x2)
 *
 * Only these kinds are supported; any other kind returns the value
 * unchanged. */
double yon_rt_observe(double slot_id_f64,
                       double gm_kind,
                       double default_val) {
    ds_ensure_init();
    uint32_t shifted = yon_u32(slot_id_f64);
    if (shifted == 0) return default_val;  /* slot=0 reserved = "not allocated" */
    uint32_t slot = shifted - 1;  /* unshift */
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return default_val;
    const double *raw = (const double *)yon_xheap_slot_payload_any(s);
    if (!raw) return default_val;
    double v = *raw;
    int kind = (int)gm_kind;
    switch (kind) {
        case 1: return v * 10.0;
        case 2: return v * 100.0;
        case 3: return v / 100.0;
        case 4: return -v;
        case 5: return v * 2.0;
        case 0:
        default: return v;
    }
}

/* Diagnostic: occupancy of the global xheap (to show that the physical payload
 * is unique despite multiple observers). */
uint32_t yon_rt_xheap_used(void) {
    ds_ensure_init();
    /* Approximate count via a scan of the first 1000 slots. Slot indices start
     * from 0 (no shift like observe_alloc, which returns slot+1 for the
     * external API). */
    uint32_t count = 0;
    for (uint32_t i = 0; i < 1000 && i < YON_HEAP_N_SLOTS; i++) {
        if (yon_xheap_is_occupied(g_ds_heap, i)) count++;
    }
    return count;
}

/* ============================================================== */
/* spawn — multi-process via fork()                                */
/* ============================================================== */

#include <sys/wait.h>
#include <unistd.h>

double yon_rt_spawn_self(double n_replicas_f64) {
    int n = (int)n_replicas_f64;
    if (n <= 0) return 0.0;
    if (n > 256) {
        fprintf(stderr, "[YON-RT spawn] n=%d exceeds max 256, clamping\n", n);
        n = 256;
    }
    pid_t pids[256];
    int spawned = 0;
    for (int i = 0; i < n; i++) {
        /* Set spawn_index BEFORE fork so child inherits it */
        char idx_str[16];
        snprintf(idx_str, sizeof(idx_str), "%d", i);
        setenv("YON_SPAWN_INDEX", idx_str, 1);
        pid_t pid = fork();
        if (pid < 0) {
            perror("[YON-RT spawn] fork failed");
            break;
        } else if (pid == 0) {
            /* Child: return immediately, exit with 0 after Yon main finishes */
            /* The child re-runs everything from main() onwards via Yon? No.
             * In our pragmatic model: child returns 1.0 from spawn_self,
             * parent returns 0.0 (after wait). Caller in Yon dispatches. */
            return 1.0;  /* "I am a child" */
        } else {
            pids[spawned++] = pid;
        }
    }
    /* Parent: unset env var, wait for all children */
    unsetenv("YON_SPAWN_INDEX");
    int completed = 0;
    for (int i = 0; i < spawned; i++) {
        int status = 0;
        if (waitpid(pids[i], &status, 0) > 0) {
            if (WIFEXITED(status)) completed++;
        }
    }
    fprintf(stderr, "[YON-RT spawn] parent: %d/%d children completed\n",
            completed, spawned);
    return 0.0;  /* "I am the parent" */
}

double yon_rt_spawn_index(void) {
    const char *idx_str = getenv("YON_SPAWN_INDEX");
    if (!idx_str) return -1.0;
    return (double)atoi(idx_str);
}

/* ============================================================== */
/* S6 — Voyager Seal: Codice Golay (24,12,8)                       */
/* ============================================================== */

#include "mat24_functions.h"

double yon_rt_voyagerlist_seal(double data12_f64) {
    uint32_t data = (uint32_t)data12_f64;
    if (data >= 4096) {
        /* Clip to 12 bit */
        data &= 0xFFF;
    }
    uint32_t codeword = mat24_gcode_to_vect(data);
    return (double)codeword;
}

double yon_rt_voyagerlist_open(double codeword24_f64) {
    uint32_t codeword = (uint32_t)codeword24_f64;
    /* Syndrome decoding: find the error pattern */
    uint32_t syndrome = mat24_syndrome(codeword, 24);
    /* Apply syndrome to recover the original codeword */
    uint32_t corrected = codeword ^ syndrome;
    /* Now decode 24-bit corrected -> 12-bit gcode */
    uint32_t gcode = mat24_vect_to_gcode(corrected);
    return (double)gcode;
}

double yon_rt_voyagerlist_corrupt(double codeword24_f64, double n_bits_f64) {
    uint32_t codeword = (uint32_t)codeword24_f64;
    int n_bits = (int)n_bits_f64;
    if (n_bits < 0) n_bits = 0;
    if (n_bits > 24) n_bits = 24;
    /* Pseudo-random bit flips using the codeword itself as seed */
    uint32_t flip_mask = 0;
    uint32_t state = codeword * 2654435761u + 1u;  /* simple LCG */
    for (int i = 0; i < n_bits; i++) {
        int attempts = 0;
        while (attempts < 100) {
            state = state * 1103515245u + 12345u;
            int bit_pos = state % 24;
            uint32_t bit = 1u << bit_pos;
            if (!(flip_mask & bit)) {
                flip_mask |= bit;
                break;
            }
            attempts++;
        }
    }
    return (double)(codeword ^ flip_mask);
}

/* ============================================================== */
/* VoyagerList come COLLEZIONE               */
/* ============================================================== */
/* The earlier rename was only cosmetic (seal/open/corrupt stayed pure
 * functions, no collection). This makes VoyagerList an actual *list* of sealed
 * codewords.
 *
 * Design:
 * - Pool max 256 VoyagerList concorrenti
 * - Each VL = array of 24-bit codewords (uint32_t), initial capacity 1024,
 *   doubling
 * - append(vl, data12): auto-seal (data12 -> codeword24) before the store
 * - get(vl, idx): auto-open (codeword24 -> data12 with error correction)
 * - to_stream(vl): yields data12 of all elements (open each)
 *
 * yon_rt_voyagerlist_seal/open/corrupt are pure utility functions on a single
 * codeword. */

/* DYNAMIC capacity, doubling on an arena strip (no malloc): grow allocates a
 * new strip, copies, and trims the old strip's whole pages back to the OS.
 * No per-list cap (limit = arena; guard on arithmetic overflow only); at most
 * YON_VL_MAX_LISTS (256) lists live in the pool. */
#define YON_VL_MAX_LISTS  256u
#define YON_VL_INIT       1024u

typedef struct {
    uint32_t cw_off;       /* arena offset of the codeword strip (uint32 each) */
    uint32_t cap;
    uint32_t n_entries;
    uint32_t is_used;
} ds_voyagerlist_t;

static ds_voyagerlist_t g_voyagerlists[YON_VL_MAX_LISTS];
static uint32_t g_n_voyagerlists = 0;

/* Writable codeword array for a list: the arena strip at cw_off. */
static uint32_t *vl_cw(const ds_voyagerlist_t *vl) {
    return (uint32_t *)yon_xheap_strip_at(g_yon_heap, vl->cw_off);
}

double yon_rt_voyagerlist_empty(void) {
    ensure_init();
    if (g_n_voyagerlists >= YON_VL_MAX_LISTS) {
        fprintf(stderr, "[YON-RT] voyagerlist_empty: pool exhausted\n");
        return 0.0;
    }
    uint32_t id = g_n_voyagerlists++;
    ds_voyagerlist_t *vl = &g_voyagerlists[id];
    vl->cap = YON_VL_INIT;
    vl->cw_off = yon_xheap_strip_alloc(g_yon_heap,
                                       vl->cap * (uint32_t)sizeof(uint32_t));
    if (vl->cw_off == 0) {
        fprintf(stderr, "[YON-RT] voyagerlist_empty: arena exhausted\n");
        g_n_voyagerlists--;
        return 0.0;
    }
    vl->n_entries = 0;
    vl->is_used = 1;
    return (double)(id + 1);  /* shift +1 per evitare collisione con 0 */
}

static ds_voyagerlist_t *voyagerlist_lookup(double vl_id) {
    ensure_init();
    if (vl_id < 0.5) return NULL;
    uint32_t shifted = (uint32_t)vl_id;
    if (shifted == 0 || shifted > g_n_voyagerlists) return NULL;
    ds_voyagerlist_t *vl = &g_voyagerlists[shifted - 1];
    if (!vl->is_used) return NULL;
    return vl;
}

double yon_rt_voyagerlist_append(double vl_id, double data12_f64) {
    /* Lazy init: if vl_id == 0, allocate a new VL. */
    ds_voyagerlist_t *vl = (vl_id < 0.5) ? NULL : voyagerlist_lookup(vl_id);
    if (!vl) {
        double new_id = yon_rt_voyagerlist_empty();
        vl = voyagerlist_lookup(new_id);
        if (!vl) return 0.0;
        vl_id = new_id;
    }
    if (vl->n_entries >= vl->cap) {
        uint32_t new_cap = vl->cap * 2;
        if (new_cap <= vl->cap) {
            fprintf(stderr, "[YON-RT] voyagerlist_append: capacity overflow\n");
            return vl_id;
        }
        uint32_t new_off = yon_xheap_strip_alloc(g_yon_heap,
                                       new_cap * (uint32_t)sizeof(uint32_t));
        if (new_off == 0) {
            fprintf(stderr, "[YON-RT] voyagerlist_append: arena exhausted\n");
            return vl_id;
        }
        uint32_t *src = vl_cw(vl);
        uint32_t *dst = (uint32_t *)yon_xheap_strip_at(g_yon_heap, new_off);
        for (uint32_t i = 0; i < vl->n_entries; i++) dst[i] = src[i];
        yon_xheap_strip_trim(g_yon_heap, vl->cw_off, 0u,
                             vl->cap * (uint32_t)sizeof(uint32_t));
        vl->cw_off = new_off;
        vl->cap = new_cap;
    }
    /* Auto-seal: data12 -> codeword24 Golay */
    uint32_t data = (uint32_t)data12_f64;
    if (data >= 4096) data &= 0xFFF;
    uint32_t codeword = mat24_gcode_to_vect(data);
    vl_cw(vl)[vl->n_entries++] = codeword;
    return vl_id;
}

double yon_rt_voyagerlist_get(double vl_id, double idx_f64) {
    ds_voyagerlist_t *vl = voyagerlist_lookup(vl_id);
    if (!vl) return 0.0;
    uint32_t idx = yon_u32(idx_f64);
    if (idx >= vl->n_entries) {
        fprintf(stderr, "[YON-RT] voyagerlist_get: idx %u out of range (%u)\n",
                idx, vl->n_entries);
        return 0.0;
    }
    /* Auto-open: codeword24 -> data12 with error correction. */
    uint32_t codeword = vl_cw(vl)[idx];
    uint32_t syndrome = mat24_syndrome(codeword, 24);
    uint32_t corrected = codeword ^ syndrome;
    uint32_t gcode = mat24_vect_to_gcode(corrected);
    return (double)gcode;
}

double yon_rt_voyagerlist_size(double vl_id) {
    ds_voyagerlist_t *vl = voyagerlist_lookup(vl_id);
    if (!vl) return 0.0;
    return (double)vl->n_entries;
}

/* corrupt al codeword di indice idx (test helper, in-place). */
double yon_rt_voyagerlist_corrupt_at(double vl_id, double idx_f64, double n_bits_f64) {
    ds_voyagerlist_t *vl = voyagerlist_lookup(vl_id);
    if (!vl) return vl_id;
    uint32_t idx = yon_u32(idx_f64);
    if (idx >= vl->n_entries) return vl_id;
    /* Reuse yon_rt_voyagerlist_corrupt, which works on a single codeword. */
    double cw_f = (double)vl_cw(vl)[idx];
    double corrupted = yon_rt_voyagerlist_corrupt(cw_f, n_bits_f64);
    vl_cw(vl)[idx] = (uint32_t)corrupted;
    return vl_id;
}

/* to_stream: yields the original data12 of each codeword (open each). */
double yon_rt_voyagerlist_to_list(double vl_id) {
    ds_voyagerlist_t *vl = voyagerlist_lookup(vl_id);
    if (!vl) return YON_NIL_VALUE;
    double list_id = YON_NIL_VALUE;
    /* Iterate in reverse to get the list in chronological order (cons
     * accumulates head-first, so reverse iteration = append order). */
    for (int32_t i = (int32_t)vl->n_entries - 1; i >= 0; i--) {
        uint32_t codeword = vl_cw(vl)[i];
        uint32_t syndrome = mat24_syndrome(codeword, 24);
        uint32_t corrected = codeword ^ syndrome;
        uint32_t gcode = mat24_vect_to_gcode(corrected);
        list_id = yon_rt_cons_section((double)gcode, list_id);
    }
    return list_id;
}

/* ============================================================== */
/* Immutable list (cons-list) over yon_xheap content-addressed       */
/* ============================================================== */

/* The list of the prelude, as the runtime builds and reads it where a value comes out of a walk
 * in C or off the wire: Nil is the constant of its arm, Cons the section of its arm, with the root
 * the frontend gives it (Type_root.leaf_root "arm:Cons") and two uniform slots. */
static uint64_t yon_cons_root(void) {
    static uint64_t root = 0;
    if (root == 0) {
        static const char name[] = "\x50rim:arm:Cons";
        uint64_t h = 0xcbf29ce484222325ULL;
        for (const char *p = name; *p; p++) {
            h ^= (uint8_t)*p;
            h *= 0x100000001b3ULL;
        }
        root = h ? h : 1u;
    }
    return root;
}

double yon_rt_cons_section(double value, double tail) {
    uint8_t bytes[24];
    uint64_t root = yon_cons_root();
    memcpy(bytes, &root, 8u);
    memcpy(bytes + 8u, &value, 8u);
    memcpy(bytes + 16u, &tail, 8u);
    return (double)(int64_t)yon_rt_arm_section(bytes, sizeof bytes);
}

/* ============================================================== */
/* Vec: dynamic array on an arena strip (no malloc).                */
/*                                                                  */
/* Storage is a contiguous strip handed out by the xheap arena      */
/* (yon_xheap_strip_alloc). The handle is the f64 arena offset of   */
/* the strip; offset 0 is the "no strip" sentinel, so 0.0 reads as  */
/* "none". The strip carries its own header, no external registry:  */
/*   [0..3] uint32_t n     (live element count)                     */
/*   [4..7] uint32_t cap   (capacity in elements)                   */
/*   [8..]  cap doubles                                             */
/*                                                                  */
/* Mutability is in-place: set() writes the slot and push() appends */
/* into spare capacity, both keeping the same handle. This preserves */
/* the arena's bump budget (a persistent copy-on-write Vec would    */
/* burn through the 64 MB virtual arena, which never rewinds). When */
/* push() runs out of capacity it allocates a doubled strip, copies, */
/* and hands the old strip's whole pages back to the OS via          */
/* madvise(MADV_DONTNEED) - so the returned handle CHANGES on growth */
/* and callers must always use the handle push() returns (like a     */
/* std::vector reallocation).                                        */
/* ============================================================== */
#define YON_VEC_INIT_CAP 4u

/* Allocate a fresh strip with `cap` capacity; returns the f64 handle (arena
 * offset), or 0.0 on arena exhaustion. */
static double vec_make(uint32_t cap) {
    ensure_init();
    if (cap < YON_VEC_INIT_CAP) cap = YON_VEC_INIT_CAP;
    uint32_t bytes = 8u + cap * 8u;          /* header + cap doubles */
    uint32_t off = yon_xheap_strip_alloc(g_yon_heap, bytes);
    if (off == 0) {
        fprintf(stderr, "[YON-RT] vec: arena exhausted\n");
        return 0.0;
    }
    uint32_t *hdr = (uint32_t *)yon_xheap_strip_at(g_yon_heap, off);
    hdr[0] = 0u;     /* n   */
    hdr[1] = cap;    /* cap */
    return (double)off;
}

static uint32_t *vec_hdr(double handle) {
    ensure_init();
    uint32_t off = (uint32_t)handle;
    if (off == 0) return NULL;
    return (uint32_t *)yon_xheap_strip_at(g_yon_heap, off);
}

static double *vec_data(uint32_t *hdr) {
    return (double *)((uint8_t *)hdr + 8u);
}

/* empty() -> handle of a fresh, zero-length vec. */
double yon_rt_vec_empty(void) {
    return vec_make(YON_VEC_INIT_CAP);
}

/* size(h) -> element count (0 for an invalid handle). */
double yon_rt_vec_size(double handle) {
    uint32_t *hdr = vec_hdr(handle);
    return hdr ? (double)hdr[0] : 0.0;
}

/* get(h, idx) -> element at idx, or 0.0 if handle/index is out of range. */
double yon_rt_vec_get(double handle, double idx_d) {
    uint32_t *hdr = vec_hdr(handle);
    if (!hdr || idx_d < 0.0) return 0.0;
    uint32_t idx = (uint32_t)idx_d;
    if (idx >= hdr[0]) return 0.0;
    return vec_data(hdr)[idx];
}

/* set(h, idx, value) -> in-place write; returns the same handle. */
double yon_rt_vec_set(double handle, double idx_d, double value) {
    uint32_t *hdr = vec_hdr(handle);
    if (!hdr || idx_d < 0.0) return handle;
    uint32_t idx = (uint32_t)idx_d;
    if (idx < hdr[0]) vec_data(hdr)[idx] = value;
    return handle;
}

/* push(h, value) -> append. Fast path is in-place into spare capacity (same
 * handle). On a full strip it allocates a doubled strip, copies, appends,
 * trims the old strip back to the OS, and returns the NEW handle. An invalid
 * source handle starts a fresh one-element vec. */
double yon_rt_vec_push(double handle, double value) {
    uint32_t *hdr = vec_hdr(handle);
    if (!hdr) {
        double nh = vec_make(YON_VEC_INIT_CAP);
        uint32_t *nhdr = vec_hdr(nh);
        if (!nhdr) return 0.0;
        vec_data(nhdr)[0] = value;
        nhdr[0] = 1u;
        return nh;
    }
    uint32_t n = hdr[0], cap = hdr[1];
    if (n < cap) {                           /* fast path: in-place append */
        vec_data(hdr)[n] = value;
        hdr[0] = n + 1u;
        return handle;
    }
    /* grow: doubled strip, copy, append, trim the old strip */
    uint32_t new_cap = (cap == 0u) ? YON_VEC_INIT_CAP : cap * 2u;
    if (new_cap <= cap) {                    /* uint32 overflow guard */
        fprintf(stderr, "[YON-RT] vec: capacity overflow\n");
        return handle;
    }
    double nh = vec_make(new_cap);
    uint32_t *nhdr = vec_hdr(nh);
    if (!nhdr) return handle;                /* arena exhausted: keep old vec */
    hdr = vec_hdr(handle);                   /* re-fetch: strip_at recomputes  */
    double *src = vec_data(hdr);
    double *dst = vec_data(nhdr);
    for (uint32_t i = 0; i < n; i++) dst[i] = src[i];
    dst[n] = value;
    nhdr[0] = n + 1u;
    /* hand the old strip's whole pages back to the OS (no-op if < 1 page) */
    yon_xheap_strip_trim(g_yon_heap, (uint32_t)handle, 0u, 8u + cap * 8u);
    return nh;
}

/* ============================================================== */
/* S7 — LockedRing: capability tokens via the Co_0 group           */
/* ============================================================== */

/* Extern from the libmmgroup libraries (already linked via libmmgroup_mat24.so) */
extern uint32_t gen_leech2_op_word(uint32_t q0, uint32_t *g, uint32_t n);
extern uint32_t gen_leech2_op_word_leech2(uint32_t l, uint32_t *g,
                                           uint32_t n, uint32_t back);
extern uint32_t gen_leech2_subtype(uint64_t v2);
extern void mm_group_invert_word(uint32_t *w, uint32_t l);

/* Extern MPHF from our xleech2 library */

/* Monster generator tags used for the Co_0 action on Leech.
 * Co_0 is generated by {d, p, x, y, l}. We exclude 't' (specific to the
 * Monster, outside Co_0). */
#define MMGRP_TAG_D 0x10000000UL  /* Parker loop diagonal */
#define MMGRP_TAG_P 0x20000000UL  /* M24 permutation     */
#define MMGRP_TAG_X 0x30000000UL  /* Leech* translation  */
#define MMGRP_TAG_Y 0x40000000UL  /* Y-generator         */
#define MMGRP_TAG_L 0x60000000UL  /* Conway's xi         */
#define MMGRP_SIGN_INV 0x80000000UL  /* inverse marker    */

/* Sentinel per "key invalida". */
#define YON_RT_LOCKEDRING_KEY_INVALID ((double)-1.0)

/* Deterministic LCG (Numerical Recipes) for expanding seed -> key atoms.
 * Same seed -> same sequence -> same key (content-addressed
 * dedup in the xheap). */
static uint32_t lcg_next(uint32_t *state) {
    *state = (*state) * 1664525u + 1013904223u;
    return *state;
}

/* Generate a random but valid Co_0 atom. Tag weighted uniformly among
 * {d, p, x, y, l}, value adapted to the tag's range to avoid out-of-domain.
 * Bit 31 sign (forward/inverse) random. */
static uint32_t gen_random_co0_atom(uint32_t *lcg_state) {
    uint32_t r = lcg_next(lcg_state);
    uint32_t tag_choice = (r >> 24) % 5u;
    uint32_t sign = (r & 0x1u) ? MMGRP_SIGN_INV : 0u;
    uint32_t value = lcg_next(lcg_state);
    uint32_t tag, val;
    switch (tag_choice) {
        case 0:  /* d: Parker loop, value ∈ [0, 2^13) */
            tag = MMGRP_TAG_D;
            val = value & 0x1FFFu;
            break;
        case 1:  /* p: M24 permutation, value ∈ [0, 244823040) */
            tag = MMGRP_TAG_P;
            val = value % 244823040u;
            break;
        case 2:  /* x: Leech^* translation, value ∈ [0, 2^24) */
            tag = MMGRP_TAG_X;
            val = value & 0xFFFFFFu;
            break;
        case 3:  /* y: y-generator, value ∈ [0, 2^24) */
            tag = MMGRP_TAG_Y;
            val = value & 0xFFFFFFu;
            break;
        default: /* l: Conway's xi, value ∈ {0, 1, 2} */
            tag = MMGRP_TAG_L;
            val = value % 3u;
            break;
    }
    return sign | tag | val;
}

/* Payload layout of a key in the xheap: an array of N=8 atoms (32 fixed bytes). */
#pragma pack(push, 1)
typedef struct {
    uint32_t atoms[YON_RT_LOCKEDRING_KEY_ATOMS];
} yon_lockedring_key_t;
#pragma pack(pop)

_Static_assert(sizeof(yon_lockedring_key_t) ==
               YON_RT_LOCKEDRING_KEY_ATOMS * sizeof(uint32_t),
               "yon_lockedring_key_t must be exactly N*4 bytes");

double yon_rt_conway_gen_key(double seed) {
    ensure_init();
    uint32_t lcg = (uint32_t)seed;
    /* Initial mix to avoid small seeds that produce weak keys */
    lcg = lcg * 2654435769u + 0x9E3779B9u;
    yon_lockedring_key_t key;
    for (int i = 0; i < YON_RT_LOCKEDRING_KEY_ATOMS; i++) {
        key.atoms[i] = gen_random_co0_atom(&lcg);
    }
    uint32_t slot = yon_xheap_put_chain(g_yon_heap, &key, sizeof(key),
                                   YON_TAG_USER2);
    if (slot == YON_HEAP_SLOT_INVALID) {
        fprintf(stderr, "[YON-RT] conway_gen_key: xheap full\n");
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    return (double)slot;
}

/* Internal read: load the key from the xheap, return a pointer to the payload
 * (lifetime guaranteed by the content-addressed xheap, never compacted). */
static const yon_lockedring_key_t *load_key(double key_id) {
    if (key_id == YON_RT_LOCKEDRING_KEY_INVALID) return NULL;
    uint32_t slot = (uint32_t)key_id;
    if (slot == YON_HEAP_SLOT_INVALID) return NULL;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s || s->payload_size != sizeof(yon_lockedring_key_t)) return NULL;
    return (const yon_lockedring_key_t *)
        yon_xheap_slot_payload_any(s);
}

double yon_rt_conway_seal_slot(double slot_id_f64, double key_id) {
    ensure_init();
    const yon_lockedring_key_t *key = load_key(key_id);
    if (!key) {
        fprintf(stderr, "[YON-RT] conway_seal_slot: key invalida\n");
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    uint32_t slot_idx = yon_u32(slot_id_f64);
    if (slot_idx >= 196560u) {
        fprintf(stderr, "[YON-RT] conway_seal_slot: slot_idx %u fuori range Leech type-2\n",
                slot_idx);
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    /* slot_idx -> type-2 xcoord via MPHF */
    uint32_t xcoord = yon_mphf_unindex(slot_idx);
    if (xcoord == 0xFFFFFFFFu) {
        fprintf(stderr, "[YON-RT] conway_seal_slot: MPHF unindex fallita\n");
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    /* Co_0 action: copy atoms into a mutable buffer (the function might modify
     * them, although in practice gen_leech2_op_word does not). */
    uint32_t atoms[YON_RT_LOCKEDRING_KEY_ATOMS];
    memcpy(atoms, key->atoms, sizeof(atoms));
    uint32_t sealed_xcoord = gen_leech2_op_word(xcoord, atoms,
                                                 YON_RT_LOCKEDRING_KEY_ATOMS);
    /* Verify that the sealed value stays type-2 (Co_0 preserves the type) */
    if (gen_leech2_subtype((uint64_t)sealed_xcoord) >> 4 != 2u) {
        fprintf(stderr, "[YON-RT] conway_seal_slot: sealed non-type-2 (subtype=%u)\n",
                gen_leech2_subtype((uint64_t)sealed_xcoord));
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    /* xcoord -> slot_idx via inverse MPHF */
    uint32_t sealed_idx = yon_mphf_index(sealed_xcoord);
    if (sealed_idx == 0xFFFFFFFFu) {
        fprintf(stderr, "[YON-RT] conway_seal_slot: MPHF index fallita\n");
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    return (double)sealed_idx;
}

double yon_rt_conway_unseal_slot(double sealed_id_f64, double key_id) {
    ensure_init();
    const yon_lockedring_key_t *key = load_key(key_id);
    if (!key) {
        fprintf(stderr, "[YON-RT] conway_unseal_slot: key invalida\n");
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    uint32_t sealed_idx = yon_u32(sealed_id_f64);
    if (sealed_idx >= 196560u) {
        fprintf(stderr, "[YON-RT] conway_unseal_slot: sealed_idx %u fuori range\n",
                sealed_idx);
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    uint32_t sealed_xcoord = yon_mphf_unindex(sealed_idx);
    if (sealed_xcoord == 0xFFFFFFFFu) {
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    /* Apply the inverse Co_0 action: back=1 in gen_leech2_op_word_leech2.
     * NB: in libmmgroup, "back=1" inverts the word. Safe alternative path:
     * manual invert + forward. We use the manual invert for clarity. */
    uint32_t atoms[YON_RT_LOCKEDRING_KEY_ATOMS];
    memcpy(atoms, key->atoms, sizeof(atoms));
    mm_group_invert_word(atoms, YON_RT_LOCKEDRING_KEY_ATOMS);
    uint32_t unsealed_xcoord = gen_leech2_op_word(sealed_xcoord, atoms,
                                                    YON_RT_LOCKEDRING_KEY_ATOMS);
    if (gen_leech2_subtype((uint64_t)unsealed_xcoord) >> 4 != 2u) {
        fprintf(stderr, "[YON-RT] conway_unseal_slot: unsealed non-type-2\n");
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    uint32_t unsealed_idx = yon_mphf_index(unsealed_xcoord);
    if (unsealed_idx == 0xFFFFFFFFu) {
        return YON_RT_LOCKEDRING_KEY_INVALID;
    }
    return (double)unsealed_idx;
}

double yon_rt_conway_key_equal(double key_a, double key_b) {
    /* The xheap content-addressing guarantees: keys with the same atoms
     * collapse to the same slot. So equality = identity of the slot_index. */
    if (key_a == YON_RT_LOCKEDRING_KEY_INVALID ||
        key_b == YON_RT_LOCKEDRING_KEY_INVALID) {
        return 0.0;
    }
    return (key_a == key_b) ? 1.0 : 0.0;
}

/* ============================================================== */
/* Capability registry */
/* ============================================================== */

/* Runtime registry of capability tokens.
 * Honest: does NOT enforce compile-time flow analysis. Runtime check only.
 * Production would have: a type system extension + flow inference.
 *
 * API:
 *   yon_rt_cap_grant(name_hash) -> token_id (registers in the registry)
 *   yon_rt_cap_check(name_hash) -> 1.0 if present, 0.0 otherwise
 *   yon_rt_cap_revoke(name_hash) -> 0.0 success
 *
 * Implementation: a fixed array of 256 entries. Hash via the string.
 * Cap: 256 distinct runtime capabilities. */

#define YON_CAP_REGISTRY_CAP 256
static uint32_t cap_registry_hashes[YON_CAP_REGISTRY_CAP];
static uint8_t  cap_registry_used[YON_CAP_REGISTRY_CAP];

double yon_rt_cap_grant(double name_hash_d) {
    uint32_t h = (uint32_t)name_hash_d;
    /* a token is held at most once: a revoke leaves a hole before it, so the
       whole registry is read before a free entry is taken */
    uint32_t free_entry = YON_CAP_REGISTRY_CAP;
    for (uint32_t i = 0; i < YON_CAP_REGISTRY_CAP; i++) {
        if (cap_registry_used[i]) {
            if (cap_registry_hashes[i] == h) return (double)i;
        } else if (free_entry == YON_CAP_REGISTRY_CAP) {
            free_entry = i;
        }
    }
    if (free_entry == YON_CAP_REGISTRY_CAP) return -1.0; /* registry full */
    cap_registry_hashes[free_entry] = h;
    cap_registry_used[free_entry] = 1;
    return (double)free_entry;
}

double yon_rt_cap_check(double name_hash_d) {
    uint32_t h = (uint32_t)name_hash_d;
    for (uint32_t i = 0; i < YON_CAP_REGISTRY_CAP; i++) {
        if (cap_registry_used[i] && cap_registry_hashes[i] == h) return 1.0;
    }
    return 0.0;
}

double yon_rt_cap_revoke(double name_hash_d) {
    uint32_t h = (uint32_t)name_hash_d;
    for (uint32_t i = 0; i < YON_CAP_REGISTRY_CAP; i++) {
        if (cap_registry_used[i] && cap_registry_hashes[i] == h) {
            cap_registry_used[i] = 0;
            return 0.0;
        }
    }
    return -1.0;
}

/* ============================================================== */
/* Online schema evolution */
/* ============================================================== */

/* Runtime registry of versioned move declarations.
 * Honest: no dynamic re-tycheck, only version storage.
 * Production would have: a runtime loader + re-tycheck + migration.
 *
 * API:
 *   yon_rt_move_register_version(name_hash, version) -> 0 success
 *   yon_rt_move_current_version(name_hash) -> the current version or -1
 *
 * Use case: clients declare "move m1 version 2" at runtime; the runtime keeps
 * track of the most recent version. */

#define YON_MOVE_REGISTRY_CAP 128
static uint32_t move_registry_hashes[YON_MOVE_REGISTRY_CAP];
static uint32_t move_registry_versions[YON_MOVE_REGISTRY_CAP];
static uint8_t  move_registry_used[YON_MOVE_REGISTRY_CAP];

double yon_rt_move_register_version(double name_hash_d, double version_d) {
    uint32_t h = (uint32_t)name_hash_d;
    uint32_t v = (uint32_t)version_d;
    for (uint32_t i = 0; i < YON_MOVE_REGISTRY_CAP; i++) {
        if (move_registry_used[i] && move_registry_hashes[i] == h) {
            /* Update version (last-wins) */
            move_registry_versions[i] = v;
            return 0.0;
        }
    }
    for (uint32_t i = 0; i < YON_MOVE_REGISTRY_CAP; i++) {
        if (!move_registry_used[i]) {
            move_registry_hashes[i] = h;
            move_registry_versions[i] = v;
            move_registry_used[i] = 1;
            return 0.0;
        }
    }
    return -1.0; /* registry full */
}

double yon_rt_move_current_version(double name_hash_d) {
    uint32_t h = (uint32_t)name_hash_d;
    for (uint32_t i = 0; i < YON_MOVE_REGISTRY_CAP; i++) {
        if (move_registry_used[i] && move_registry_hashes[i] == h) {
            return (double)move_registry_versions[i];
        }
    }
    return -1.0;
}

/* ============================================================== */
/* Stdlib base                       */
/* ============================================================== */

#include <math.h>
#include <string.h>
#include <stdio.h>

/* Math */
double yon_rt_math_sqrt(double x)  { return sqrt(x); }
double yon_rt_math_abs(double x)   { return fabs(x); }
double yon_rt_math_floor(double x) { return floor(x); }
double yon_rt_math_ceil(double x)  { return ceil(x); }
double yon_rt_math_round(double x) { return round(x); }
double yon_rt_math_min(double a, double b) { return a < b ? a : b; }
double yon_rt_math_max(double a, double b) { return a > b ? a : b; }
double yon_rt_math_pow(double a, double b) { return pow(a, b); }
double yon_rt_math_log(double x)   { return log(x); }
double yon_rt_math_exp(double x)   { return exp(x); }
double yon_rt_math_sin(double x)   { return sin(x); }
double yon_rt_math_cos(double x)   { return cos(x); }
double yon_rt_math_pi(void)        { return 3.14159265358979323846; }
double yon_rt_math_e(void)         { return 2.71828182845904523536; }
/* Math.modulo (a mod b) e Math.gcd (Euclidean). */
double yon_rt_math_modulo(double a, double b) {
    if (b == 0.0) return 0.0;
    double q = floor(a / b);
    return a - q * b;
}
double yon_rt_math_gcd(double a_d, double b_d) {
    /* GCD su interi positivi via Euclidean (lavora su int64 per range) */
    int64_t a = (int64_t)fabs(a_d);
    int64_t b = (int64_t)fabs(b_d);
    while (b != 0) {
        int64_t t = b;
        b = a % b;
        a = t;
    }
    return (double)a;
}

/* Bits (24-bit context typical for Co_0) */
double yon_rt_bits_and(double a, double b) {
    return (double)((uint32_t)a & (uint32_t)b);
}
double yon_rt_bits_or(double a, double b) {
    return (double)((uint32_t)a | (uint32_t)b);
}
double yon_rt_bits_xor(double a, double b) {
    return (double)((uint32_t)a ^ (uint32_t)b);
}
double yon_rt_bits_not(double a) {
    /* mask a 24-bit (Co_0 context) */
    return (double)((~(uint32_t)a) & 0xFFFFFFu);
}
double yon_rt_bits_shl(double a, double n) {
    return (double)(((uint32_t)a) << ((uint32_t)n & 0x1Fu));
}
double yon_rt_bits_shr(double a, double n) {
    return (double)(((uint32_t)a) >> ((uint32_t)n & 0x1Fu));
}
double yon_rt_bits_popcount(double a) {
    return (double)__builtin_popcount((uint32_t)a);
}

/* IO (debug) */
double yon_rt_io_print_num(double x) {
    printf("%g\n", x);
    return 0.0;
}

/* ============================================================== */
/* Stdlib estesa:                    */
/* String, Time, Random                                            */
/* ============================================================== */

#include <time.h>

/* String pool: each "string" is an xheap slot with bytes. */
/* Strings represented as xheap IDs, content-addressed. */

#define YON_STR_MAX_LEN 1024

double yon_rt_string_from_int(double n_d) {
    ds_ensure_init();
    /* Convert an int to a decimal string (e.g. 42 -> "42"). Save in the xheap. */
    char buf[32];
    int n = (int)n_d;
    snprintf(buf, sizeof(buf), "%d", n);
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, buf, strlen(buf) + 1, YON_TAG_USER1);
    return (double)slot;
}

double yon_rt_string_length(double str_id_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)str_id_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return 0.0;
    const char *p = (const char *)yon_xheap_slot_payload_any(s);
    if (!p) return 0.0;
    return (double)strlen(p);
}

double yon_rt_string_concat(double a_id_d, double b_id_d) {
    ds_ensure_init();
    uint32_t sa = (uint32_t)a_id_d, sb = (uint32_t)b_id_d;
    const yon_xheap_slot_t *xa = yon_xheap_get_chain(sa);
    const yon_xheap_slot_t *xb = yon_xheap_get_chain(sb);
    if (!xa || !xb) return 0.0;
    const char *pa = (const char *)yon_xheap_slot_payload_any(xa);
    const char *pb = (const char *)yon_xheap_slot_payload_any(xb);
    if (!pa || !pb) return 0.0;
    size_t la = strlen(pa), lb = strlen(pb);
    /* No length cap. Stack buffer for the common case, heap
     * for large results; the limit is memory (and the heap arena, which
     * the chain extends by itself). */
    char stack_buf[1024];
    size_t need = la + lb + 1;
    char *heap_buf = NULL;
    char *buf;
    if (need <= sizeof(stack_buf)) {
        buf = stack_buf;
    } else {
        /* The build buffer is throwaway (only the interned result is kept), so it
           must NOT compete for the content-addressed arena. strip_alloc bumps a
           64MB arena that never rewinds; a full arena made it fail here and this
           function returned the EMPTY string, silently collapsing large outputs
           (the self-host whole-program emit hit exactly this). Use an mmap scratch,
           freed right after the interned result is chained. */
        heap_buf = mmap(NULL, need, PROT_READ | PROT_WRITE,
                        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (heap_buf == MAP_FAILED) return 0.0;
        buf = heap_buf;
    }
    memcpy(buf, pa, la);
    memcpy(buf + la, pb, lb);
    buf[la + lb] = 0;
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, buf, (uint32_t)need, YON_TAG_USER1);
    if (heap_buf) munmap(heap_buf, need);
    return (double)slot;
}

double yon_rt_string_equal(double a_id_d, double b_id_d) {
    uint32_t sa = (uint32_t)a_id_d, sb = (uint32_t)b_id_d;
    /* Content-addressed: same slot ⟺ same bytes. */
    return (sa == sb) ? 1.0 : 0.0;
}

double yon_rt_string_char_at(double str_id_d, double idx_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)str_id_d;
    int idx = (int)idx_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return -1.0;
    const char *p = (const char *)yon_xheap_slot_payload_any(s);
    if (!p || idx < 0 || idx >= (int)strlen(p)) return -1.0;
    return (double)((unsigned char)p[idx]);
}

double yon_rt_string_print(double str_id_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)str_id_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) { printf("(invalid string id)\n"); return 0.0; }
    const char *p = (const char *)yon_xheap_slot_payload_any(s);
    printf("%s\n", p ? p : "");
    return 0.0;
}

/* ============================================================== */
/* String extensions. */
/* ============================================================== */

/* String.parse_number(s) -> number. Expression: int or float, tolerates spaces. */
double yon_rt_string_parse_number(double str_id_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)str_id_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return 0.0;
    const char *p = (const char *)yon_xheap_slot_payload_any(s);
    if (!p) return 0.0;
    while (*p == ' ' || *p == '\t') p++;
    return strtod(p, NULL);
}

/* String.substring(s, start, len) -> String slot */
double yon_rt_string_substring(double str_id_d, double start_d, double len_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)str_id_d;
    int start = (int)start_d;
    int len = (int)len_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return 0.0;
    const char *p = (const char *)yon_xheap_slot_payload_any(s);
    if (!p) return 0.0;
    int total_len = (int)strlen(p);
    if (start < 0 || start > total_len) return 0.0;
    if (len < 0) len = 0;
    if (start + len > total_len) len = total_len - start;
    char stack_buf[1024];
    size_t need = (size_t)len + 1;
    uint32_t fb_off = 0;
    char *buf;
    if (need <= sizeof(stack_buf)) {
        buf = stack_buf;
    } else {
        fb_off = yon_xheap_strip_alloc(g_ds_heap, (uint32_t)need);
        if (fb_off == 0) return 0.0;
        buf = (char *)yon_xheap_strip_at(g_ds_heap, fb_off);
    }
    memcpy(buf, p + start, len);
    buf[len] = 0;
    uint32_t new_slot = yon_xheap_put_chain(g_ds_heap, buf, (uint32_t)need, YON_TAG_USER1);
    if (fb_off != 0)
        yon_xheap_strip_trim(g_ds_heap, fb_off, 0u, (uint32_t)need);
    return (double)new_slot;
}

/* String.find_char(s, char_code, from_idx) -> idx (-1 if not found) */
double yon_rt_string_find_char(double str_id_d, double char_code_d, double from_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)str_id_d;
    int c = (int)char_code_d;
    int from = (int)from_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return -1.0;
    const char *p = (const char *)yon_xheap_slot_payload_any(s);
    if (!p) return -1.0;
    int len = (int)strlen(p);
    if (from < 0) from = 0;
    for (int i = from; i < len; i++) {
        if ((unsigned char)p[i] == (unsigned char)c) return (double)i;
    }
    return -1.0;
}

/* A one-character string from a character code (the low 8 bits). */
double yon_rt_string_from_char(double char_code_d) {
    ds_ensure_init();
    char buf[2];
    buf[0] = (char)((int)char_code_d & 0xFF);
    buf[1] = 0;
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, buf, 2, YON_TAG_USER1);
    return (double)slot;
}

/* ============================================================== */
/* File stdlib — File.read_text(path: String) -> String   */
/* ============================================================== */

double yon_rt_file_read_text(double path_id_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)path_id_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return 0.0;
    const char *path = (const char *)yon_xheap_slot_payload_any(s);
    if (!path) return 0.0;
    FILE *f = fopen(path, "r");
    if (!f) return 0.0;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    if (sz <= 0 || sz >= 16*1024*1024) { fclose(f); return 0.0; }
    /* Read the whole file, no fixed length cap (the size check above bounds it
       at 16 MB): an mmap'd buffer sized to the file, so a large source, e.g.
       the self-host compiler itself, is read whole. */
    size_t cap = (size_t)sz + 1;
    char *buf = mmap(NULL, cap, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (buf == MAP_FAILED) { fclose(f); return 0.0; }
    size_t r = fread(buf, 1, (size_t)sz, f);
    buf[r] = 0;
    fclose(f);
    uint32_t out_slot = yon_xheap_put_chain(g_ds_heap, buf, (uint32_t)(r + 1), YON_TAG_USER1);
    munmap(buf, cap);
    return (double)out_slot;
}

double yon_rt_file_exists(double path_id_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)path_id_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return 0.0;
    const char *path = (const char *)yon_xheap_slot_payload_any(s);
    if (!path) return 0.0;
    FILE *f = fopen(path, "r");
    if (f) { fclose(f); return 1.0; }
    return 0.0;
}

/* ============================================================== */
/* System perimeter — File write, Env, Args                        */
/* ============================================================== */

/* Shared idiom: a String is an xheap slot on g_ds_heap whose payload is a
 * NUL-terminated C string; the handle travels as f64. 0.0 = failure, the
 * same sentinel convention as yon_rt_file_read_text. */
static const char *yon_ds_cstr(double id_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)id_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return NULL;
    return (const char *)yon_xheap_slot_payload_any(s);
}

static double yon_ds_string(const char *str) {
    if (!str) return 0.0;
    ds_ensure_init();
    /* No length cap and no copy buffer: str is already a valid C string in
       memory; put_chain interns (copies) it into the heap directly. */
    size_t len = strlen(str);
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, str, (uint32_t)(len + 1), YON_TAG_USER1);
    return (double)slot;
}

/* ============================================================== */
/* Buffer — the transient string forge (NOT content-addressed).            */
/* The place where content-addressed String values are BORN, not a third   */
/* heap: a linear, mmap-backed builder that bump-appends bytes and interns  */
/* ONCE at finish. This turns an O(n^2) concat fold (each concat interns a  */
/* growing prefix into the content arena) into O(n) + a single intern. Its  */
/* own storage is a private mmap region (lazy: physical RAM only for the    */
/* pages it touches), doubled on demand and munmap'd at finish — so it      */
/* NEVER competes with, nor leaks, the content-addressed arena.             */
/* ============================================================== */
#define YON_MAX_BUFFERS   64u
#define YON_BUFFER_INIT   (16u * 1024u * 1024u)   /* initial reservation, lazy */
typedef struct { char *base; size_t off; size_t cap; int in_use; } yon_buffer_t;
static yon_buffer_t g_buffer_pool[YON_MAX_BUFFERS];

/* Grow b to hold at least `need` bytes, doubling the reservation. Aborts
   loudly on a genuine mmap failure (out of address space / RAM): the runtime
   never silently drops bytes it was asked to append. */
static void yon_buffer_grow(yon_buffer_t *b, size_t need) {
    size_t newcap = b->cap ? b->cap : (size_t)YON_BUFFER_INIT;
    while (newcap < need) {
        if (newcap > ((size_t)-1) / 2) { newcap = need; break; }  /* saturate near the ceiling */
        newcap *= 2;
    }
    char *nb = mmap(NULL, newcap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (nb == MAP_FAILED) {
        yon_rt_refuse_with(YON_REFUSAL_BufferNotGrown, (int64_t)newcap, 0, 0);
    }
    memcpy(nb, b->base, b->off);
    munmap(b->base, b->cap);
    b->base = nb;
    b->cap = newcap;
}

/* make() -> a fresh buffer handle (>0), or 0.0 if the pool is exhausted. */
double yon_rt_buffer_new(void) {
    for (uint32_t i = 0; i < YON_MAX_BUFFERS; i++) {
        if (!g_buffer_pool[i].in_use) {
            char *base = mmap(NULL, (size_t)YON_BUFFER_INIT, PROT_READ | PROT_WRITE,
                              MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
            if (base == MAP_FAILED) return 0.0;
            g_buffer_pool[i].base = base;
            g_buffer_pool[i].off = 0;
            g_buffer_pool[i].cap = (size_t)YON_BUFFER_INIT;
            g_buffer_pool[i].in_use = 1;
            return (double)(i + 1);   /* handle = index + 1; 0 is the invalid sentinel */
        }
    }
    fprintf(stderr, "[YON-RT] Buffer pool exhausted (%u live buffers)\n", YON_MAX_BUFFERS);
    return 0.0;
}

/* append(buf, str) -> buf (for chaining). Grows the arena as needed; the only
   failure mode is a genuine OOM inside grow(), which aborts loudly. */
double yon_rt_buffer_append(double buf_id_d, double str_id_d) {
    uint32_t idx = (uint32_t)buf_id_d;
    if (idx == 0 || idx > YON_MAX_BUFFERS) return 0.0;
    yon_buffer_t *b = &g_buffer_pool[idx - 1];
    if (!b->in_use) return 0.0;
    const char *str = yon_ds_cstr(str_id_d);
    if (!str) return buf_id_d;                 /* nothing to append */
    size_t len = strlen(str);
    if (b->off + len + 1u > b->cap) yon_buffer_grow(b, b->off + len + 1u);  /* +1: room for NUL */
    memcpy(b->base + b->off, str, len);
    b->off += len;
    return buf_id_d;
}

/* finish(buf) -> the accumulated content as an interned String; frees the buffer. */
double yon_rt_buffer_finish(double buf_id_d) {
    uint32_t idx = (uint32_t)buf_id_d;
    if (idx == 0 || idx > YON_MAX_BUFFERS) return 0.0;
    yon_buffer_t *b = &g_buffer_pool[idx - 1];
    if (!b->in_use) return 0.0;
    ds_ensure_init();
    if (b->off + 1u > (size_t)UINT32_MAX) {   /* the content heap interns 32-bit lengths */
        yon_rt_refuse_with(YON_REFUSAL_BufferTooLarge, (int64_t)b->off, 0, 0);
    }
    b->base[b->off] = 0;   /* in bounds: append/grow always keep off + 1 <= cap */
    uint32_t slot = yon_xheap_put_chain(g_ds_heap, b->base, (uint32_t)(b->off + 1), YON_TAG_USER1);
    munmap(b->base, b->cap);
    b->base = NULL;
    b->off = 0;
    b->cap = 0;
    b->in_use = 0;
    return (double)slot;
}

static double yon_rt_file_put_text(double path_id_d, double content_id_d,
                                   const char *mode) {
    const char *path = yon_ds_cstr(path_id_d);
    const char *content = yon_ds_cstr(content_id_d);
    if (!path || !content) return 0.0;
    FILE *f = fopen(path, mode);
    if (!f) return 0.0;
    size_t len = strlen(content);
    size_t w = fwrite(content, 1, len, f);
    int rc = fclose(f);
    return (w == len && rc == 0) ? 1.0 : 0.0;
}

/* File.write_text(path, content) -> 1.0 ok / 0.0 fail (truncating write) */
double yon_rt_file_write_text(double path_id_d, double content_id_d) {
    return yon_rt_file_put_text(path_id_d, content_id_d, "w");
}

/* File.append_text(path, content) -> 1.0 ok / 0.0 fail */
double yon_rt_file_append_text(double path_id_d, double content_id_d) {
    return yon_rt_file_put_text(path_id_d, content_id_d, "a");
}

/* String literal interning: called once per literal occurrence with the
 * address of the module's global bytes. The heap is content-addressed, so
 * the intern is idempotent: same literal, same slot, zero duplication. */
double yon_rt_string_lit(const char *bytes) {
    ds_ensure_init();
    return yon_ds_string(bytes);
}

/* Forwarding shim for yon_rt_text_to_prop (defined earlier in the file,
 * before yon_ds_cstr exists). */
const char *yon_ds_cstr_fwd(double h) { return yon_ds_cstr(h); }

/* Env.get(name) -> String handle, or 0.0 if the variable is not set */
double yon_rt_env_get(double name_id_d) {
    const char *name = yon_ds_cstr(name_id_d);
    if (!name) return 0.0;
    const char *val = getenv(name);
    if (!val) return 0.0;
    return yon_ds_string(val);
}

/* Env.has(name) -> 1.0 / 0.0 */
double yon_rt_env_has(double name_id_d) {
    const char *name = yon_ds_cstr(name_id_d);
    if (!name) return 0.0;
    return getenv(name) ? 1.0 : 0.0;
}

/* Args.count() -> number of process arguments (argv[0] included).
 * Args.get(i) -> argv[i] as a String handle, 0.0 if out of range.
 * The raw argv stashed by yon_rt_set_args is exposed as-is: a served
 * process (`--serve2 <Name>`) sees its serve flags like any other arg. */
double yon_rt_args_count(void) {
    return (double)g_argc;
}

double yon_rt_args_get(double i_d) {
    int i = (int)i_d;
    if (i < 0 || i >= g_argc || !g_argv) return 0.0;
    return yon_ds_string(g_argv[i]);
}

/* ============================================================== */
/* Bits.fold — apply op to each set bit of a value                 */
/* ============================================================== */

/* Bits.fold(value, op_id, init) -> apply op to init for each set bit.
 * op_id: 0=ADD (count bits), 1=OR, 2=MAX index, 3=running sum of indices */
double yon_rt_bits_fold(double value_d, double op_id_d, double init_d) {
    uint64_t v = (uint64_t)value_d;
    int op_id = (int)op_id_d;
    double acc = init_d;
    int max_idx = 0;
    for (int i = 0; i < 64; i++) {
        if (v & (1ull << i)) {
            switch (op_id) {
                case 0: acc += 1.0; break;
                case 1: acc = (double)((uint64_t)acc | (1ull << i)); break;
                case 2: max_idx = i; break;
                case 3: acc += (double)i; break;
                default: break;
            }
        }
    }
    if (op_id == 2) return (double)max_idx;
    return acc;
}

/* Time */
/* The clock of the nanoseconds: on macOS CLOCK_MONOTONIC counts whole
 * microseconds, CLOCK_MONOTONIC_RAW counts the ticks of the machine (tens of
 * nanoseconds); elsewhere CLOCK_MONOTONIC already counts nanoseconds. */
#ifndef YON_CLOCK_MONOTONIC_NS
#if defined(__APPLE__)
#define YON_CLOCK_MONOTONIC_NS CLOCK_MONOTONIC_RAW
#else
#define YON_CLOCK_MONOTONIC_NS CLOCK_MONOTONIC
#endif
#endif
double yon_rt_time_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)(ts.tv_sec * 1000) + (double)(ts.tv_nsec / 1000000);
}

double yon_rt_time_now_ns(void) {
    struct timespec ts;
    clock_gettime(YON_CLOCK_MONOTONIC_NS, &ts);
    return (double)(ts.tv_sec * 1000000000ull + ts.tv_nsec);
}

/* Random: LCG seeded. */
static uint32_t rng_state = 0x12345678u;

double yon_rt_random_seed(double seed_d) {
    rng_state = (uint32_t)seed_d;
    return 0.0;
}

double yon_rt_random_int(void) {
    /* LCG: Numerical Recipes constants */
    rng_state = rng_state * 1664525u + 1013904223u;
    return (double)rng_state;
}

double yon_rt_random_range(double lo_d, double hi_d) {
    rng_state = rng_state * 1664525u + 1013904223u;
    int lo = (int)lo_d, hi = (int)hi_d;
    if (hi <= lo) return (double)lo;
    int range = hi - lo;
    return (double)(lo + (int)(rng_state % (uint32_t)range));
}

/* Crypto: FNV-1a 32-bit over the string bytes; not cryptographic. */
double yon_rt_crypto_fnv1a(double str_id_d) {
    ds_ensure_init();
    uint32_t slot = (uint32_t)str_id_d;
    const yon_xheap_slot_t *s = yon_xheap_get_chain(slot);
    if (!s) return 0.0;
    const char *p = (const char *)yon_xheap_slot_payload_any(s);
    if (!p) return 0.0;
    uint32_t h = 0x811c9dc5u;
    for (; *p; p++) {
        h ^= (uint8_t)*p;
        h *= 0x01000193u;
    }
    return (double)h;
}

double yon_rt_crypto_hash_int(double n_d) {
    uint32_t v = (uint32_t)n_d;
    /* xxHash-like avalanche */
    v ^= v >> 16;
    v *= 0x85ebca6bu;
    v ^= v >> 13;
    v *= 0xc2b2ae35u;
    v ^= v >> 16;
    return (double)v;
}



extern uint32_t mat24_syndrome(uint32_t v, uint32_t u);


/* Bits.bor_64 - 64-bit OR. */
double yon_rt_bits_or_64(double a, double b) {
    return (double)((uint64_t)a | (uint64_t)b);
}
double yon_rt_bits_and_64(double a, double b) {
    return (double)((uint64_t)a & (uint64_t)b);
}
double yon_rt_bits_xor_64(double a, double b) {
    return (double)((uint64_t)a ^ (uint64_t)b);
}

/* ============================================================== */
/* Wire DTO transport, seal 2: recursive length-prefixed frames    */
/* ============================================================== */
/* A value crosses a wire as a frame: [u64 root][u32 body_len][body]. The
 * root is the type root of the value's type (for a place, the identity head
 * of its sections: its name, then the name and the root of each field in
 * declaration order). Two Spaces that disagree on the type disagree on the
 * root, so the root is the type guard of the wire: the consumer compares each
 * frame with the root it awaited and refuses any other, never rebuilding a
 * value of another shape. The body follows the type, positional and untagged:
 *   scalar   its 8 raw bytes
 *   string   [u32 len][len bytes]
 *   place    the fields in declaration order; a field of place type is its
 *            own frame, so its root is checked too
 *   list     [u32 count] then the elements, first to last
 *   map      [u32 count] then key, value, key, value ... (HashMap, XRelMap)
 *   set      [u32 count] then the elements (HashSet, XRelSet)
 * A place inside a collection is a frame as well. The receiver rebuilds every
 * value in its own heaps: a place as a section, a collection as a persistent
 * collection, by the same set / add a program would call. Lengths are u32
 * native-endian: the shm wire is one machine, one build. */

#define YON_WIRE_MAX_TYPES  256u
#define YON_WIRE_MAX_FIELDS 64u

typedef struct {
    uint64_t root;
    uint32_t kind;   /* YON_WIRE_KIND_* */
    uint32_t n;      /* fields of a place; 1 for a list or set; 2 for a map */
    uint64_t kids[YON_WIRE_MAX_FIELDS];   /* their type roots */
    int      used;
} yon_wire_type_t;

static yon_wire_type_t g_wire_types[YON_WIRE_MAX_TYPES];
static uint32_t g_wire_n_types = 0;

static yon_wire_type_t *wire_type_slot(uint64_t root) {
    for (uint32_t i = 0; i < g_wire_n_types; i++)
        if (g_wire_types[i].used && g_wire_types[i].root == root) return &g_wire_types[i];
    if (g_wire_n_types >= YON_WIRE_MAX_TYPES) {
        yon_rt_refuse_with(YON_REFUSAL_TypeTableFull, (int64_t)root, 0, 0);
    }
    yon_wire_type_t *e = &g_wire_types[g_wire_n_types++];
    memset(e, 0, sizeof *e);
    e->root = root;
    e->used = 1;
    return e;
}

void yon_rt_register_type(uint64_t root, uint32_t kind, uint32_t n,
                          const uint64_t *kids) {
    if (n > YON_WIRE_MAX_FIELDS)
        yon_rt_refuse_with(YON_REFUSAL_TypeHasTooManyFields, n, YON_WIRE_MAX_FIELDS, 0);
    yon_wire_type_t *e = wire_type_slot(root);
    e->kind = kind;
    e->n = n;
    for (uint32_t i = 0; i < n; i++) e->kids[i] = kids[i];
}

/* The same, as the lowered code calls it: numbers only, a root as two 32-bit
 * halves; the type first, then each part by its index. */
void yon_rt_wire_type(double hi, double lo, double kind, double n) {
    yon_wire_type_t *e = wire_type_slot(yon_root_of_halves(hi, lo));
    e->kind = (uint32_t)kind;
    if ((uint32_t)n > YON_WIRE_MAX_FIELDS)
        yon_rt_refuse_with(YON_REFUSAL_TypeHasTooManyFields, (int64_t)n, YON_WIRE_MAX_FIELDS, 0);
    e->n = (uint32_t)n;
}
void yon_rt_wire_type_part(double hi, double lo, double i, double khi, double klo) {
    yon_wire_type_t *e = wire_type_slot(yon_root_of_halves(hi, lo));
    if ((uint32_t)i >= YON_WIRE_MAX_FIELDS)
        yon_rt_refuse_with(YON_REFUSAL_TypeHasTooManyFields, (int64_t)i + 1, YON_WIRE_MAX_FIELDS, 0);
    e->kids[(uint32_t)i] = yon_root_of_halves(khi, klo);
}

/* (declared, sub-object): a place under another by `this <`, which crosses
 * where the other is declared, by its own frame */
#define YON_WIRE_MAX_SUBS 256
static uint64_t g_wire_subs[YON_WIRE_MAX_SUBS][2];
static uint32_t g_wire_n_subs;
void yon_rt_wire_sub(double shi, double slo, double bhi, double blo) {
    if (g_wire_n_subs >= YON_WIRE_MAX_SUBS)
        yon_rt_refuse_with(YON_REFUSAL_SubTableFull, YON_WIRE_MAX_SUBS, 0, 0);
    g_wire_subs[g_wire_n_subs][0] = yon_root_of_halves(shi, slo);
    g_wire_subs[g_wire_n_subs][1] = yon_root_of_halves(bhi, blo);
    g_wire_n_subs++;
}
static int wire_is_sub(uint64_t declared, uint64_t own) {
    for (uint32_t i = 0; i < g_wire_n_subs; i++)
        if (g_wire_subs[i][0] == declared && g_wire_subs[i][1] == own) return 1;
    return 0;
}

static const yon_wire_type_t *wire_type(uint64_t root) {
    for (uint32_t i = 0; i < g_wire_n_types; i++)
        if (g_wire_types[i].used && g_wire_types[i].root == root)
            return &g_wire_types[i];
    fprintf(stderr, "[YON-RT] wire: no type registered for root %016llx\n",
            (unsigned long long)root);
    return NULL;
}

/* A growable byte buffer on the floor (mmap): a message being written or
 * being assembled from its pieces. */
static int wbuf_reserve(yon_wire_buf_t *b, size_t extra) {
    if (b->len + extra <= b->cap) return 0;
    size_t cap = b->cap ? b->cap : 65536u;
    while (cap < b->len + extra) cap *= 2;
    void *np = mmap(NULL, cap, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (np == MAP_FAILED) return -1;
    if (b->p) { memcpy(np, b->p, b->len); munmap(b->p, b->cap); }
    b->p = (uint8_t *)np;
    b->cap = cap;
    return 0;
}
static int wbuf_put(yon_wire_buf_t *b, const void *src, size_t n) {
    if (wbuf_reserve(b, n) != 0) return -1;
    memcpy(b->p + b->len, src, n);
    b->len += n;
    return 0;
}
void yon_rt_wire_buf_free(yon_wire_buf_t *b) {
    if (b->p) munmap(b->p, b->cap);
    b->p = NULL; b->len = b->cap = 0;
}

static int wire_enc(yon_wire_buf_t *b, uint64_t root, double v);

/* A field of a place holds a number, a string or a collection as its f64
 * bits (the carrier its type gives, the same in a field and in a body), and
 * a place as its section. */

/* a place, by its section: the frame header, the fields, the length */
static int wire_enc_section(yon_wire_buf_t *b, const yon_wire_type_t *t,
                            yon_section_t sec) {
    uint8_t inst[8u + YON_WIRE_MAX_FIELDS * 8];
    int32_t pn = yon_rt_flatten(sec, inst, sizeof(inst));
    if (pn < 8) return -1;
    /* the section says what it is (its head of identity): a sub-object
     * passed where its super is declared is copied by its own frame, never
     * by the frame of the declared type, which does not describe it */
    uint64_t own = yon_root_read_le(inst), declared = t->root;
    if (own != declared) {
        const yon_wire_type_t *ot = wire_is_sub(declared, own) ? wire_type(own) : NULL;
        if (!ot || ot->kind != YON_WIRE_KIND_PLACE) {
            fprintf(stderr, "[YON-RT] wire: a section of root %016llx where %016llx "
                    "was declared\n", (unsigned long long)own,
                    (unsigned long long)declared);
            return -1;
        }
        t = ot;
    }
    if (t->n > YON_WIRE_MAX_FIELDS || pn != (int32_t)(8u + t->n * 8u)) return -1;
    uint32_t zero = 0;
    if (wbuf_put(b, &t->root, 8u) || wbuf_put(b, &zero, 4u)) return -1;
    size_t body = b->len;
    for (uint32_t i = 0; i < t->n; i++) {
        const yon_wire_type_t *ft = wire_type(t->kids[i]);
        if (!ft) return -1;
        uint8_t *slot = inst + 8u + i * 8u;
        if (ft->kind == YON_WIRE_KIND_PLACE) {
            int64_t raw;
            memcpy(&raw, slot, 8u);
            if (wire_enc_section(b, ft, (yon_section_t)raw) != 0)
                return -1;
        } else {
            double fv;
            memcpy(&fv, slot, 8u);
            if (wire_enc(b, ft->root, fv) != 0) return -1;
        }
    }
    uint32_t len = (uint32_t)(b->len - body);
    memcpy(b->p + body - 4u, &len, 4u);
    return 0;
}

typedef struct { yon_wire_buf_t *b; uint64_t k, v; int map; int err; } wire_each_t;
static void wire_enc_entry(uint64_t k, uint64_t v, void *ctx) {
    wire_each_t *c = (wire_each_t *)ctx;
    if (c->err) return;
    if (wire_enc(c->b, c->k, bits_value(k)) != 0) { c->err = 1; return; }
    if (c->map && wire_enc(c->b, c->v, bits_value(v)) != 0) c->err = 1;
}

/* the body of a value of type root (a place writes its whole frame) */
static int wire_enc(yon_wire_buf_t *b, uint64_t root, double v) {
    const yon_wire_type_t *t = wire_type(root);
    if (!t) return -1;
    switch (t->kind) {
    case YON_WIRE_KIND_SCALAR:
        return wbuf_put(b, &v, 8u);
    case YON_WIRE_KIND_STRING: {
        const char *p = yon_ds_cstr(v);
        uint32_t n = p ? (uint32_t)strlen(p) : 0u;
        if (wbuf_put(b, &n, 4u)) return -1;
        return n ? wbuf_put(b, p, n) : 0;
    }
    case YON_WIRE_KIND_PLACE:
        return wire_enc_section(b, t, (yon_section_t)(uint64_t)(int64_t)v);
    case YON_WIRE_KIND_LIST: {
        uint32_t n = 0;
        for (double c = v; c >= 0.0; c = yon_rt_arm_field(c, 1u)) n++;
        if (wbuf_put(b, &n, 4u)) return -1;
        for (double c = v; c >= 0.0; c = yon_rt_arm_field(c, 1u)) {
            if (wire_enc(b, t->kids[0], yon_rt_arm_field(c, 0u)) != 0) return -1;
        }
        return 0;
    }
    case YON_WIRE_KIND_MAP: case YON_WIRE_KIND_SET:
    case YON_WIRE_KIND_XMAP: case YON_WIRE_KIND_XSET: {
        int leech = t->kind == YON_WIRE_KIND_XMAP || t->kind == YON_WIRE_KIND_XSET;
        const yon_trie_store_t *st = leech ? &g_leech_store : &g_fnv_store;
        uint32_t r = leech ? xrel_root(v) : map_root(v);
        uint32_t n = yon_trie_size(st, r);
        if (wbuf_put(b, &n, 4u)) return -1;
        wire_each_t c = { b, t->kids[0], t->n > 1 ? t->kids[1] : 0,
                          t->kind == YON_WIRE_KIND_MAP || t->kind == YON_WIRE_KIND_XMAP, 0 };
        yon_trie_each(st, r, wire_enc_entry, &c);
        return c.err ? -1 : 0;
    }
    default:
        return -1;
    }
}

int yon_rt_wire_encode(yon_wire_buf_t *b, uint64_t root, double v) {
    ensure_init();
    ds_ensure_init();
    b->len = 0;
    const yon_wire_type_t *t = wire_type(root);
    if (!t) return -1;
    if (t->kind == YON_WIRE_KIND_PLACE) return wire_enc(b, root, v);
    uint32_t zero = 0;
    if (wbuf_put(b, &root, 8u) || wbuf_put(b, &zero, 4u)) return -1;
    if (wire_enc(b, root, v) != 0) return -1;
    uint32_t len = (uint32_t)(b->len - YON_WIRE_HDR_BYTES);
    memcpy(b->p + 8u, &len, 4u);
    return 0;
}

typedef struct { const uint8_t *p; size_t n, cur; uint32_t heap; } wire_rd_t;

static int wire_take(wire_rd_t *r, void *dst, size_t k) {
    if (r->cur + k > r->n) return -1;
    memcpy(dst, r->p + r->cur, k);
    r->cur += k;
    return 0;
}

static int wire_dec(wire_rd_t *r, uint64_t root, double *out);

/* a place frame whose root must be root */
static int wire_dec_section(wire_rd_t *r, const yon_wire_type_t *t,
                            yon_section_t *out) {
    uint64_t fr;
    uint32_t len;
    if (wire_take(r, &fr, 8u) || wire_take(r, &len, 4u)) return -1;
    if (fr != t->root && wire_is_sub(t->root, fr)) {
        const yon_wire_type_t *own = wire_type(fr);
        if (own && own->kind == YON_WIRE_KIND_PLACE) t = own;
    }
    if (fr != t->root) {
        fprintf(stderr,
                "error: wire: a frame of type root %016llx arrived where %016llx "
                "was awaited; the two Spaces declare different types\n",
                (unsigned long long)fr, (unsigned long long)t->root);
        return -1;
    }
    size_t end = r->cur + len;
    if (end > r->n || t->n > YON_WIRE_MAX_FIELDS) return -1;
    uint8_t inst[YON_WIRE_MAX_FIELDS * 8];
    for (uint32_t i = 0; i < t->n; i++) {
        const yon_wire_type_t *ft = wire_type(t->kids[i]);
        if (!ft) return -1;
        if (ft->kind == YON_WIRE_KIND_PLACE) {
            yon_section_t sub;
            if (wire_dec_section(r, ft, &sub) != 0) return -1;
            memcpy(inst + i * 8u, &sub, 8u);
        } else {
            double fv;
            if (wire_dec(r, ft->root, &fv) != 0) return -1;
            memcpy(inst + i * 8u, &fv, 8u);
        }
    }
    if (r->cur != end) {   /* loud on structural drift, never silent */
        fprintf(stderr, "[YON-RT] wire: a frame's body is not its declared length\n");
        return -1;
    }
    *out = yon_rt_section_r(r->heap, inst, t->n * 8u, t->root, 0u);
    return *out == YON_SECTION_INVALID ? -1 : 0;
}

static int wire_dec(wire_rd_t *r, uint64_t root, double *out) {
    const yon_wire_type_t *t = wire_type(root);
    if (!t) return -1;
    switch (t->kind) {
    case YON_WIRE_KIND_SCALAR:
        return wire_take(r, out, 8u);
    case YON_WIRE_KIND_STRING: {
        uint32_t n;
        if (wire_take(r, &n, 4u) || r->cur + n > r->n) return -1;
        yon_wire_buf_t tmp = { 0 };
        if (wbuf_put(&tmp, r->p + r->cur, n) || wbuf_put(&tmp, "", 1u)) {
            yon_rt_wire_buf_free(&tmp);
            return -1;
        }
        r->cur += n;
        *out = yon_ds_string((const char *)tmp.p);   /* rebuilt in this process */
        yon_rt_wire_buf_free(&tmp);
        return 0;
    }
    case YON_WIRE_KIND_PLACE: {
        yon_section_t sec;
        if (wire_dec_section(r, t, &sec) != 0) return -1;
        *out = (double)(int64_t)(uint64_t)sec;
        return 0;
    }
    case YON_WIRE_KIND_LIST: {
        uint32_t n;
        if (wire_take(r, &n, 4u)) return -1;
        /* the elements first to last, then consed last to first */
        yon_wire_buf_t xs = { 0 };
        for (uint32_t i = 0; i < n; i++) {
            double x;
            if (wire_dec(r, t->kids[0], &x) != 0 || wbuf_put(&xs, &x, 8u) != 0) {
                yon_rt_wire_buf_free(&xs);
                return -1;
            }
        }
        double l = YON_NIL_VALUE;
        for (uint32_t i = n; i > 0; i--) {
            double x;
            memcpy(&x, xs.p + (size_t)(i - 1) * 8u, 8u);
            l = yon_rt_cons_section(x, l);
        }
        yon_rt_wire_buf_free(&xs);
        *out = l;
        return 0;
    }
    case YON_WIRE_KIND_MAP: case YON_WIRE_KIND_SET:
    case YON_WIRE_KIND_XMAP: case YON_WIRE_KIND_XSET: {
        uint32_t n;
        if (wire_take(r, &n, 4u)) return -1;
        int leech = t->kind == YON_WIRE_KIND_XMAP || t->kind == YON_WIRE_KIND_XSET;
        int map = t->kind == YON_WIRE_KIND_MAP || t->kind == YON_WIRE_KIND_XMAP;
        double c = leech ? yon_rt_xrelmap_empty() : yon_rt_map_empty();
        for (uint32_t i = 0; i < n; i++) {
            double k, v = 1.0;
            if (wire_dec(r, t->kids[0], &k) != 0) return -1;
            if (map && wire_dec(r, t->kids[1], &v) != 0) return -1;
            c = leech ? yon_rt_xrelmap_set(c, k, v) : yon_rt_map_put(c, k, v);
        }
        *out = c;
        return 0;
    }
    default:
        return -1;
    }
}

int yon_rt_wire_decode(const void *msg, size_t len, uint32_t heap_id,
                       uint64_t expected_root, double *out) {
    ensure_init();
    ds_ensure_init();
    wire_rd_t r = { (const uint8_t *)msg, len, 0, heap_id };
    const yon_wire_type_t *t = wire_type(expected_root);
    if (!t) return -1;
    if (t->kind == YON_WIRE_KIND_PLACE) return wire_dec(&r, expected_root, out);
    uint64_t fr;
    uint32_t blen;
    if (wire_take(&r, &fr, 8u) || wire_take(&r, &blen, 4u)) return -1;
    if (fr != expected_root) {
        fprintf(stderr,
                "error: wire: a frame of type root %016llx arrived where %016llx "
                "was awaited; the two Spaces declare different types\n",
                (unsigned long long)fr, (unsigned long long)expected_root);
        return -1;
    }
    if (YON_WIRE_HDR_BYTES + (size_t)blen != len) return -1;
    if (wire_dec(&r, expected_root, out) != 0) return -1;
    return r.cur == len ? 0 : -1;
}

/* ============================================================================
 * HSH module + extensions (extended Math, collections, Decidable, exact Co_0).
 * Included in the same translation unit: shares the runtime statics and
 * definitions. Integrated in the canonical tree (it was concatenated at build
 * time). No manual concatenation: the Makefile compiles yon_rt.c.
 * ============================================================================ */
#include "yon_rt_hsh.c"

/* ============================================================== */
/* The current Space                                               */
/* ============================================================== */
/* Every value is made in the heaps of the Space whose code runs: its FNV
 * heap (sections, Text, lists, HashMap / HashSet) and its Leech store
 * (XRelMap / XRelSet nodes). A call into a function of another Space of the
 * same binary enters that Space for the call and leaves it after; what it is
 * given and what it gives back cross by copy, through the codec of the wire
 * (yon_rt_cross_value), so no handle of one Space is ever read in another. */
static uint32_t g_cur_space = 0;

int32_t yon_rt_space_current(void) { return (int32_t)g_cur_space; }

double yon_rt_space_enter(double id_d) {
    ensure_init();
    uint32_t id = (uint32_t)id_d;
    uint32_t prev = g_cur_space;
    if (id >= g_n_spaces) {
        yon_rt_refuse_with(YON_REFUSAL_SpaceUnknown, id, 0, 0);
    }
    if (!g_spaces[id].ds) g_spaces[id].ds = yon_xheap_create();
    if (!g_spaces[id].ds) {
        yon_rt_refuse_with(YON_REFUSAL_SpaceHasNoHeap, id, 0, 0);
    }
    g_cur_space = id;
    g_yon_heap = g_spaces[id].ds;
    g_ds_heap = g_yon_heap;
    yon_leech_select(id);
    return (double)prev;
}

/* A call into Space `target`: entered for the call; the Space it left is the
 * answer. yon_rt_space_return leaves it again; when `region` is set (a
 * stateless Space) and no other call into it is running, its region ends:
 * both its heaps are emptied (whatever the call returned was copied out). */
static void space_tick(const char *what, uint32_t id) {
    char ev[300];
    snprintf(ev, sizeof ev, "%s:%s", what, id < g_n_spaces ? g_spaces[id].name : "?");
    yon_rt__heap_tick(ev);
}

double yon_rt_space_call(double target) {
    uint32_t id = (uint32_t)target;
    space_tick("call", id);
    double prev = yon_rt_space_enter(target);
    g_spaces[id].active++;
    return prev;
}
double yon_rt_space_return(double target, double prev, double region) {
    uint32_t id = (uint32_t)target;
    yon_rt_space_enter(prev);
    space_tick("return", id);
    if (id < g_n_spaces && g_spaces[id].active > 0) g_spaces[id].active--;
    if (region != 0.0 && id < g_n_spaces && g_spaces[id].active == 0)
        space_release(id, "region");
    return prev;
}

/* The value v of type root, made in the current Space's heaps, rebuilt in
 * Space `to`'s heaps; the current Space stays what it was. */
double yon_rt_cross_value(double v, double root_hi, double root_lo, double to) {
    uint64_t root = yon_root_of_halves(root_hi, root_lo);
    yon_wire_buf_t msg = { 0 };
    if (yon_rt_wire_encode(&msg, root, v) != 0) {
        yon_rt_refuse_with(YON_REFUSAL_ValueNotCopied, (int64_t)root, 0, 0);
    }
    double here = yon_rt_space_enter(to);
    double out;
    int rc = yon_rt_wire_decode(msg.p, msg.len, (uint32_t)to, root, &out);
    yon_rt_space_enter(here);
    yon_rt_wire_buf_free(&msg);
    if (rc != 0) {
        yon_rt_refuse_with(YON_REFUSAL_ValueNotRebuilt, (int64_t)root, 0, 0);
    }
    return out;
}

/* The face of the operating system (SystemOs) and the words of a region. */
#include "yon_sys.c"

/* The regions of the heaps of the Space running now (SystemOs). */
int64_t yon_rt_sys_fnv_heap_region(void) {
    ensure_init();
    return g_spaces[g_cur_space].fnv_region;
}

int64_t yon_rt_sys_leech_heap_region(void) {
    ensure_init();
    return g_spaces[g_cur_space].leech_region;
}

static int yon_heaps_shared(void) { return g_backend == YON_BACKEND_L2_SHM; }

static void yon_heap_part_name(char *out, size_t outsz, uint32_t id, int k,
                               char what, int64_t n) {
    /* "/y<world><F|L><what><n>_<Space>" */
    snprintf(out, outsz, "/y%s%c%c%llx_%s", yon_rt_world_tag(), k ? 'L' : 'F',
             what, (unsigned long long)n, g_spaces[id].name);
}

/* Part n of heap k (0 the FnvHeap, 1 the LeechHeap) of the Space running
 * now, of `words` words: made by the first process of the Space that asks,
 * mapped in this one on its first ask; every later ask answers the same
 * region. Under shared heaps the parts are shared by name with the replicas
 * of the Space, else they belong to this process. */
static int64_t yon_heap_part(int k, int64_t n, int64_t words) {
    ensure_init();
    uint32_t id = g_cur_space;
    if (n < 0 || n >= YON_HEAP_PARTS)
        yon_rt_refuse_with(YON_REFUSAL_HeapPartUnknown, n, YON_HEAP_PARTS, 0);
    if (!g_spaces[id].heap_parts[k]) {
        g_spaces[id].heap_parts[k] = calloc(YON_HEAP_PARTS, sizeof(int64_t));
        if (!g_spaces[id].heap_parts[k])
            yon_rt_refuse_with(YON_REFUSAL_KernelDidNotMap, errno, 0, 0);
    }
    int64_t *slot = &g_spaces[id].heap_parts[k][n];
    if (!*slot) {
        if (yon_heaps_shared()) {
            char name[64];
            yon_heap_part_name(name, sizeof(name), id, k, 's', n);
            *slot = yon_sys_shared_named(name, words);
        } else {
            *slot = yon_rt_sys_map(words);
        }
    }
    return *slot;
}

int64_t yon_rt_sys_fnv_heap_part(int64_t n, int64_t words) {
    return yon_heap_part(0, n, words);
}

int64_t yon_rt_sys_leech_heap_part(int64_t n, int64_t words) {
    return yon_heap_part(1, n, words);
}

/* Piece c of the gestation area of heap k of the Space running now: it
 * belongs to this process, never shared, made on the first ask. */
static int64_t yon_heap_scratch(int k, int64_t c) {
    ensure_init();
    uint32_t id = g_cur_space;
    if (c < 0 || c >= YON_SCRATCH_PIECES)
        yon_rt_refuse_with(YON_REFUSAL_GestationExhausted,
                           YON_SCRATCH_WORDS * YON_SCRATCH_PIECES, 0, 0);
    if (!g_spaces[id].heap_scratch[k]) {
        g_spaces[id].heap_scratch[k] = calloc(YON_SCRATCH_PIECES, sizeof(int64_t));
        if (!g_spaces[id].heap_scratch[k])
            yon_rt_refuse_with(YON_REFUSAL_KernelDidNotMap, errno, 0, 0);
    }
    int64_t *slot = &g_spaces[id].heap_scratch[k][c];
    if (!*slot) *slot = yon_rt_sys_map(YON_SCRATCH_WORDS);
    return *slot;
}

int64_t yon_rt_sys_fnv_heap_scratch(int64_t c) { return yon_heap_scratch(0, c); }
int64_t yon_rt_sys_leech_heap_scratch(int64_t c) { return yon_heap_scratch(1, c); }
