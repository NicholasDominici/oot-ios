// Native Save States ("Suspend Points") core engine for nxnative / oot-ios.
// Supports both instant same-session resume and true cross-session (cold-boot) persistence
// via atomic slot_NN/state.bin files:
//   - Stop-the-world guest pausing + audio / audren / GPU quiesce
//   - Host bigstack frame capture & relocated restore (fixes __stack_chk_fail on dm_bigstack)
//   - LZ4-compressed resident-page guest memory snapshots (restored in-place with
//     dm_guest_write_prepare so zero-copy Metal pools & dirty-tracked textures stay coherent)
//   - Mach-O LC_UUID verification + host ASLR slide pointer relocation on cold boot
//   - Horizon threads, kernel events, SystemEvent bindings, monotonic clock, VI vsync
//   - NVN/Metal host registries (pools, texture/sampler tables, dpools, prog keys) + VRAM blit
//   - APFS-cloned save data + mount table & open FileHandle fd restoration
#include "dm.h"
#include "hle_savestate.h"
#include <compression.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <mach-o/loader.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

extern uintptr_t __stack_chk_guard;

// Weak defaults for host-only unit tests (strong implementations live in nvn_savestate.m, hle_bigstack.c, hle_audio.c, hle_audren.c, hle_sdk16.c, hle_fs.c, crash.c)
__attribute__((weak)) void dm_nvn_ss_drain(void) {}
__attribute__((weak)) dm_ss_gpu_t *dm_nvn_ss_capture(uint32_t *tex_count_out, uint64_t *raw_bytes_out, uint64_t *comp_bytes_out) {
    if (tex_count_out) *tex_count_out = 0;
    if (raw_bytes_out) *raw_bytes_out = 0;
    if (comp_bytes_out) *comp_bytes_out = 0;
    return NULL;
}
__attribute__((weak)) int dm_nvn_ss_restore(const dm_ss_gpu_t *gpu, int is_cold_boot, uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta) {
    (void)gpu; (void)is_cold_boot; (void)saved_img_lo; (void)saved_img_hi; (void)img_delta; return 1;
}
__attribute__((weak)) int dm_nvn_ss_serialize(const dm_ss_gpu_t *gpu, uint8_t **out_buf, size_t *out_len) {
    (void)gpu; if (out_buf) *out_buf = NULL; if (out_len) *out_len = 0; return 1;
}
__attribute__((weak)) dm_ss_gpu_t *dm_nvn_ss_deserialize(const uint8_t *buf, size_t len) { (void)buf; (void)len; return NULL; }
__attribute__((weak)) void dm_nvn_ss_free(dm_ss_gpu_t *gpu) { (void)gpu; }
__attribute__((weak)) int dm_nvn_ss_capture_thumb(const char *path_jpg) { (void)path_jpg; return 0; }
#ifndef DM_HAVE_BIGSTACK
__attribute__((weak)) uintptr_t dm_bigstack_current_top(void) { return 0; }
__attribute__((weak)) uintptr_t dm_bigstack_ensure(void) { return 0; }
#endif
__attribute__((weak)) void dm_guest_write_prepare(void *addr, size_t len) { (void)addr; (void)len; }
__attribute__((weak)) int dm_fs_ss_save_state(uint8_t **buf_out, size_t *len_out) { if (buf_out) *buf_out = NULL; if (len_out) *len_out = 0; return 1; }
__attribute__((weak)) int dm_fs_ss_restore_mounts(const uint8_t *buf, size_t len) { (void)buf; (void)len; return 1; }
__attribute__((weak)) int dm_fs_ss_restore_fds(const uint8_t *buf, size_t len) { (void)buf; (void)len; return 1; }
__attribute__((weak)) void dm_audio_ss_pause(int on) { (void)on; }
__attribute__((weak)) int dm_audio_ss_save(uint8_t **buf_out, size_t *len_out) { if (buf_out) *buf_out = NULL; if (len_out) *len_out = 0; return 1; }
__attribute__((weak)) int dm_audio_ss_restore(const uint8_t *buf, size_t len) { (void)buf; (void)len; return 1; }
__attribute__((weak)) void dm_audren_ss_pause(int on) { (void)on; }
__attribute__((weak)) void dm_audren_ss_save(uint64_t *h0, uint64_t *h1, int *open_out) { if (h0) *h0 = 0; if (h1) *h1 = 0; if (open_out) *open_out = 0; }
__attribute__((weak)) void dm_audren_ss_restore(uint64_t h0, uint64_t h1, int was_open) { (void)h0; (void)h1; (void)was_open; }
__attribute__((weak)) uint64_t dm_vi_ss_get_vsync(void) { return 0; }
__attribute__((weak)) void dm_vi_ss_set_vsync(uint64_t ev) { (void)ev; }
__attribute__((weak)) uintptr_t dm_svc_main_stack_base(void) { return 0; }
__attribute__((weak)) uintptr_t dm_tls_arena_base(void) { return 0; }
__attribute__((weak)) int dm_guest_in_files(void) { return 0; }
__attribute__((weak)) void dm_svc_ss_mark_file_data(uintptr_t lo, size_t sz, char *vec, size_t pg) {
    (void)lo; (void)sz; (void)vec; (void)pg;
}
__attribute__((weak)) void dm_svc_ss_file_nocache(int on) { (void)on; }
__attribute__((weak)) int dm_svc_ss_pread_file_page(uintptr_t addr, void *dst, size_t pg) {
    (void)addr; (void)dst; (void)pg; return 0;
}
__attribute__((weak)) int dm_svc_ss_pwrite_file_page(uintptr_t addr, const void *src, size_t pg) {
    (void)addr; (void)src; (void)pg; return 0;
}
static double ss_phys_footprint_mb(void) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &cnt) == KERN_SUCCESS) {
        return (double)vm.phys_footprint / (1024.0 * 1024.0);
    }
    return -1.0;
}
extern void dm_tls_ss_adopt_current(uintptr_t tls_addr, uintptr_t tlr_addr);
__attribute__((weak)) void loader_reapply_host_relocs(void) {}
__attribute__((weak)) size_t loader_enum_host_ptrs(uintptr_t *out, size_t cap) { (void)out; (void)cap; return 0; }
__attribute__((weak)) size_t dm_nvn_enum_host_ptrs(uintptr_t *out, size_t cap) { (void)out; (void)cap; return 0; }
__attribute__((weak)) size_t dm_audren_enum_host_ptrs(uintptr_t *out, size_t cap) { (void)out; (void)cap; return 0; }
__attribute__((weak)) extern void dm_thread_enter(uint64_t entry, uint64_t arg, uint64_t sp);

// Exact known host-pointer hash set for zero-false-positive ASLR relocation across guest RAM.
// Scanning 2+ GB of guest heap/alias with a wide [img_lo, img_hi) range corrupts binary data
// (e.g., Zstd FSE ZSTD_seqSymbol words with baseValue=1, nbBits=4..8 -> 0x00000001_05xxxxxx).
typedef struct {
    uint64_t *slots;
    size_t mask;
    size_t count;
    uint64_t min_v;
    uint64_t max_v;
} ss_ptr_set_t;

static inline uint64_t ss_ptr_hash(uint64_t v) {
    v ^= v >> 33;
    v *= UINT64_C(0xff51afd7ed558ccd);
    v ^= v >> 33;
    return v;
}

static void ss_ptr_set_add(ss_ptr_set_t *s, uint64_t v) {
    if (!v || !s->slots) return;
    size_t idx = (size_t)ss_ptr_hash(v) & s->mask;
    for (;;) {
        uint64_t cur = s->slots[idx];
        if (cur == v) return;
        if (cur == 0) {
            s->slots[idx] = v;
            s->count++;
            if (v < s->min_v) s->min_v = v;
            if (v > s->max_v) s->max_v = v;
            return;
        }
        idx = (idx + 1) & s->mask;
    }
}

static inline int ss_ptr_set_has(const ss_ptr_set_t *s, uint64_t v) {
    size_t idx = (size_t)ss_ptr_hash(v) & s->mask;
    for (;;) {
        uint64_t cur = s->slots[idx];
        if (cur == v) return 1;
        if (cur == 0) return 0;
        idx = (idx + 1) & s->mask;
    }
}

static void ss_get_host_text_range(uintptr_t *text_lo, uintptr_t *text_hi) {
    unsigned long sz = 0;
    const uint8_t *sec = getsectiondata(&_mh_execute_header, "__TEXT", "__text", &sz);
    if (sec && sz) {
        if (text_lo) *text_lo = (uintptr_t)sec;
        if (text_hi) *text_hi = (uintptr_t)sec + (uintptr_t)sz;
    } else {
        if (text_lo) *text_lo = 0;
        if (text_hi) *text_hi = 0;
    }
}

static void ss_get_host_data_range(uintptr_t *data_lo, uintptr_t *data_hi) {
    uintptr_t lo = UINTPTR_MAX, hi = 0;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (mh && mh->magic == MH_MAGIC_64) {
        const uint8_t *p = (const uint8_t *)(mh + 1);
        for (uint32_t i = 0; i < mh->ncmds; i++) {
            const struct load_command *lc = (const struct load_command *)p;
            if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                const struct segment_command_64 *sc = (const struct segment_command_64 *)lc;
                if (sc->vmsize && (!strcmp(sc->segname, "__DATA_CONST") || !strcmp(sc->segname, "__DATA"))) {
                    uintptr_t slo = (uintptr_t)((intptr_t)sc->vmaddr + slide);
                    uintptr_t shi = slo + (uintptr_t)sc->vmsize;
                    if (slo < lo) lo = slo;
                    if (shi > hi) hi = shi;
                }
            }
            p += lc->cmdsize;
        }
    }
    if (lo == UINTPTR_MAX) lo = 0;
    if (data_lo) *data_lo = lo;
    if (data_hi) *data_hi = hi;
}

static void ss_ptr_set_build(ss_ptr_set_t *s, int64_t img_delta) {
    memset(s, 0, sizeof *s);
    s->min_v = UINT64_MAX;
    if (!img_delta) return;
    const size_t cap = 32768;
    s->slots = calloc(cap, sizeof(uint64_t));
    if (!s->slots) return;
    s->mask = cap - 1;

    uintptr_t *tmp = malloc(8192 * sizeof(uintptr_t));
    if (tmp) {
        size_t n = loader_enum_host_ptrs(tmp, 8192);
        for (size_t i = 0; i < n; i++) ss_ptr_set_add(s, (uint64_t)((int64_t)tmp[i] - img_delta));
        n = dm_nvn_enum_host_ptrs(tmp, 8192);
        for (size_t i = 0; i < n; i++) ss_ptr_set_add(s, (uint64_t)((int64_t)tmp[i] - img_delta));
        n = dm_audren_enum_host_ptrs(tmp, 8192);
        for (size_t i = 0; i < n; i++) ss_ptr_set_add(s, (uint64_t)((int64_t)tmp[i] - img_delta));
        free(tmp);
    }
    // Include every __DATA,swhle and __DATA,swforce function pointer (covers eglGetProcAddress, GL, HLE)
    unsigned long secsz = 0;
    typedef struct { const char *name; void *fn; } ss_hle_ent_t;
    const ss_hle_ent_t *he = (const ss_hle_ent_t *)getsectiondata(&_mh_execute_header, "__DATA", "swhle", &secsz);
    if (he) {
        size_t n = secsz / sizeof(*he);
        for (size_t i = 0; i < n; i++) {
            if (he[i].fn) ss_ptr_set_add(s, (uint64_t)((int64_t)(uintptr_t)he[i].fn - img_delta));
        }
    }
    typedef struct { const char *name; void *fn; const char *why; } ss_force_ent_t;
    const ss_force_ent_t *fe = (const ss_force_ent_t *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &secsz);
    if (fe) {
        size_t n = secsz / sizeof(*fe);
        for (size_t i = 0; i < n; i++) {
            if (fe[i].fn) ss_ptr_set_add(s, (uint64_t)((int64_t)(uintptr_t)fe[i].fn - img_delta));
        }
    }
    // Include dm_thread_enter return addresses (entry.S adr x30, 1f sits at the base of every spawned thread stack)
    if (dm_thread_enter) {
        uintptr_t base = (uintptr_t)dm_thread_enter;
        for (uintptr_t off = 0; off <= 0x24; off += 4) {
            ss_ptr_set_add(s, (uint64_t)((int64_t)(base + off) - img_delta));
        }
    }
    if (!s->count) { free(s->slots); memset(s, 0, sizeof *s); }
}

static void ss_ptr_set_free(ss_ptr_set_t *s) {
    free(s->slots);
    memset(s, 0, sizeof *s);
}

// ---- Mach-O Executable UUID & Host Image Range (for ASLR slide relocation) ----
static void ss_get_exe_info(uint8_t uuid[16], uintptr_t *img_lo, uintptr_t *img_hi) {
    memset(uuid, 0, 16);
    uintptr_t lo = UINTPTR_MAX, hi = 0;
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    if (mh && mh->magic == MH_MAGIC_64) {
        const uint8_t *p = (const uint8_t *)(mh + 1);
        for (uint32_t i = 0; i < mh->ncmds; i++) {
            const struct load_command *lc = (const struct load_command *)p;
            if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
                memcpy(uuid, ((const struct uuid_command *)lc)->uuid, 16);
            } else if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
                const struct segment_command_64 *sc = (const struct segment_command_64 *)lc;
                if (sc->vmsize && (!strcmp(sc->segname, "__TEXT") || !strcmp(sc->segname, "__DATA_CONST") || !strcmp(sc->segname, "__DATA"))) {
                    uintptr_t slo = (uintptr_t)((intptr_t)sc->vmaddr + slide);
                    uintptr_t shi = slo + (uintptr_t)sc->vmsize;
                    if (slo < lo) lo = slo;
                    if (shi > hi) hi = shi;
                }
            }
            p += lc->cmdsize;
        }
    }
    if (lo == UINTPTR_MAX) lo = 0;
    if (img_lo) *img_lo = lo;
    if (img_hi) *img_hi = hi;
}

// ---- LZ4 Compressed Guest Memory Snapshot ----
#define SS_CHUNK_PAGES 256u   // 256 * 16 KiB = 4 MiB uncompressed per LZ4 block
#define SS_DISK_MAGIC 0x53534D44u   // "DMSS"
#define SS_DISK_VERSION 3u
#define SS_MAX_MOD 64u

typedef struct {
    uintptr_t base;
    size_t size;
    uint32_t kind;
    size_t npages;
    uint64_t *nonzero_bits;   // 1 bit per host page: 1 = stored in chunks, 0 = zero at snapshot time
    size_t nonzero_count;
} ss_span_rec_t;

typedef struct {
    uint32_t span_idx;
    uint32_t page_count;
    uint32_t *page_indices;   // which host pages inside span_idx this chunk holds
    uint8_t *lz4_data;
    size_t lz4_size;
    size_t raw_size;
} ss_chunk_t;

typedef struct {
    size_t page_size;
    int n_spans;
    ss_span_rec_t *spans;
    int n_chunks;
    int cap_chunks;
    ss_chunk_t *chunks;
    char chunks_file[1280];
    uint64_t chunks_file_off;
    int chunks_file_is_tmp;
    uint64_t total_raw;
    uint64_t total_comp;
} ss_mem_snap_t;

typedef struct {
    char name[16];
    uint64_t base;
    uint64_t size;
} ss_mod_rec_t;

typedef struct {
    int occupied;
    int live_in_ram;
    int has_disk_state;
    int loaded_from_disk;
    uint64_t saved_session_id;
    dm_ss_slot_info_t info;
    uint8_t exe_uuid[16];
    uint64_t saved_as_base;
    uint64_t saved_as_size;
    uint64_t saved_main_stack_base;
    uint64_t saved_tls_arena_base;
    uint64_t saved_img_lo;
    uint64_t saved_img_hi;
    uint64_t saved_stack_guard;
    uint32_t n_mods;
    ss_mod_rec_t mods[SS_MAX_MOD];
    uint64_t saved_guest_ns;
    uint64_t saved_frame;
    dm_cpu_ctx_t caller_ctx;
    uint64_t caller_bs_top;
    uint8_t *caller_host_stack;
    size_t caller_host_stack_len;
    dm_ss_svc_state_t svc;
    dm_ss_world_t world;
    ss_mem_snap_t mem;
    dm_ss_gpu_t *gpu;
    uint8_t *fs_state;
    size_t fs_state_len;
    uint8_t *audio_state;
    size_t audio_state_len;
    uint64_t audren_h0;
    uint64_t audren_h1;
    int audren_open;
    uint64_t vi_vsync_ev;
} ss_slot_t;

static pthread_mutex_t g_ss_mu = PTHREAD_MUTEX_INITIALIZER;
static ss_slot_t g_slots[DM_SS_MAX_SLOTS + 1];
static char g_ss_dir[1024];
static char g_ss_title_id[64];
static char g_ss_game_title[128];
static uint64_t g_ss_session_id;
static int g_ss_inited;
static int g_ss_last_slot = 1;

// Pending async UI request processed cleanly at the next nvnQueuePresentTexture safepoint
static _Atomic int g_ss_req_kind;   // 0=none, 1=save, 2=load
static int g_ss_req_slot;
static dm_ss_cb_t g_ss_req_cb;
static void *g_ss_req_user;
static dm_ss_notify_fn g_ss_notify;

// Dedicated 256 KiB host scratch stack used during Load State so restoring guest stacks
// and host bigstack never clobbers the C stack frame executing the restore.
#define SS_SCRATCH_STACK_SIZE (256 * 1024)
static uint8_t *g_ss_scratch_stack;

static int page_is_zero(const uint8_t *p, size_t n) {
    const uint64_t *w = (const uint64_t *)p;
    size_t nw = n / sizeof(uint64_t);
    uint64_t acc = 0;
    for (size_t i = 0; i < nw; i++) acc |= w[i];
    return acc == 0;
}

static void ss_mem_free(ss_mem_snap_t *m) {
    if (!m) return;
    for (int i = 0; i < m->n_spans; i++) free(m->spans[i].nonzero_bits);
    free(m->spans);
    for (int i = 0; i < m->n_chunks; i++) {
        if (m->chunks) {
            free(m->chunks[i].page_indices);
            free(m->chunks[i].lz4_data);
        }
    }
    free(m->chunks);
    if (m->chunks_file_is_tmp && m->chunks_file[0]) unlink(m->chunks_file);
    memset(m, 0, sizeof *m);
}

static int ss_mem_stream_chunk(ss_mem_snap_t *m, FILE *cf, uint8_t *comp_buf, size_t comp_cap,
                               uint32_t span_idx, const uint32_t *pidx, uint32_t cnt,
                               const uint8_t *raw, size_t raw_sz) {
    size_t csz = compression_encode_buffer(comp_buf, comp_cap, raw, raw_sz, NULL, COMPRESSION_LZ4);
    const uint8_t *src = comp_buf;
    if (csz == 0 || csz >= raw_sz) {
        src = raw;
        csz = raw_sz;
    }
    uint64_t chh[4] = { span_idx, cnt, csz, raw_sz };
    if (fwrite(chh, 1, sizeof chh, cf) != sizeof chh) return 0;
    if (cnt && fwrite(pidx, 1, (size_t)cnt * sizeof(uint32_t), cf) != (size_t)cnt * sizeof(uint32_t)) return 0;
    if (csz && fwrite(src, 1, csz, cf) != csz) return 0;
    m->n_chunks++;
    m->total_raw += raw_sz;
    m->total_comp += csz;
    return 1;
}

static int ss_mem_push_chunk(ss_mem_snap_t *m, uint32_t span_idx, const uint32_t *pidx, uint32_t cnt, const uint8_t *raw, size_t raw_sz) {
    if (m->n_chunks == m->cap_chunks) {
        int nc = m->cap_chunks ? m->cap_chunks * 2 : 64;
        ss_chunk_t *p = realloc(m->chunks, (size_t)nc * sizeof *p);
        if (!p) return 0;
        m->chunks = p;
        m->cap_chunks = nc;
    }
    size_t dst_cap = raw_sz + (raw_sz / 16) + 4096;
    uint8_t *comp = malloc(dst_cap);
    if (!comp) return 0;
    size_t csz = compression_encode_buffer(comp, dst_cap, raw, raw_sz, NULL, COMPRESSION_LZ4);
    if (csz == 0 || csz >= raw_sz) {
        memcpy(comp, raw, raw_sz);
        csz = raw_sz;
    }
    uint8_t *shrunk = realloc(comp, csz ? csz : 1);
    if (shrunk) comp = shrunk;

    uint32_t *idx_copy = malloc((size_t)cnt * sizeof(uint32_t));
    if (!idx_copy) { free(comp); return 0; }
    memcpy(idx_copy, pidx, (size_t)cnt * sizeof(uint32_t));

    m->chunks[m->n_chunks++] = (ss_chunk_t){
        .span_idx = span_idx,
        .page_count = cnt,
        .page_indices = idx_copy,
        .lz4_data = comp,
        .lz4_size = csz,
        .raw_size = raw_sz,
    };
    m->total_raw += raw_sz;
    m->total_comp += csz;
    return 1;
}

static int ss_mem_capture(ss_mem_snap_t *out, const char *stream_chunks_path) {
    memset(out, 0, sizeof *out);
    size_t pg = (size_t)getpagesize();
    out->page_size = pg;

    enum { SS_MAX_SPANS = 32768 };
    dm_ss_mem_span_t *raw_spans = malloc(SS_MAX_SPANS * sizeof(*raw_spans));
    if (!raw_spans) return 0;
    int n_raw = dm_svc_ss_enum_spans(raw_spans, SS_MAX_SPANS);
    if (n_raw <= 0) { free(raw_spans); return 1; }

    out->spans = calloc((size_t)n_raw, sizeof(ss_span_rec_t));
    if (!out->spans) { free(raw_spans); return 0; }
    out->n_spans = n_raw;

    FILE *cf = NULL;
    uint8_t *comp_buf = NULL;
    size_t comp_cap = SS_CHUNK_PAGES * pg + (SS_CHUNK_PAGES * pg) / 16 + 4096;
    if (stream_chunks_path && *stream_chunks_path) {
        cf = fopen(stream_chunks_path, "wb");
        if (cf) {
            fcntl(fileno(cf), F_NOCACHE, 1);
            setvbuf(cf, NULL, _IOFBF, 262144);
            comp_buf = malloc(comp_cap);
            if (!comp_buf) { fclose(cf); unlink(stream_chunks_path); cf = NULL; }
            else {
                strlcpy(out->chunks_file, stream_chunks_path, sizeof out->chunks_file);
                out->chunks_file_off = 0;
                out->chunks_file_is_tmp = 1;
            }
        }
    }

    uint8_t *staging = malloc(SS_CHUNK_PAGES * pg);
    uint8_t *pg_tmp = malloc(pg);
    uint32_t *pidx = malloc(SS_CHUNK_PAGES * sizeof(uint32_t));
    if (!staging || !pg_tmp || !pidx) {
        if (cf) fclose(cf);
        free(raw_spans); free(comp_buf); free(staging); free(pg_tmp); free(pidx); ss_mem_free(out); return 0;
    }

    int in_files = dm_guest_in_files();
    if (in_files) dm_svc_ss_file_nocache(1);
    for (int s = 0; s < n_raw; s++) {
        uintptr_t lo = raw_spans[s].base & ~(pg - 1);
        uintptr_t hi = (raw_spans[s].base + raw_spans[s].size + pg - 1) & ~(pg - 1);
        size_t sz = hi > lo ? (size_t)(hi - lo) : 0;
        size_t np = sz / pg;
        ss_span_rec_t *sr = &out->spans[s];
        sr->base = lo;
        sr->size = sz;
        sr->kind = raw_spans[s].kind;
        sr->npages = np;
        if (!np) continue;
        sr->nonzero_bits = calloc((np + 63) / 64, sizeof(uint64_t));
        // On Darwin (iOS/macOS), XNU's VM compressor moves cold dirty anonymous pages out of
        // physical RAM with MINCORE_PAGED_OUT (0x20) set and MINCORE_INCORE (0x1) CLEARED.
        // Module .data spans (kind == 1) always read directly.
        // For DM_GUEST_FILE spans (kind == 2, 3, 4), we STILL run mincore() to avoid faulting
        // untouched pool_anon zero pages or APFS holes, then mark allocated APFS blocks with
        // bit 0x80 via SEEK_DATA/SEEK_HOLE and read non-resident file pages via F_NOCACHE pread()
        // so zero extra MAP_SHARED PTEs are faulted into physical RAM / Jetsam footprint!
        const unsigned char kLiveMask = MINCORE_INCORE | MINCORE_PAGED_OUT | MINCORE_MODIFIED | MINCORE_MODIFIED_OTHER | MINCORE_COPIED;
        int skip_mc = (sr->kind == 1);
        char *vec = !skip_mc ? malloc(np) : NULL;
        if (!sr->nonzero_bits || (!skip_mc && !vec)) {
            free(vec); if (in_files) dm_svc_ss_file_nocache(0); if (cf) fclose(cf);
            free(raw_spans); free(comp_buf); free(staging); free(pg_tmp); free(pidx); ss_mem_free(out); return 0;
        }
        int have_mc = vec && (mincore((void *)lo, sz, vec) == 0);
        int is_gf_span = in_files && (sr->kind == 2 || sr->kind == 3 || sr->kind == 4);
        if (have_mc && is_gf_span) {
            for (size_t p = 0; p < np; p++) vec[p] &= (char)0x7F;
            dm_svc_ss_mark_file_data(lo, sz, vec, pg);
        }

        uint32_t chunk_cnt = 0;
        size_t pread_cnt = 0;
        for (size_t p = 0; p < np; p++) {
            const uint8_t *addr = (const uint8_t *)(lo + p * pg);
            int was_paged_out = 0;
            if (have_mc) {
                unsigned char fl = (unsigned char)vec[p];
                int live_ram = (fl & kLiveMask) != 0;
                int file_data = (fl & 0x80) != 0;
                if (!live_ram && !file_data) continue;   // untouched zero page or sparse APFS hole
                if (!live_ram && file_data) {
                    if (dm_svc_ss_pread_file_page(lo + p * pg, pg_tmp, pg)) {
                        addr = pg_tmp;
                        pread_cnt++;
                    }
                } else if ((fl & MINCORE_PAGED_OUT) && !(fl & MINCORE_INCORE)) {
                    was_paged_out = 1;
                }
            }
            int is_zero = page_is_zero(addr, pg);
            if (!is_zero) {
                sr->nonzero_bits[p >> 6] |= UINT64_C(1) << (p & 63);
                sr->nonzero_count++;
                memcpy(staging + (size_t)chunk_cnt * pg, addr, pg);
                pidx[chunk_cnt++] = (uint32_t)p;
            }
#ifdef MADV_PAGEOUT
            if (was_paged_out) madvise((void *)(lo + p * pg), pg, MADV_PAGEOUT);
#endif
            if (is_zero) continue;
            if (chunk_cnt == SS_CHUNK_PAGES) {
                int pushed = cf
                    ? ss_mem_stream_chunk(out, cf, comp_buf, comp_cap, (uint32_t)s, pidx, chunk_cnt, staging, (size_t)chunk_cnt * pg)
                    : ss_mem_push_chunk(out, (uint32_t)s, pidx, chunk_cnt, staging, (size_t)chunk_cnt * pg);
                if (!pushed) {
                    free(vec); if (in_files) dm_svc_ss_file_nocache(0); if (cf) fclose(cf);
                    free(raw_spans); free(comp_buf); free(staging); free(pg_tmp); free(pidx); ss_mem_free(out); return 0;
                }
                chunk_cnt = 0;
            }
        }
        if (chunk_cnt > 0) {
            int pushed = cf
                ? ss_mem_stream_chunk(out, cf, comp_buf, comp_cap, (uint32_t)s, pidx, chunk_cnt, staging, (size_t)chunk_cnt * pg)
                : ss_mem_push_chunk(out, (uint32_t)s, pidx, chunk_cnt, staging, (size_t)chunk_cnt * pg);
            if (!pushed) {
                free(vec); if (in_files) dm_svc_ss_file_nocache(0); if (cf) fclose(cf);
                free(raw_spans); free(comp_buf); free(staging); free(pg_tmp); free(pidx); ss_mem_free(out); return 0;
            }
        }
        if (sz >= (16u << 20)) {
            LOG("savestate: span[%d] kind=%u %.1f MB -> nz=%.1f MB (pread=%.1f MB) fp=%.0f MB",
                s, sr->kind, (double)sz / 1048576.0,
                (double)(sr->nonzero_count * pg) / 1048576.0,
                (double)(pread_cnt * pg) / 1048576.0, ss_phys_footprint_mb());
        }
        free(vec);
    }
    if (in_files) dm_svc_ss_file_nocache(0);

    int flush_ok = 1;
    if (cf) {
        if (fflush(cf) != 0) flush_ok = 0;
        if (fclose(cf) != 0) flush_ok = 0;
    }
    free(raw_spans);
    free(comp_buf);
    free(staging);
    free(pg_tmp);
    free(pidx);
    if (!flush_ok) { ss_mem_free(out); return 0; }
    return 1;
}

typedef struct {
    uintptr_t lo;
    uintptr_t hi;
} ss_stack_range_t;

static int ss_page_is_thread_stack(uintptr_t pa, size_t pg, uint32_t kind,
                                   const ss_stack_range_t *stacks, int n_stacks) {
    if (kind == 6) return 1;
    uintptr_t pe = pa + pg;
    for (int i = 0; i < n_stacks; i++) {
        if (pe > stacks[i].lo && pa < stacks[i].hi) return 1;
    }
    return 0;
}

static size_t ss_reloc_page_exact(void *buf, size_t nbytes, const ss_ptr_set_t *pset, int64_t img_delta) {
    if (!img_delta || !pset || !pset->slots || !pset->count) return 0;
    uint64_t *w = (uint64_t *)buf;
    size_t nw = nbytes / sizeof(uint64_t);
    uint64_t smin = pset->min_v;
    uint64_t sspan = pset->max_v - pset->min_v;
    size_t hits = 0;
    for (size_t i = 0; i < nw; i++) {
        uint64_t v = w[i];
        if ((uint64_t)(v - smin) <= sspan && ss_ptr_set_has(pset, v)) {
            w[i] = v + (uint64_t)img_delta;
            hits++;
        }
    }
    return hits;
}

static size_t ss_reloc_page_stack(void *buf, size_t nbytes, const ss_ptr_set_t *pset,
                                  uint64_t text_lo, uint64_t text_hi,
                                  uint64_t data_lo, uint64_t data_hi,
                                  int64_t img_delta, uint64_t saved_guard, uint64_t cur_guard) {
    int do_set = (img_delta && pset && pset->slots && pset->count > 0);
    int do_text = (img_delta && text_hi > text_lo);
    int do_data = (img_delta && data_hi > data_lo);
    int do_guard = (saved_guard && saved_guard != cur_guard);
    if (!do_set && !do_text && !do_data && !do_guard) return 0;
    uint64_t *w = (uint64_t *)buf;
    size_t nw = nbytes / sizeof(uint64_t);
    uint64_t smin = do_set ? pset->min_v : 0;
    uint64_t sspan = do_set ? (pset->max_v - pset->min_v) : 0;
    size_t hits = 0;
    for (size_t i = 0; i < nw; i++) {
        uint64_t v = w[i];
        if (do_set && (uint64_t)(v - smin) <= sspan && ss_ptr_set_has(pset, v)) {
            w[i] = v + (uint64_t)img_delta;
            hits++;
        } else if (do_text && v >= text_lo && v < text_hi && (v & 3u) == 0) {
            w[i] = v + (uint64_t)img_delta;
            hits++;
        } else if (do_data && v >= data_lo && v < data_hi) {
            w[i] = v + (uint64_t)img_delta;
            hits++;
        } else if (do_guard && v == saved_guard) {
            w[i] = cur_guard;
            hits++;
        }
    }
    return hits;
}

static int ss_mem_restore(const ss_mem_snap_t *m, const dm_ss_world_t *world,
                          uint64_t saved_img_lo, uint64_t saved_img_hi, int64_t img_delta,
                          uint64_t saved_guard) {
    (void)saved_img_lo; (void)saved_img_hi;
    if (!m || !m->page_size) return 1;
    uint64_t cur_guard = (uint64_t)__stack_chk_guard;
    size_t pg = m->page_size;
    uint8_t *staging = malloc(SS_CHUNK_PAGES * pg);
    if (!staging) return 0;

    ss_ptr_set_t pset;
    ss_ptr_set_build(&pset, img_delta);
    uintptr_t cur_text_lo = 0, cur_text_hi = 0, cur_data_lo = 0, cur_data_hi = 0;
    ss_get_host_text_range(&cur_text_lo, &cur_text_hi);
    ss_get_host_data_range(&cur_data_lo, &cur_data_hi);
    uint64_t saved_text_lo = (img_delta && cur_text_lo) ? (uint64_t)((int64_t)cur_text_lo - img_delta) : 0;
    uint64_t saved_text_hi = (img_delta && cur_text_hi) ? (uint64_t)((int64_t)cur_text_hi - img_delta) : 0;
    uint64_t saved_data_lo = (img_delta && cur_data_lo) ? (uint64_t)((int64_t)cur_data_lo - img_delta) : 0;
    uint64_t saved_data_hi = (img_delta && cur_data_hi) ? (uint64_t)((int64_t)cur_data_hi - img_delta) : 0;

    // Collect live stack ranges [sp, stack_top] for every saved guest thread so threads
    // parked inside host HLE functions (e.g. dm_sk_poll on a g_heap/g_alias stack) get
    // full __TEXT,__text + __DATA + __stack_chk_guard relocation without scanning non-stack RAM.
    ss_stack_range_t *stacks = NULL;
    int n_stacks = 0;
    if (world && world->n_threads > 0 && (img_delta || (saved_guard && saved_guard != cur_guard))) {
        stacks = malloc((size_t)world->n_threads * sizeof(*stacks));
        if (stacks) {
            for (int i = 0; i < world->n_threads; i++) {
                const dm_ss_thr_snap_t *t = &world->threads[i];
                if (t->mode == DM_SS_THR_EXITED || t->mode == DM_SS_THR_UNSTARTED) continue;
                uintptr_t sp = (uintptr_t)t->ctx.sp;
                if (!sp) continue;
                uintptr_t hi = (uintptr_t)t->stack_top;
                if (hi <= sp || (hi - sp) > (4u << 20)) hi = sp + (64u << 10);
                // Include 4 KiB below sp in case of red-zone / signal-adjusted sp
                uintptr_t lo = (sp > 4096) ? (sp - 4096) : 0;
                stacks[n_stacks++] = (ss_stack_range_t){ lo, hi };
            }
        }
    }
    int need_reloc = (img_delta != 0) || (saved_guard && saved_guard != cur_guard);
    size_t exact_hits = 0, stack_hits = 0, stack_pages = 0;

    // 0. Unprotect any write-protected NVN dirty-tracking pages across all restored spans
    //    and mark them dirty so packaged textures re-upload cleanly without SIGSEGV faults.
    for (int s = 0; s < m->n_spans; s++) {
        const ss_span_rec_t *sr = &m->spans[s];
        if (sr->size) dm_guest_write_prepare((void *)sr->base, sr->size);
    }

    // 1. Zero out any currently-live non-zero pages that were zero at snapshot time (in-place!)
    const unsigned char kLiveMask = MINCORE_INCORE | MINCORE_PAGED_OUT | MINCORE_MODIFIED | MINCORE_MODIFIED_OTHER | MINCORE_COPIED;
    int in_files = dm_guest_in_files();
    uint8_t *pg_tmp = in_files ? malloc(pg) : NULL;
    uint8_t *zero_pg = in_files ? calloc(1, pg) : NULL;
    if (in_files) dm_svc_ss_file_nocache(1);
    for (int s = 0; s < m->n_spans; s++) {
        const ss_span_rec_t *sr = &m->spans[s];
        if (!sr->npages || !sr->nonzero_bits) continue;
        int skip_mc = (sr->kind == 1);
        char *vec = !skip_mc ? malloc(sr->npages) : NULL;
        int have_mc = vec && (mincore((void *)sr->base, sr->size, vec) == 0);
        int is_gf_span = in_files && (sr->kind == 2 || sr->kind == 3 || sr->kind == 4);
        if (have_mc && is_gf_span) {
            for (size_t p = 0; p < sr->npages; p++) vec[p] &= (char)0x7F;
            dm_svc_ss_mark_file_data(sr->base, sr->size, vec, pg);
        }
        for (size_t p = 0; p < sr->npages; p++) {
            if ((sr->nonzero_bits[p >> 6] >> (p & 63)) & 1u) continue;
            uint8_t *addr = (uint8_t *)(sr->base + p * pg);
            if (have_mc) {
                unsigned char fl = (unsigned char)vec[p];
                int live_ram = (fl & kLiveMask) != 0;
                int file_data = (fl & 0x80) != 0;
                if (!live_ram && !file_data) continue;
                if (!live_ram && file_data && pg_tmp && dm_svc_ss_pread_file_page(sr->base + p * pg, pg_tmp, pg)) {
                    if (page_is_zero(pg_tmp, pg)) continue;
                    if (!zero_pg || !dm_svc_ss_pwrite_file_page(sr->base + p * pg, zero_pg, pg)) memset(addr, 0, pg);
                    continue;
                }
            }
            if (!page_is_zero(addr, pg)) memset(addr, 0, pg);
        }
        free(vec);
    }

    // 2. Decompress each LZ4 chunk and write changed pages IN-PLACE (keeps zero-copy MTLBuffers coherent!)
    //    When chunks are streamed on disk (m->chunks_file), read them sequentially with O(1) RAM (~8.5 MiB).
    if (m->chunks_file[0] && m->n_chunks > 0) {
        FILE *cf = fopen(m->chunks_file, "rb");
        if (!cf) { free(stacks); ss_ptr_set_free(&pset); if (in_files) dm_svc_ss_file_nocache(0); free(pg_tmp); free(zero_pg); free(staging); return 0; }
        fcntl(fileno(cf), F_NOCACHE, 1);
        setvbuf(cf, NULL, _IOFBF, 262144);
        if (fseeko(cf, (off_t)m->chunks_file_off, SEEK_SET) != 0) {
            fclose(cf); free(stacks); ss_ptr_set_free(&pset); if (in_files) dm_svc_ss_file_nocache(0); free(pg_tmp); free(zero_pg); free(staging); return 0;
        }
        size_t comp_cap = SS_CHUNK_PAGES * pg + (SS_CHUNK_PAGES * pg) / 16 + 4096;
        uint8_t *comp_buf = malloc(comp_cap);
        uint32_t *pidx = malloc(SS_CHUNK_PAGES * sizeof(uint32_t));
        if (!comp_buf || !pidx) {
            fclose(cf); free(stacks); ss_ptr_set_free(&pset); if (in_files) dm_svc_ss_file_nocache(0); free(pg_tmp); free(zero_pg); free(comp_buf); free(pidx); free(staging); return 0;
        }
        int ok = 1;
        for (int c = 0; c < m->n_chunks; c++) {
            uint64_t chh[4];
            if (fread(chh, 1, sizeof chh, cf) != sizeof chh) { ok = 0; break; }
            uint32_t span_idx = (uint32_t)chh[0];
            uint32_t page_count = (uint32_t)chh[1];
            size_t lz4_size = (size_t)chh[2];
            size_t raw_size = (size_t)chh[3];
            if (span_idx >= (uint32_t)m->n_spans || page_count > SS_CHUNK_PAGES || raw_size > SS_CHUNK_PAGES * pg) { ok = 0; break; }
            if (lz4_size > comp_cap) {
                uint8_t *nb = realloc(comp_buf, lz4_size);
                if (!nb) { ok = 0; break; }
                comp_buf = nb; comp_cap = lz4_size;
            }
            if (page_count && fread(pidx, 1, (size_t)page_count * sizeof(uint32_t), cf) != (size_t)page_count * sizeof(uint32_t)) { ok = 0; break; }
            if (lz4_size && fread(comp_buf, 1, lz4_size, cf) != lz4_size) { ok = 0; break; }
            const ss_span_rec_t *sr = &m->spans[span_idx];
            uint8_t *src = NULL;
            if (lz4_size == raw_size) {
                src = comp_buf;
            } else {
                size_t dec = compression_decode_buffer(staging, raw_size, comp_buf, lz4_size, NULL, COMPRESSION_LZ4);
                if (dec != raw_size) {
                    LOG("[RED] savestate: LZ4 decode mismatch chunk %d (%zu != %zu)", c, dec, raw_size);
                    ok = 0; break;
                }
                src = staging;
            }
            int is_gf_span = in_files && (sr->kind == 2 || sr->kind == 3 || sr->kind == 4);
            for (uint32_t i = 0; i < page_count; i++) {
                uintptr_t pa = sr->base + (size_t)pidx[i] * pg;
                uint8_t *dst = (uint8_t *)pa;
                uint8_t *sp = src + (size_t)i * pg;
                if (need_reloc) {
                    if (ss_page_is_thread_stack(pa, pg, sr->kind, stacks, n_stacks)) {
                        stack_pages++;
                        stack_hits += ss_reloc_page_stack(sp, pg, &pset, saved_text_lo, saved_text_hi, saved_data_lo, saved_data_hi, img_delta, saved_guard, cur_guard);
                    } else if (img_delta) {
                        exact_hits += ss_reloc_page_exact(sp, pg, &pset, img_delta);
                    }
                }
                if (is_gf_span && pg_tmp) {
                    char mc_b = 0;
                    if (mincore(dst, pg, &mc_b) == 0 && !((unsigned char)mc_b & kLiveMask)) {
                        if (dm_svc_ss_pread_file_page(pa, pg_tmp, pg)) {
                            if (memcmp(pg_tmp, sp, pg) == 0) continue;
                            if (dm_svc_ss_pwrite_file_page(pa, sp, pg)) continue;
                        }
                    }
                }
                if (memcmp(dst, sp, pg) != 0) memcpy(dst, sp, pg);
            }
        }
        if (need_reloc) LOG("savestate: mem-restore exact=%zu stack=%zu (%zu stack_pages, %d threads, known_ptrs=%zu)", exact_hits, stack_hits, stack_pages, n_stacks, pset.count);
        free(stacks);
        ss_ptr_set_free(&pset);
        fclose(cf);
        if (in_files) dm_svc_ss_file_nocache(0);
        free(pg_tmp);
        free(zero_pg);
        free(comp_buf);
        free(pidx);
        free(staging);
        return ok;
    }
    if (in_files) dm_svc_ss_file_nocache(0);
    free(pg_tmp);
    free(zero_pg);

    for (int c = 0; c < m->n_chunks; c++) {
        const ss_chunk_t *ch = &m->chunks[c];
        const ss_span_rec_t *sr = &m->spans[ch->span_idx];
        uint8_t *src = NULL;
        if (ch->lz4_size == ch->raw_size) {
            if (need_reloc) {
                memcpy(staging, ch->lz4_data, ch->raw_size);
                src = staging;
            } else {
                src = ch->lz4_data;
            }
        } else {
            size_t dec = compression_decode_buffer(staging, ch->raw_size, ch->lz4_data, ch->lz4_size, NULL, COMPRESSION_LZ4);
            if (dec != ch->raw_size) {
                LOG("[RED] savestate: LZ4 decode mismatch chunk %d (%zu != %zu)", c, dec, ch->raw_size);
                free(stacks);
                ss_ptr_set_free(&pset);
                free(staging);
                return 0;
            }
            src = staging;
        }
        for (uint32_t i = 0; i < ch->page_count; i++) {
            uintptr_t pa = sr->base + (size_t)ch->page_indices[i] * pg;
            uint8_t *dst = (uint8_t *)pa;
            uint8_t *sp = src + (size_t)i * pg;
            if (need_reloc) {
                if (ss_page_is_thread_stack(pa, pg, sr->kind, stacks, n_stacks)) {
                    stack_pages++;
                    stack_hits += ss_reloc_page_stack(sp, pg, &pset, saved_text_lo, saved_text_hi, saved_data_lo, saved_data_hi, img_delta, saved_guard, cur_guard);
                } else if (img_delta) {
                    exact_hits += ss_reloc_page_exact(sp, pg, &pset, img_delta);
                }
            }
            if (memcmp(dst, sp, pg) != 0) memcpy(dst, sp, pg);
        }
    }

    if (need_reloc) LOG("savestate: mem-restore exact=%zu stack=%zu (%zu stack_pages, %d threads, known_ptrs=%zu)", exact_hits, stack_hits, stack_pages, n_stacks, pset.count);
    free(stacks);
    ss_ptr_set_free(&pset);
    free(staging);
    return 1;
}

static void ss_slot_clear_ram(ss_slot_t *s) {
    dm_svc_ss_free(&s->svc);
    dm_thr_ss_free_world(&s->world);
    ss_mem_free(&s->mem);
    if (s->gpu) { dm_nvn_ss_free(s->gpu); s->gpu = NULL; }
    free(s->caller_host_stack); s->caller_host_stack = NULL; s->caller_host_stack_len = 0;
    free(s->fs_state); s->fs_state = NULL; s->fs_state_len = 0;
    free(s->audio_state); s->audio_state = NULL; s->audio_state_len = 0;
    s->live_in_ram = 0;
    s->loaded_from_disk = 0;
    s->info.live_session = s->has_disk_state;
}

static void mkdir_p(const char *path) {
    char tmp[1200];
    strlcpy(tmp, path, sizeof tmp);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') { *p = 0; mkdir(tmp, 0755); *p = '/'; }
    }
    mkdir(tmp, 0755);
}

static void ss_rm_tree_local(const char *path) {
    struct stat st;
    if (lstat(path, &st)) return;
    if (!S_ISDIR(st.st_mode)) { unlink(path); return; }
    DIR *d = opendir(path);
    if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        char child[1400];
        snprintf(child, sizeof child, "%s/%s", path, e->d_name);
        ss_rm_tree_local(child);
    }
    closedir(d);
    rmdir(path);
}

static void slot_dir_path(int slot, char *out, size_t n) {
    snprintf(out, n, "%s/slot_%02d", g_ss_dir, slot);
}

// ---- Disk Serialization (slot_NN/state.bin) ----
typedef struct {
    uint32_t magic;
    uint32_t version;
    uint8_t exe_uuid[16];
    uint64_t saved_as_base;
    uint64_t saved_as_size;
    uint64_t saved_main_stack_base;
    uint64_t saved_tls_arena_base;
    uint64_t saved_img_lo;
    uint64_t saved_img_hi;
    uint64_t saved_stack_guard;
    uint32_t n_mods;
    uint32_t _pad0;
    ss_mod_rec_t mods[SS_MAX_MOD];
    uint64_t saved_guest_ns;
    uint64_t saved_frame;
    dm_cpu_ctx_t caller_ctx;
    uint64_t caller_bs_top;
    uint64_t caller_host_stack_len;
    // SVC state header
    uint64_t svc_heap_cur;
    uint64_t svc_heap_seen;
    uint64_t svc_alias_hw;
    int64_t svc_alias_mapped;
    uint32_t svc_nmap;
    uint32_t svc_alias_words;
    uint32_t svc_exposed_words;
    uint32_t _pad_svc;
    uint64_t svc_maps_bytes;
    // World header
    uint64_t world_next_id;
    uint64_t world_next_se_id;
    uint32_t world_caller_handle;
    uint32_t world_n_threads;
    uint32_t world_n_events;
    uint32_t _pad1;
    // Memory header
    uint64_t mem_page_size;
    uint32_t mem_n_spans;
    uint32_t mem_n_chunks;
    uint64_t mem_total_raw;
    uint64_t mem_total_comp;
    // Subsystem blob lengths
    uint64_t gpu_blob_len;
    uint64_t fs_state_len;
    uint64_t audio_state_len;
    uint64_t audren_h0;
    uint64_t audren_h1;
    int32_t audren_open;
    uint32_t _pad2;
    uint64_t vi_vsync_ev;
} ss_disk_hdr_t;

static int fw_all(FILE *f, const void *p, size_t n) {
    return n == 0 || fwrite(p, 1, n, f) == n;
}

static int fr_all(FILE *f, void *p, size_t n) {
    return n == 0 || fread(p, 1, n, f) == n;
}

static int ss_write_slot_to_disk(int slot, const ss_slot_t *s) {
    if (!g_ss_dir[0] || !s || !s->live_in_ram) return 0;
    char dir[1200], tmp_path[1280], dst_path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    mkdir_p(dir);
    snprintf(tmp_path, sizeof tmp_path, "%s/state.bin.tmp", dir);
    snprintf(dst_path, sizeof dst_path, "%s/state.bin", dir);

    uint8_t *gpu_blob = NULL;
    size_t gpu_blob_len = 0;
    if (s->gpu && !dm_nvn_ss_serialize(s->gpu, &gpu_blob, &gpu_blob_len)) {
        LOG("[RED] savestate: failed to serialize GPU state for slot %d", slot);
        return 0;
    }

    FILE *f = fopen(tmp_path, "wb");
    if (!f) { free(gpu_blob); return 0; }
    fcntl(fileno(f), F_NOCACHE, 1);
    setvbuf(f, NULL, _IOFBF, 262144);

    ss_disk_hdr_t h;
    memset(&h, 0, sizeof h);
    h.magic = SS_DISK_MAGIC;
    h.version = SS_DISK_VERSION;
    memcpy(h.exe_uuid, s->exe_uuid, 16);
    h.saved_as_base = s->saved_as_base;
    h.saved_as_size = s->saved_as_size;
    h.saved_main_stack_base = s->saved_main_stack_base;
    h.saved_tls_arena_base = s->saved_tls_arena_base;
    h.saved_img_lo = s->saved_img_lo;
    h.saved_img_hi = s->saved_img_hi;
    h.saved_stack_guard = s->saved_stack_guard;
    h.n_mods = s->n_mods;
    memcpy(h.mods, s->mods, sizeof h.mods);
    h.saved_guest_ns = s->saved_guest_ns;
    h.saved_frame = s->saved_frame;
    h.caller_ctx = s->caller_ctx;
    h.caller_bs_top = s->caller_bs_top;
    h.caller_host_stack_len = s->caller_host_stack_len;
    h.svc_heap_cur = s->svc.heap_cur;
    h.svc_heap_seen = s->svc.heap_seen;
    h.svc_alias_hw = s->svc.alias_hw;
    h.svc_alias_mapped = s->svc.alias_mapped;
    h.svc_nmap = s->svc.nmap;
    h.svc_alias_words = s->svc.alias_words;
    h.svc_exposed_words = s->svc.exposed_words;
    h.svc_maps_bytes = s->svc.maps_bytes;
    h.world_next_id = s->world.next_id;
    h.world_next_se_id = s->world.next_se_id;
    h.world_caller_handle = s->world.caller_handle;
    h.world_n_threads = (uint32_t)s->world.n_threads;
    h.world_n_events = (uint32_t)s->world.n_events;
    h.mem_page_size = s->mem.page_size;
    h.mem_n_spans = (uint32_t)s->mem.n_spans;
    h.mem_n_chunks = (uint32_t)s->mem.n_chunks;
    h.mem_total_raw = s->mem.total_raw;
    h.mem_total_comp = s->mem.total_comp;
    h.gpu_blob_len = gpu_blob_len;
    h.fs_state_len = s->fs_state_len;
    h.audio_state_len = s->audio_state_len;
    h.audren_h0 = s->audren_h0;
    h.audren_h1 = s->audren_h1;
    h.audren_open = s->audren_open;
    h.vi_vsync_ev = s->vi_vsync_ev;

    int ok = fw_all(f, &h, sizeof h);
    if (ok && s->caller_host_stack_len) ok = fw_all(f, s->caller_host_stack, s->caller_host_stack_len);
    if (ok && s->svc.maps_bytes && s->svc.maps_copy) ok = fw_all(f, s->svc.maps_copy, s->svc.maps_bytes);
    if (ok && s->svc.alias_words && s->svc.alias_bits_copy) ok = fw_all(f, s->svc.alias_bits_copy, (size_t)s->svc.alias_words * sizeof(uint64_t));
    if (ok && s->svc.exposed_words && s->svc.alias_exposed_copy) ok = fw_all(f, s->svc.alias_exposed_copy, (size_t)s->svc.exposed_words * sizeof(uint64_t));
    if (ok && s->world.n_threads && s->world.threads) ok = fw_all(f, s->world.threads, (size_t)s->world.n_threads * sizeof(dm_ss_thr_snap_t));
    if (ok && s->world.n_events && s->world.events) ok = fw_all(f, s->world.events, (size_t)s->world.n_events * sizeof(dm_ss_evt_snap_t));

    // Memory spans + chunks
    for (int i = 0; ok && i < s->mem.n_spans; i++) {
        const ss_span_rec_t *sr = &s->mem.spans[i];
        uint64_t sh[5] = { sr->base, sr->size, sr->kind, sr->npages, sr->nonzero_count };
        ok = fw_all(f, sh, sizeof sh);
        if (ok && sr->npages && sr->nonzero_bits) {
            ok = fw_all(f, sr->nonzero_bits, ((sr->npages + 63) / 64) * sizeof(uint64_t));
        }
    }
    if (ok && s->mem.chunks_file[0] && s->mem.n_chunks > 0) {
        FILE *cf = fopen(s->mem.chunks_file, "rb");
        if (!cf) { ok = 0; }
        else {
            fcntl(fileno(cf), F_NOCACHE, 1);
            uint8_t *cpbuf = malloc(1u << 20);
            if (!cpbuf) { ok = 0; }
            else {
                for (;;) {
                    size_t nr = fread(cpbuf, 1, 1u << 20, cf);
                    if (nr > 0 && !fw_all(f, cpbuf, nr)) { ok = 0; break; }
                    if (nr < (1u << 20)) { if (ferror(cf)) ok = 0; break; }
                }
                free(cpbuf);
            }
            fclose(cf);
        }
    } else {
        for (int i = 0; ok && i < s->mem.n_chunks; i++) {
            const ss_chunk_t *ch = &s->mem.chunks[i];
            uint64_t chh[4] = { ch->span_idx, ch->page_count, ch->lz4_size, ch->raw_size };
            ok = fw_all(f, chh, sizeof chh);
            if (ok && ch->page_count) ok = fw_all(f, ch->page_indices, (size_t)ch->page_count * sizeof(uint32_t));
            if (ok && ch->lz4_size) ok = fw_all(f, ch->lz4_data, ch->lz4_size);
        }
    }

    if (ok && gpu_blob_len) ok = fw_all(f, gpu_blob, gpu_blob_len);
    if (ok && s->fs_state_len) ok = fw_all(f, s->fs_state, s->fs_state_len);
    if (ok && s->audio_state_len) ok = fw_all(f, s->audio_state, s->audio_state_len);

    if (ok && fflush(f) != 0) ok = 0;
    if (fclose(f) != 0) ok = 0;
    free(gpu_blob);

    if (ok && rename(tmp_path, dst_path) == 0) return 1;
    unlink(tmp_path);
    LOG("[RED] savestate: failed to write %s (%s)", dst_path, strerror(errno));
    return 0;
}

static int ss_probe_disk_state(int slot) {
    if (!g_ss_dir[0]) return 0;
    char dir[1200], path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(path, sizeof path, "%s/state.bin", dir);
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    ss_disk_hdr_t h;
    int ok = fr_all(f, &h, sizeof h);
    fclose(f);
    if (!ok || h.magic != SS_DISK_MAGIC || h.version != SS_DISK_VERSION) return 0;
    uint8_t cur_uuid[16];
    ss_get_exe_info(cur_uuid, NULL, NULL);
    if (memcmp(cur_uuid, h.exe_uuid, 16) != 0) {
        LOG("savestate: slot %d state.bin is from a different app build (UUID mismatch)", slot);
        return 0;
    }
    return 1;
}

static int ss_load_slot_from_disk(int slot, char *err_out, size_t err_n) {
    if (err_out && err_n) err_out[0] = 0;
    char dir[1200], path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(path, sizeof path, "%s/state.bin", dir);
    FILE *f = fopen(path, "rb");
    if (!f) {
        if (err_out) snprintf(err_out, err_n, "No saved state file on disk");
        return 0;
    }
    fcntl(fileno(f), F_NOCACHE, 1);
    setvbuf(f, NULL, _IOFBF, 262144);

    ss_disk_hdr_t h;
    if (!fr_all(f, &h, sizeof h) || h.magic != SS_DISK_MAGIC || h.version != SS_DISK_VERSION) {
        fclose(f);
        if (err_out) snprintf(err_out, err_n, "Incompatible save state format");
        return 0;
    }

    uint8_t cur_uuid[16];
    ss_get_exe_info(cur_uuid, NULL, NULL);
    if (memcmp(cur_uuid, h.exe_uuid, 16) != 0) {
        fclose(f);
        if (err_out) snprintf(err_out, err_n, "Saved on an older app build");
        return 0;
    }

    uintptr_t cur_as = dm_svc_as_base();
    if (h.saved_as_base && cur_as && cur_as != h.saved_as_base) {
        fclose(f);
        LOG("[RED] savestate: guest AS base mismatch (saved %#llx vs current %#lx)", (unsigned long long)h.saved_as_base, (unsigned long)cur_as);
        if (err_out) snprintf(err_out, err_n, "Memory layout changed since save");
        return 0;
    }
    uintptr_t cur_ms = dm_svc_main_stack_base();
    if (h.saved_main_stack_base && cur_ms && cur_ms != h.saved_main_stack_base) {
        fclose(f);
        LOG("[RED] savestate: main stack base mismatch (saved %#llx vs current %#lx)", (unsigned long long)h.saved_main_stack_base, (unsigned long)cur_ms);
        if (err_out) snprintf(err_out, err_n, "Main stack layout changed since save");
        return 0;
    }
    uintptr_t cur_tls = dm_tls_arena_base();
    if (h.saved_tls_arena_base && cur_tls && cur_tls != h.saved_tls_arena_base) {
        fclose(f);
        LOG("[RED] savestate: TLS arena base mismatch (saved %#llx vs current %#lx)", (unsigned long long)h.saved_tls_arena_base, (unsigned long)cur_tls);
        if (err_out) snprintf(err_out, err_n, "TLS layout changed since save");
        return 0;
    }
    if ((int)h.n_mods == g_nmod) {
        for (uint32_t i = 0; i < h.n_mods && i < SS_MAX_MOD; i++) {
            if ((uint64_t)(uintptr_t)g_mod[i].base != h.mods[i].base) {
                fclose(f);
                LOG("[RED] savestate: module %s base mismatch (saved %#llx vs current %p)", g_mod[i].name, (unsigned long long)h.mods[i].base, g_mod[i].base);
                if (err_out) snprintf(err_out, err_n, "Module layout changed since save");
                return 0;
            }
        }
    }

    ss_slot_t tmp;
    memset(&tmp, 0, sizeof tmp);
    memcpy(tmp.exe_uuid, h.exe_uuid, 16);
    tmp.saved_as_base = h.saved_as_base;
    tmp.saved_as_size = h.saved_as_size;
    tmp.saved_main_stack_base = h.saved_main_stack_base;
    tmp.saved_tls_arena_base = h.saved_tls_arena_base;
    tmp.saved_img_lo = h.saved_img_lo;
    tmp.saved_img_hi = h.saved_img_hi;
    tmp.saved_stack_guard = h.saved_stack_guard;
    tmp.n_mods = h.n_mods;
    memcpy(tmp.mods, h.mods, sizeof tmp.mods);
    tmp.saved_guest_ns = h.saved_guest_ns;
    tmp.saved_frame = h.saved_frame;
    tmp.caller_ctx = h.caller_ctx;
    tmp.caller_bs_top = h.caller_bs_top;
    tmp.audren_h0 = h.audren_h0;
    tmp.audren_h1 = h.audren_h1;
    tmp.audren_open = h.audren_open;
    tmp.vi_vsync_ev = h.vi_vsync_ev;

    int ok = 1;
    if (h.caller_host_stack_len > 0) {
        if (h.caller_host_stack_len > (512u << 10)) ok = 0;
        else {
            tmp.caller_host_stack = malloc((size_t)h.caller_host_stack_len);
            tmp.caller_host_stack_len = (size_t)h.caller_host_stack_len;
            ok = tmp.caller_host_stack && fr_all(f, tmp.caller_host_stack, tmp.caller_host_stack_len);
        }
    }

    // SVC state
    tmp.svc.heap_cur = (size_t)h.svc_heap_cur;
    tmp.svc.heap_seen = (size_t)h.svc_heap_seen;
    tmp.svc.alias_hw = h.svc_alias_hw;
    tmp.svc.alias_mapped = h.svc_alias_mapped;
    tmp.svc.nmap = h.svc_nmap;
    tmp.svc.alias_words = h.svc_alias_words;
    tmp.svc.exposed_words = h.svc_exposed_words;
    tmp.svc.maps_bytes = (size_t)h.svc_maps_bytes;
    if (ok && tmp.svc.maps_bytes) {
        tmp.svc.maps_copy = malloc(tmp.svc.maps_bytes);
        ok = tmp.svc.maps_copy && fr_all(f, tmp.svc.maps_copy, tmp.svc.maps_bytes);
    }
    if (ok && tmp.svc.alias_words) {
        tmp.svc.alias_bits_copy = malloc((size_t)tmp.svc.alias_words * sizeof(uint64_t));
        ok = tmp.svc.alias_bits_copy && fr_all(f, tmp.svc.alias_bits_copy, (size_t)tmp.svc.alias_words * sizeof(uint64_t));
    }
    if (ok && tmp.svc.exposed_words) {
        tmp.svc.alias_exposed_copy = malloc((size_t)tmp.svc.exposed_words * sizeof(uint64_t));
        ok = tmp.svc.alias_exposed_copy && fr_all(f, tmp.svc.alias_exposed_copy, (size_t)tmp.svc.exposed_words * sizeof(uint64_t));
    }

    // World
    tmp.world.next_id = h.world_next_id;
    tmp.world.next_se_id = h.world_next_se_id;
    tmp.world.caller_handle = h.world_caller_handle;
    tmp.world.n_threads = (int)h.world_n_threads;
    tmp.world.n_events = (int)h.world_n_events;
    if (ok && h.world_n_threads) {
        tmp.world.threads = malloc((size_t)h.world_n_threads * sizeof(dm_ss_thr_snap_t));
        ok = tmp.world.threads && fr_all(f, tmp.world.threads, (size_t)h.world_n_threads * sizeof(dm_ss_thr_snap_t));
    }
    if (ok && h.world_n_events) {
        tmp.world.events = malloc((size_t)h.world_n_events * sizeof(dm_ss_evt_snap_t));
        ok = tmp.world.events && fr_all(f, tmp.world.events, (size_t)h.world_n_events * sizeof(dm_ss_evt_snap_t));
    }

    // Memory
    tmp.mem.page_size = (size_t)h.mem_page_size;
    tmp.mem.n_spans = (int)h.mem_n_spans;
    tmp.mem.n_chunks = (int)h.mem_n_chunks;
    tmp.mem.cap_chunks = (int)h.mem_n_chunks;
    tmp.mem.total_raw = h.mem_total_raw;
    tmp.mem.total_comp = h.mem_total_comp;
    if (ok && h.mem_n_spans) {
        tmp.mem.spans = calloc(h.mem_n_spans, sizeof(ss_span_rec_t));
        if (!tmp.mem.spans) ok = 0;
        for (uint32_t i = 0; ok && i < h.mem_n_spans; i++) {
            uint64_t sh[5];
            ok = fr_all(f, sh, sizeof sh);
            if (!ok) break;
            ss_span_rec_t *sr = &tmp.mem.spans[i];
            sr->base = (uintptr_t)sh[0];
            sr->size = (size_t)sh[1];
            sr->kind = (uint32_t)sh[2];
            sr->npages = (size_t)sh[3];
            sr->nonzero_count = (size_t)sh[4];
            if (sr->npages) {
                size_t nb = ((sr->npages + 63) / 64) * sizeof(uint64_t);
                sr->nonzero_bits = malloc(nb);
                ok = sr->nonzero_bits && fr_all(f, sr->nonzero_bits, nb);
            }
        }
    }
    if (ok && h.mem_n_chunks) {
        // Stream chunks directly from state.bin during restore instead of loading hundreds of MB / GB into RAM
        strlcpy(tmp.mem.chunks_file, path, sizeof tmp.mem.chunks_file);
        off_t coff = ftello(f);
        if (coff < 0) ok = 0;
        else tmp.mem.chunks_file_off = (uint64_t)coff;
        tmp.mem.chunks_file_is_tmp = 0;
        for (uint32_t i = 0; ok && i < h.mem_n_chunks; i++) {
            uint64_t chh[4];
            ok = fr_all(f, chh, sizeof chh);
            if (!ok) break;
            uint64_t skip = chh[1] * sizeof(uint32_t) + chh[2];
            if (skip && fseeko(f, (off_t)skip, SEEK_CUR) != 0) ok = 0;
        }
    }

    // GPU blob
    if (ok && h.gpu_blob_len) {
        uint8_t *gb = malloc((size_t)h.gpu_blob_len);
        ok = gb && fr_all(f, gb, (size_t)h.gpu_blob_len);
        if (ok) {
            tmp.gpu = dm_nvn_ss_deserialize(gb, (size_t)h.gpu_blob_len);
            if (!tmp.gpu) ok = 0;
        }
        free(gb);
    }

    // FS & Audio blobs
    if (ok && h.fs_state_len) {
        tmp.fs_state = malloc((size_t)h.fs_state_len);
        tmp.fs_state_len = (size_t)h.fs_state_len;
        ok = tmp.fs_state && fr_all(f, tmp.fs_state, tmp.fs_state_len);
    }
    if (ok && h.audio_state_len) {
        tmp.audio_state = malloc((size_t)h.audio_state_len);
        tmp.audio_state_len = (size_t)h.audio_state_len;
        ok = tmp.audio_state && fr_all(f, tmp.audio_state, tmp.audio_state_len);
    }

    fclose(f);

    if (!ok) {
        ss_slot_clear_ram(&tmp);
        if (err_out) snprintf(err_out, err_n, "Corrupt save state file");
        return 0;
    }

    pthread_mutex_lock(&g_ss_mu);
    ss_slot_t *dst = &g_slots[slot];
    dm_ss_slot_info_t keep_info = dst->info;
    uint64_t keep_sid = dst->saved_session_id;
    ss_slot_clear_ram(dst);
    *dst = tmp;
    dst->occupied = 1;
    dst->live_in_ram = 1;
    dst->has_disk_state = 1;
    dst->saved_session_id = keep_sid;
    dst->loaded_from_disk = (keep_sid != g_ss_session_id);
    dst->info = keep_info;
    dst->info.occupied = 1;
    dst->info.live_session = 1;
    pthread_mutex_unlock(&g_ss_mu);

    LOG("savestate: loaded slot %d from disk (%.1f MB LZ4, %d threads)", slot, tmp.mem.total_comp / 1048576.0, tmp.world.n_threads);
    return 1;
}

static void write_slot_meta(int slot, const dm_ss_slot_info_t *info) {
    if (!g_ss_dir[0]) return;
    char dir[1200], path[1280];
    slot_dir_path(slot, dir, sizeof dir);
    mkdir_p(dir);
    snprintf(path, sizeof path, "%s/meta.json", dir);
    FILE *f = fopen(path, "w");
    if (!f) return;
    fprintf(f,
        "{\n"
        "  \"slot\": %d,\n"
        "  \"session_id\": %llu,\n"
        "  \"timestamp_unix\": %llu,\n"
        "  \"guest_ns\": %llu,\n"
        "  \"frame_count\": %llu,\n"
        "  \"compressed_bytes\": %llu,\n"
        "  \"raw_bytes\": %llu,\n"
        "  \"thread_count\": %u,\n"
        "  \"gpu_tex_count\": %u,\n"
        "  \"title\": \"%s\",\n"
        "  \"label\": \"%s\"\n"
        "}\n",
        info->slot,
        (unsigned long long)g_ss_session_id,
        (unsigned long long)info->timestamp_unix,
        (unsigned long long)info->guest_ns,
        (unsigned long long)info->frame_count,
        (unsigned long long)info->compressed_bytes,
        (unsigned long long)info->raw_bytes,
        info->thread_count,
        info->gpu_tex_count,
        info->title,
        info->label);
    fclose(f);
}

static void load_slot_meta_from_disk(int slot) {
    if (!g_ss_dir[0]) return;
    char dir[1200], mpath[1280], tpath[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(mpath, sizeof mpath, "%s/meta.json", dir);
    FILE *f = fopen(mpath, "r");
    if (!f) return;
    char buf[4096];
    size_t n = fread(buf, 1, sizeof buf - 1, f);
    fclose(f);
    buf[n] = 0;

    int disk_ok = ss_probe_disk_state(slot);

    ss_slot_t *s = &g_slots[slot];
    s->occupied = 1;
    s->live_in_ram = 0;
    s->has_disk_state = disk_ok;
    s->loaded_from_disk = 0;
    memset(&s->info, 0, sizeof s->info);
    s->info.slot = slot;
    s->info.occupied = 1;
    s->info.live_session = disk_ok;

    unsigned long long ull = 0; unsigned u = 0;
    char *p;
    if ((p = strstr(buf, "\"timestamp_unix\"")) && sscanf(p, "\"timestamp_unix\"%*[^0-9]%llu", &ull) == 1) s->info.timestamp_unix = ull;
    if ((p = strstr(buf, "\"guest_ns\"")) && sscanf(p, "\"guest_ns\"%*[^0-9]%llu", &ull) == 1) s->info.guest_ns = ull;
    if ((p = strstr(buf, "\"frame_count\"")) && sscanf(p, "\"frame_count\"%*[^0-9]%llu", &ull) == 1) s->info.frame_count = ull;
    if ((p = strstr(buf, "\"compressed_bytes\"")) && sscanf(p, "\"compressed_bytes\"%*[^0-9]%llu", &ull) == 1) s->info.compressed_bytes = ull;
    if ((p = strstr(buf, "\"raw_bytes\"")) && sscanf(p, "\"raw_bytes\"%*[^0-9]%llu", &ull) == 1) s->info.raw_bytes = ull;
    if ((p = strstr(buf, "\"thread_count\"")) && sscanf(p, "\"thread_count\"%*[^0-9]%u", &u) == 1) s->info.thread_count = u;
    if ((p = strstr(buf, "\"gpu_tex_count\"")) && sscanf(p, "\"gpu_tex_count\"%*[^0-9]%u", &u) == 1) s->info.gpu_tex_count = u;
    strlcpy(s->info.title, g_ss_game_title, sizeof s->info.title);

    snprintf(tpath, sizeof tpath, "%s/thumb.jpg", dir);
    if (access(tpath, R_OK) == 0) strlcpy(s->info.thumb_path, tpath, sizeof s->info.thumb_path);
    else {
        snprintf(tpath, sizeof tpath, "%s/thumb.ppm", dir);
        if (access(tpath, R_OK) == 0) strlcpy(s->info.thumb_path, tpath, sizeof s->info.thumb_path);
    }
}

static void write_ppm_thumb(const char *path, const uint8_t *rgba, int w, int h) {
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fprintf(f, "P6\n%d %d\n255\n", w, h);
    for (int i = 0; i < w * h; i++) {
        fwrite(rgba + i * 4, 1, 3, f);
    }
    fclose(f);
}

void dm_ss_init(const char *dir, const char *title_id, const char *game_title) {
    pthread_mutex_lock(&g_ss_mu);
    if (title_id && *title_id) strlcpy(g_ss_title_id, title_id, sizeof g_ss_title_id);
    else if (!g_ss_title_id[0]) strlcpy(g_ss_title_id, "default", sizeof g_ss_title_id);

    if (game_title && *game_title) strlcpy(g_ss_game_title, game_title, sizeof g_ss_game_title);
    else if (!g_ss_game_title[0]) strlcpy(g_ss_game_title, "Game", sizeof g_ss_game_title);

    if (dir && *dir) {
        strlcpy(g_ss_dir, dir, sizeof g_ss_dir);
    } else if (!g_ss_dir[0]) {
        const char *env = getenv("DM_SAVESTATE_DIR");
        if (env && *env) {
            strlcpy(g_ss_dir, env, sizeof g_ss_dir);
        } else {
            const char *sdir = getenv("DM_SAVE");
            if (!sdir || !*sdir) sdir = getenv("DM_SAVE_DIR");
            if (sdir && *sdir) snprintf(g_ss_dir, sizeof g_ss_dir, "%s/../savestates/%s", sdir, g_ss_title_id);
            else snprintf(g_ss_dir, sizeof g_ss_dir, "/tmp/dm_savestates/%s", g_ss_title_id);
        }
    }
    mkdir_p(g_ss_dir);
    if (!g_ss_session_id) g_ss_session_id = now_ns() ^ ((uint64_t)getpid() << 32);
    if (!g_ss_scratch_stack) g_ss_scratch_stack = malloc(SS_SCRATCH_STACK_SIZE);

    if (!g_ss_inited) {
        g_ss_inited = 1;
        for (int i = 0; i <= DM_SS_MAX_SLOTS; i++) load_slot_meta_from_disk(i);
    }
    pthread_mutex_unlock(&g_ss_mu);
    LOG("savestate: initialized dir=%s title=%s (%s)", g_ss_dir, g_ss_game_title, g_ss_title_id);
}

static void ss_ensure_init(void) {
    if (!g_ss_inited) dm_ss_init(NULL, NULL, NULL);
}

void dm_ss_set_notify(dm_ss_notify_fn fn) {
    pthread_mutex_lock(&g_ss_mu);
    g_ss_notify = fn;
    pthread_mutex_unlock(&g_ss_mu);
}

void dm_ss_evict_ram_for_test(int slot) {
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return;
    pthread_mutex_lock(&g_ss_mu);
    ss_slot_clear_ram(&g_slots[slot]);
    pthread_mutex_unlock(&g_ss_mu);
}

int dm_ss_request_save(int slot, dm_ss_cb_t cb, void *user) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (atomic_load(&g_ss_req_kind) != 0) { pthread_mutex_unlock(&g_ss_mu); return 0; }
    g_ss_req_slot = slot;
    g_ss_req_cb = cb;
    g_ss_req_user = user;
    atomic_store(&g_ss_req_kind, 1);
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_request_load(int slot, dm_ss_cb_t cb, void *user) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (!g_slots[slot].occupied || (!g_slots[slot].live_in_ram && !g_slots[slot].has_disk_state)) {
        pthread_mutex_unlock(&g_ss_mu);
        if (cb) cb(slot, 1, 0, "Slot is from an older build or empty", user);
        return 0;
    }
    if (atomic_load(&g_ss_req_kind) != 0) { pthread_mutex_unlock(&g_ss_mu); return 0; }
    g_ss_req_slot = slot;
    g_ss_req_cb = cb;
    g_ss_req_user = user;
    atomic_store(&g_ss_req_kind, 2);
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_delete_slot(int slot) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    g_slots[slot].has_disk_state = 0;
    ss_slot_clear_ram(&g_slots[slot]);
    g_slots[slot].occupied = 0;
    memset(&g_slots[slot].info, 0, sizeof g_slots[slot].info);
    char dir[1200], p[1280];
    slot_dir_path(slot, dir, sizeof dir);
    snprintf(p, sizeof p, "%s/meta.json", dir); unlink(p);
    snprintf(p, sizeof p, "%s/state.bin", dir); unlink(p);
    snprintf(p, sizeof p, "%s/state.bin.tmp", dir); unlink(p);
    snprintf(p, sizeof p, "%s/thumb.jpg", dir); unlink(p);
    snprintf(p, sizeof p, "%s/thumb.ppm", dir); unlink(p);
    snprintf(p, sizeof p, "%s/save_snap", dir); ss_rm_tree_local(p);
    snprintf(p, sizeof p, "%s/save_commit_snap", dir); ss_rm_tree_local(p);
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_get_slot_info(int slot, dm_ss_slot_info_t *out) {
    ss_ensure_init();
    if (!out || slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (g_slots[slot].occupied) {
        *out = g_slots[slot].info;
        out->live_session = (g_slots[slot].live_in_ram || g_slots[slot].has_disk_state) ? 1 : 0;
    } else {
        memset(out, 0, sizeof *out);
        out->slot = slot;
    }
    pthread_mutex_unlock(&g_ss_mu);
    return 1;
}

int dm_ss_list_slots(dm_ss_slot_info_t *out, int max_slots) {
    ss_ensure_init();
    int n = max_slots < (DM_SS_MAX_SLOTS + 1) ? max_slots : (DM_SS_MAX_SLOTS + 1);
    for (int i = 0; i < n; i++) dm_ss_get_slot_info(i, &out[i]);
    return n;
}

int dm_ss_find_next_empty_slot(void) {
    ss_ensure_init();
    pthread_mutex_lock(&g_ss_mu);
    int res = 1;
    for (int i = 1; i <= DM_SS_MAX_SLOTS; i++) {
        if (!g_slots[i].occupied) { res = i; break; }
    }
    pthread_mutex_unlock(&g_ss_mu);
    return res;
}

int dm_ss_last_slot(void) { return g_ss_last_slot; }

// ---- Core Save Execution (runs on the presenting / guest thread) ----
// no_stack_protector prevents __stack_chk_fail when resuming via dm_ctx_restore
// across sessions or after host bigstack reuse.
__attribute__((no_stack_protector))
int dm_ss_save_now(int slot, const uint8_t *rgba_thumb, int thumb_w, int thumb_h) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    uint64_t t0 = now_ns();

    // Capture caller's return context BEFORE saving guest memory!
    // When dm_ss_load_now later restores this slot, dm_ctx_restore(&target_ctx)
    // resumes execution RIGHT HERE with resumed == 1!
    dm_cpu_ctx_t caller_ctx;
    memset(&caller_ctx, 0, sizeof caller_ctx);
    caller_ctx.x18_slot = (uint64_t)(uintptr_t)pthread_getspecific(g_key18);
    caller_ctx.tls_slot = (uint64_t)(uintptr_t)pthread_getspecific(g_keytls);
    caller_ctx.tlr_slot = (uint64_t)(uintptr_t)pthread_getspecific(g_keytlr);
    int resumed = dm_ctx_capture(&caller_ctx);
    if (resumed) {
        // We just teleported back from dm_ss_load_now! World is already resumed & restored.
        return 2;
    }

    // Immediately snapshot the live host bigstack slice [caller_ctx.sp .. bs_top) if we are
    // running on dm_bigstack (e.g. inside h_nvnQueuePresentTexture). Subsequent frames overwrite
    // dm_bigstack, so we MUST restore this exact stack slice before dm_ctx_restore(&target_ctx)!
    uintptr_t caller_bs_top = dm_bigstack_current_top();
    uint8_t *caller_host_stack = NULL;
    size_t caller_host_stack_len = 0;
    if (caller_bs_top && caller_ctx.sp < caller_bs_top && (caller_bs_top - caller_ctx.sp) <= (512u << 10)) {
        caller_host_stack_len = (size_t)(caller_bs_top - caller_ctx.sp);
        caller_host_stack = malloc(caller_host_stack_len);
        if (caller_host_stack) {
            memcpy(caller_host_stack, (const void *)(uintptr_t)caller_ctx.sp, caller_host_stack_len);
        } else {
            caller_host_stack_len = 0;
            caller_bs_top = 0;
        }
    } else {
        caller_bs_top = 0;
    }

    // 1. Freeze guest clock, quiesce audio/audren threads, and drain GPU cleanly
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 1);
    dm_audio_ss_pause(1);
    dm_audren_ss_pause(1);
    dm_nvn_ss_drain();

    // 2. Stop all other guest threads cleanly, then drain GPU a second time so any command
    //    buffer submitted during the thread-stop window has fully completed before capture.
    dm_ss_world_t world;
    if (!dm_thr_ss_stop_world(&world)) {
        dm_audren_ss_pause(0);
        dm_audio_ss_pause(0);
        guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);
        free(caller_host_stack);
        return 0;
    }
    dm_nvn_ss_drain();

    // 3. Snapshot guest clock, SVC memory maps, guest RAM (LZ4 streamed to disk), NVN GPU registries + VRAM,
    //    FS mounts/fds + APFS save dir, audio/audren/VI state, and Mach-O binary identity.
    char dir[1200], tpath[1280], chunks_tmp[1280];
    slot_dir_path(slot, dir, sizeof dir);
    mkdir_p(dir);
    chunks_tmp[0] = 0;
    if (g_ss_dir[0]) snprintf(chunks_tmp, sizeof chunks_tmp, "%s/chunks.tmp", dir);

    uint64_t saved_ns = 0, saved_frame = 0;
    dm_clock_ss_save(&saved_ns, &saved_frame);

    dm_ss_svc_state_t svc;
    int ok = dm_svc_ss_save(&svc);

    LOG("savestate: save slot %d begin (fp=%.0f MB, in_files=%d)", slot, ss_phys_footprint_mb(), dm_guest_in_files());
    ss_mem_snap_t mem;
    memset(&mem, 0, sizeof mem);
    if (ok) ok = ss_mem_capture(&mem, chunks_tmp[0] ? chunks_tmp : NULL);
    LOG("savestate: post-mem ok=%d spans=%d raw=%.1f MB comp=%.1f MB fp=%.0f MB", ok, mem.n_spans, (double)mem.total_raw / 1048576.0, (double)mem.total_comp / 1048576.0, ss_phys_footprint_mb());

    uint32_t gpu_tex = 0; uint64_t gpu_raw = 0, gpu_comp = 0;
    dm_ss_gpu_t *gpu = ok ? dm_nvn_ss_capture(&gpu_tex, &gpu_raw, &gpu_comp) : NULL;
    LOG("savestate: post-gpu tex=%u raw=%.1f MB comp=%.1f MB fp=%.0f MB", gpu_tex, (double)gpu_raw / 1048576.0, (double)gpu_comp / 1048576.0, ss_phys_footprint_mb());

    uint8_t *fs_state = NULL; size_t fs_state_len = 0;
    if (ok) dm_fs_ss_save_state(&fs_state, &fs_state_len);

    uint8_t *audio_state = NULL; size_t audio_state_len = 0;
    if (ok) dm_audio_ss_save(&audio_state, &audio_state_len);

    uint64_t audren_h0 = 0, audren_h1 = 0; int audren_open = 0;
    dm_audren_ss_save(&audren_h0, &audren_h1, &audren_open);
    uint64_t vi_vsync_ev = dm_vi_ss_get_vsync();

    if (ok) dm_fs_ss_save(dir);

    tpath[0] = 0;
    if (ok) {
        if (rgba_thumb && thumb_w > 0 && thumb_h > 0) {
            snprintf(tpath, sizeof tpath, "%s/thumb.ppm", dir);
            write_ppm_thumb(tpath, rgba_thumb, thumb_w, thumb_h);
        } else {
            snprintf(tpath, sizeof tpath, "%s/thumb.jpg", dir);
            if (!dm_nvn_ss_capture_thumb(tpath)) tpath[0] = 0;
        }
    }

    uint8_t exe_uuid[16];
    uintptr_t img_lo = 0, img_hi = 0;
    ss_get_exe_info(exe_uuid, &img_lo, &img_hi);

    // 4. Resume guest threads, audio, & clock right away
    dm_thr_ss_resume_world();
    dm_audren_ss_pause(0);
    dm_audio_ss_pause(0);
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);

    if (!ok) {
        dm_svc_ss_free(&svc);
        dm_thr_ss_free_world(&world);
        ss_mem_free(&mem);
        dm_nvn_ss_free(gpu);
        free(caller_host_stack);
        free(fs_state);
        free(audio_state);
        return 0;
    }

    // 5. Commit slot into live table, persist state.bin atomically to disk, and write meta.json
    pthread_mutex_lock(&g_ss_mu);
    ss_slot_t *dst = &g_slots[slot];
    dst->has_disk_state = 0;
    ss_slot_clear_ram(dst);
    dst->occupied = 1;
    dst->live_in_ram = 1;
    dst->loaded_from_disk = 0;
    memcpy(dst->exe_uuid, exe_uuid, 16);
    dst->saved_as_base = (uint64_t)dm_svc_as_base();
    dst->saved_as_size = (uint64_t)dm_svc_as_size();
    dst->saved_main_stack_base = (uint64_t)dm_svc_main_stack_base();
    dst->saved_tls_arena_base = (uint64_t)dm_tls_arena_base();
    dst->saved_img_lo = (uint64_t)img_lo;
    dst->saved_img_hi = (uint64_t)img_hi;
    dst->saved_stack_guard = (uint64_t)__stack_chk_guard;
    dst->n_mods = (uint32_t)((uint32_t)g_nmod < SS_MAX_MOD ? (uint32_t)g_nmod : SS_MAX_MOD);
    memset(dst->mods, 0, sizeof dst->mods);
    for (uint32_t i = 0; i < dst->n_mods; i++) {
        strlcpy(dst->mods[i].name, g_mod[i].name, sizeof dst->mods[i].name);
        dst->mods[i].base = (uint64_t)(uintptr_t)g_mod[i].base;
        dst->mods[i].size = (uint64_t)g_mod[i].size;
    }
    dst->saved_guest_ns = saved_ns;
    dst->saved_frame = saved_frame;
    dst->caller_ctx = caller_ctx;
    dst->caller_bs_top = (uint64_t)caller_bs_top;
    dst->caller_host_stack = caller_host_stack;
    dst->caller_host_stack_len = caller_host_stack_len;
    dst->svc = svc;
    dst->world = world;
    dst->mem = mem;
    dst->gpu = gpu;
    dst->fs_state = fs_state;
    dst->fs_state_len = fs_state_len;
    dst->audio_state = audio_state;
    dst->audio_state_len = audio_state_len;
    dst->audren_h0 = audren_h0;
    dst->audren_h1 = audren_h1;
    dst->audren_open = audren_open;
    dst->vi_vsync_ev = vi_vsync_ev;

    memset(&dst->info, 0, sizeof dst->info);
    dst->info.slot = slot;
    dst->info.occupied = 1;
    dst->info.live_session = 1;
    dst->info.timestamp_unix = (uint64_t)time(NULL);
    dst->info.guest_ns = saved_ns;
    dst->info.frame_count = saved_frame;
    dst->info.raw_bytes = mem.total_raw + gpu_raw;
    dst->info.compressed_bytes = mem.total_comp + gpu_comp;
    dst->info.thread_count = (uint32_t)world.n_threads;
    dst->info.gpu_tex_count = gpu_tex;
    strlcpy(dst->info.thumb_path, tpath, sizeof dst->info.thumb_path);
    strlcpy(dst->info.title, g_ss_game_title, sizeof dst->info.title);
    if (slot == DM_SS_QUICK_SLOT) strlcpy(dst->info.label, "Quick Save", sizeof dst->info.label);
    else snprintf(dst->info.label, sizeof dst->info.label, "Slot %d", slot);

    int disk_ok = ss_write_slot_to_disk(slot, dst);
    dst->has_disk_state = disk_ok;
    dst->saved_session_id = g_ss_session_id;
    write_slot_meta(slot, &dst->info);
    if (disk_ok) {
        // Release RAM buffers immediately once persisted to disk so high-footprint games (e.g. Switch 2 / iOS)
        // never retain snapshot copies in physical RAM; subsequent loads stream straight from state.bin.
        ss_slot_clear_ram(dst);
    }
    if (slot > 0) g_ss_last_slot = slot;
    pthread_mutex_unlock(&g_ss_mu);

    double ms = (double)(now_ns() - t0) / 1e6;
    LOG("savestate: saved slot %d in %.1f ms (%.1f MB -> %.1f MB LZ4, %u threads, %u GPU textures, bigstack=%zu B, disk=%d)",
        slot, ms, (dst->info.raw_bytes) / 1048576.0, (dst->info.compressed_bytes) / 1048576.0,
        (unsigned)dst->info.thread_count, gpu_tex, caller_host_stack_len, disk_ok);
    return 1;
}

// ---- Core Load Execution (runs on dedicated host scratch stack!) ----
typedef struct {
    int slot;
    uint64_t t0;
    dm_ss_cb_t cb;
    void *user;
    dm_ss_notify_fn notify;
} ss_load_args_t;

static ss_load_args_t g_load_args;

static void ss_load_on_scratch(void *arg) {
    ss_load_args_t *a = (ss_load_args_t *)arg;
    int slot = a->slot;

    // 1. Freeze guest clock, pause audio/audren, and drain GPU cleanly
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 1);
    dm_audio_ss_pause(1);
    dm_audren_ss_pause(1);
    dm_nvn_ss_drain();

    // 2. Stop all current guest threads cleanly, then drain GPU a second time so no
    //    guest-submitted command buffer can race with memory or registry restore.
    if (!dm_thr_ss_stop_world(NULL)) {
        dm_audren_ss_pause(0);
        dm_audio_ss_pause(0);
        guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);
        if (a->cb) a->cb(slot, 1, 0, "Could not pause guest threads", a->user);
        if (a->notify) a->notify(slot, 1, 0, "Load failed");
        die("savestate: stop-the-world failed on load");
    }
    dm_nvn_ss_drain();

    pthread_mutex_lock(&g_ss_mu);
    const ss_slot_t *s = &g_slots[slot];
    int is_cold_boot = s->loaded_from_disk;

    uint8_t cur_uuid[16];
    uintptr_t cur_img_lo = 0, cur_img_hi = 0;
    ss_get_exe_info(cur_uuid, &cur_img_lo, &cur_img_hi);
    int64_t img_delta = (s->saved_img_lo && cur_img_lo) ? (int64_t)cur_img_lo - (int64_t)s->saved_img_lo : 0;

    dm_cpu_ctx_t target_ctx = s->caller_ctx;
    uint64_t saved_ns = s->saved_guest_ns;
    uint64_t saved_frame = s->saved_frame;
    char dir[1200];
    slot_dir_path(slot, dir, sizeof dir);

    // 3. Restore SVC mappings & guest RAM IN-PLACE (with dm_guest_write_prepare & ASLR relocation)
    int ok = dm_svc_ss_restore(&s->svc);
    if (ok) ok = ss_mem_restore(&s->mem, &s->world, s->saved_img_lo, s->saved_img_hi, img_delta, s->saved_stack_guard);
    if (ok && is_cold_boot) loader_reapply_host_relocs();

    // 4. Restore guest monotonic clock, FS mounts, APFS save dir, and open FileHandle fds
    if (ok) {
        dm_clock_ss_restore(saved_ns, saved_frame);
        dm_fs_ss_restore_mounts(s->fs_state, s->fs_state_len);
        dm_fs_ss_restore(dir);
        dm_fs_ss_restore_fds(s->fs_state, s->fs_state_len);
    }

    // 5. Restore NVN / Metal GPU registries & VRAM render targets
    if (ok && s->gpu) ok = dm_nvn_ss_restore(s->gpu, is_cold_boot, s->saved_img_lo, s->saved_img_hi, img_delta);

    // 6. Reconcile guest threads & Horizon kernel handles/events, then VI vsync & audio/audren
    if (ok) {
        ok = dm_thr_ss_restore_world(&s->world, s->saved_img_lo, s->saved_img_hi, img_delta);
        if (s->vi_vsync_ev) dm_vi_ss_set_vsync(s->vi_vsync_ev);
        if (s->audio_state && s->audio_state_len) dm_audio_ss_restore(s->audio_state, s->audio_state_len);
        dm_audren_ss_restore(s->audren_h0, s->audren_h1, s->audren_open);
    }

    // 7. Restore caller's host bigstack slice (with bigstack delta, ASLR slide, & stack canary fixup!)
    if (ok && s->caller_host_stack && s->caller_host_stack_len > 0 && s->caller_bs_top) {
        uintptr_t cur_bs_top = dm_bigstack_current_top();
        if (!cur_bs_top) cur_bs_top = dm_bigstack_ensure();
        if (cur_bs_top) {
            int64_t bs_delta = (int64_t)cur_bs_top - (int64_t)s->caller_bs_top;
            uintptr_t dst_sp = (uintptr_t)((int64_t)s->caller_ctx.sp + bs_delta);
            memcpy((void *)dst_sp, s->caller_host_stack, s->caller_host_stack_len);

            uint64_t cur_guard = (uint64_t)__stack_chk_guard;
            uint64_t saved_guard = s->saved_stack_guard;
            uint64_t *words = (uint64_t *)dst_sp;
            size_t nwords = s->caller_host_stack_len / sizeof(uint64_t);
            for (size_t i = 0; i < nwords; i++) {
                uint64_t w = words[i];
                if (bs_delta && w >= s->caller_ctx.sp && w <= s->caller_bs_top) {
                    words[i] = w + (uint64_t)bs_delta;
                } else if (img_delta && w >= s->saved_img_lo && w < s->saved_img_hi) {
                    words[i] = w + (uint64_t)img_delta;
                } else if (saved_guard && saved_guard != cur_guard && w == saved_guard) {
                    words[i] = cur_guard;
                }
            }
            target_ctx.sp = dst_sp;
            for (int i = 0; i < 31; i++) {
                uint64_t v = target_ctx.x[i];
                if (bs_delta && v >= s->caller_ctx.sp && v <= s->caller_bs_top) target_ctx.x[i] = v + (uint64_t)bs_delta;
                else if (img_delta && v >= s->saved_img_lo && v < s->saved_img_hi) target_ctx.x[i] = v + (uint64_t)img_delta;
            }
        }
    } else if (ok && img_delta) {
        for (int i = 0; i < 31; i++) {
            uint64_t v = target_ctx.x[i];
            if (v >= s->saved_img_lo && v < s->saved_img_hi) target_ctx.x[i] = v + (uint64_t)img_delta;
        }
    }
    if (ok && img_delta && target_ctx.pc >= s->saved_img_lo && target_ctx.pc < s->saved_img_hi) {
        target_ctx.pc += (uint64_t)img_delta;
    }
    if (g_slots[slot].has_disk_state) ss_slot_clear_ram(&g_slots[slot]);
    pthread_mutex_unlock(&g_ss_mu);

    // 8. Resume all guest threads, audio/audren, & unfreeze clock
    dm_thr_ss_resume_world();
    dm_audren_ss_pause(0);
    dm_audio_ss_pause(0);
    guest_clock_freeze_for(DM_CLOCK_SAVESTATE, 0);

    double ms = (double)(now_ns() - a->t0) / 1e6;
    char msg[128];
    if (slot == DM_SS_QUICK_SLOT) snprintf(msg, sizeof msg, "Resumed Quick Save (%.0f ms)", ms);
    else snprintf(msg, sizeof msg, "Resumed Slot %d (%.0f ms)", slot, ms);
    LOG("savestate: %s (ok=%d, cold=%d, img_delta=%#llx)", msg, ok, is_cold_boot, (unsigned long long)img_delta);

    if (a->cb) a->cb(slot, 1, ok, msg, a->user);
    if (a->notify) a->notify(slot, 1, ok, msg);

    // 9. Restore caller's TSD slots & teleport directly into saved caller_ctx!
    pthread_setspecific(g_key18, (void *)(uintptr_t)target_ctx.x18_slot);
    pthread_setspecific(g_keytls, (void *)(uintptr_t)target_ctx.tls_slot);
    pthread_setspecific(g_keytlr, (void *)(uintptr_t)target_ctx.tlr_slot);
    dm_tls_ss_adopt_current((uintptr_t)target_ctx.tls_slot, (uintptr_t)target_ctx.tlr_slot);
    dm_ctx_restore(&target_ctx);
}

static int ss_prepare_slot_for_load(int slot, char *err_out, size_t err_n) {
    pthread_mutex_lock(&g_ss_mu);
    int occ = g_slots[slot].occupied;
    int in_ram = g_slots[slot].live_in_ram;
    int on_disk = g_slots[slot].has_disk_state;
    pthread_mutex_unlock(&g_ss_mu);
    if (!occ) {
        if (err_out) snprintf(err_out, err_n, "Slot is empty");
        return 0;
    }
    if (!in_ram) {
        if (!on_disk) {
            if (err_out) snprintf(err_out, err_n, "Slot is from an older build");
            return 0;
        }
        if (!ss_load_slot_from_disk(slot, err_out, err_n)) return 0;
    }
    return 1;
}

int dm_ss_load_now(int slot) {
    ss_ensure_init();
    if (slot < 0 || slot > DM_SS_MAX_SLOTS) return 0;
    char err[128];
    if (!ss_prepare_slot_for_load(slot, err, sizeof err)) return 0;
    pthread_mutex_lock(&g_ss_mu);
    if (!g_ss_scratch_stack) g_ss_scratch_stack = malloc(SS_SCRATCH_STACK_SIZE);
    g_load_args = (ss_load_args_t){
        .slot = slot,
        .t0 = now_ns(),
        .cb = NULL,
        .user = NULL,
        .notify = g_ss_notify,
    };
    uint8_t *top = g_ss_scratch_stack + SS_SCRATCH_STACK_SIZE - 64;
    pthread_mutex_unlock(&g_ss_mu);
    dm_stack_call(top, ss_load_on_scratch, &g_load_args);
}

// Optional automated test harness driven by environment variables (off unless set):
//   DM_SS_AUTOSAVE_FRAME=N   trigger save to slot 1 on host present tick N
//   DM_SS_AUTOLOAD_FRAME=M   trigger load from slot 1 on host present tick M
//   DM_SS_EXIT_TICK=K        cleanly exit(0) on host present tick K
static _Atomic uint64_t g_ss_host_ticks;
static void ss_autotest_tick(void) {
    static int inited;
    static uint64_t save_at, load_at, exit_at;
    if (!inited) {
        inited = 1;
        const char *es = getenv("DM_SS_AUTOSAVE_FRAME");
        const char *el = getenv("DM_SS_AUTOLOAD_FRAME");
        const char *ex = getenv("DM_SS_EXIT_TICK");
        save_at = es ? strtoull(es, NULL, 10) : 0;
        load_at = el ? strtoull(el, NULL, 10) : 0;
        exit_at = ex ? strtoull(ex, NULL, 10) : 0;
    }
    if (!save_at && !load_at && !exit_at) return;
    uint64_t t = atomic_fetch_add(&g_ss_host_ticks, 1) + 1;
    if (save_at && t == save_at) {
        LOG("savestate autotest: requesting save slot 1 at host tick %llu", (unsigned long long)t);
        dm_ss_request_save(1, NULL, NULL);
    } else if (load_at && t == load_at) {
        LOG("savestate autotest: requesting load slot 1 at host tick %llu", (unsigned long long)t);
        dm_ss_request_load(1, NULL, NULL);
    } else if (exit_at && t == exit_at) {
        LOG("savestate autotest: PASS reached host tick %llu without crash", (unsigned long long)t);
        _exit(0);
    }
}

// Present-boundary safepoint called from hle_nvn.c (nvnQueuePresentTexture).
__attribute__((no_stack_protector))
void dm_ss_present_safepoint(void) {
    ss_autotest_tick();
    int kind = atomic_load_explicit(&g_ss_req_kind, memory_order_acquire);
    if (!kind) return;

    pthread_mutex_lock(&g_ss_mu);
    kind = atomic_exchange(&g_ss_req_kind, 0);
    int slot = g_ss_req_slot;
    dm_ss_cb_t cb = g_ss_req_cb;
    void *user = g_ss_req_user;
    dm_ss_notify_fn notify = g_ss_notify;
    g_ss_req_cb = NULL;
    g_ss_req_user = NULL;
    pthread_mutex_unlock(&g_ss_mu);

    if (kind == 1) {
        int rc = dm_ss_save_now(slot, NULL, 0, 0);
        if (rc == 2) return;   // teleported back from a future load_now(); already notified
        int ok = (rc == 1);
        char msg[128];
        if (ok) {
            if (slot == DM_SS_QUICK_SLOT) snprintf(msg, sizeof msg, "Quick State Saved");
            else snprintf(msg, sizeof msg, "Saved to Slot %d", slot);
        } else {
            snprintf(msg, sizeof msg, "Could not save state");
        }
        if (cb) cb(slot, 0, ok, msg, user);
        if (notify) notify(slot, 0, ok, msg);
    } else if (kind == 2) {
        char err[128] = "Slot unavailable";
        if (!ss_prepare_slot_for_load(slot, err, sizeof err)) {
            if (cb) cb(slot, 1, 0, err, user);
            if (notify) notify(slot, 1, 0, err);
            return;
        }
        pthread_mutex_lock(&g_ss_mu);
        if (!g_ss_scratch_stack) g_ss_scratch_stack = malloc(SS_SCRATCH_STACK_SIZE);
        g_load_args = (ss_load_args_t){
            .slot = slot,
            .t0 = now_ns(),
            .cb = cb,
            .user = user,
            .notify = notify,
        };
        uint8_t *top = g_ss_scratch_stack + SS_SCRATCH_STACK_SIZE - 64;
        pthread_mutex_unlock(&g_ss_mu);
        dm_stack_call(top, ss_load_on_scratch, &g_load_args);
    }
}

// ---- Gamepad navigation & controller toggle shortcut (ZL + ZR + Minus) ----
__attribute__((weak)) void dm_input_hold(int on) { (void)on; }
__attribute__((weak)) void dm_input_peek(uint64_t *buttons, int32_t axes[4]) {
    if (buttons) *buttons = 0;
    if (axes) axes[0] = axes[1] = axes[2] = axes[3] = 0;
}

static _Atomic uintptr_t g_ss_toggle_cb;
static _Atomic int g_ss_combo_held;
static _Atomic uint64_t g_ss_combo_last_ns;

void dm_ss_input_hold(int on) {
    dm_input_hold(on);
}

void dm_ss_input_peek(uint64_t *buttons, int32_t axes[4]) {
    dm_input_peek(buttons, axes);
}

void dm_ss_register_toggle_cb(void (*cb)(void)) {
    atomic_store(&g_ss_toggle_cb, (uintptr_t)cb);
}

void dm_ss_check_pad_shortcut(uint64_t raw_buttons) {
    // ZL (1<<8) + ZR (1<<9) + Minus (1<<11)
    const uint64_t combo = (1ull << 8) | (1ull << 9) | (1ull << 11);
    int down = ((raw_buttons & combo) == combo);
    int prev = atomic_exchange(&g_ss_combo_held, down);
    if (down && !prev) {
        uint64_t t = now_ns();
        uint64_t last = atomic_load(&g_ss_combo_last_ns);
        if (t - last < 250000000ull) return;
        atomic_store(&g_ss_combo_last_ns, t);
        void (*cb)(void) = (void (*)(void))atomic_load(&g_ss_toggle_cb);
        if (cb) cb();
    }
}
