// SPDX-License-Identifier: GPL-3.0-or-later
// Mapple Metal - Gallium back-end: command execution on the GPU queue (render passes, draws, dispatches, blits,
// fences). See vmg.h.
#include <time.h>
#include <mach/mach_time.h>
#include "vmg_internal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "util/hash_table.h"
#include "util/u_inlines.h"
#include "util/u_math.h"
#include "util/os_time.h"
#include "util/u_surface.h"
#include "util/u_gen_mipmap.h"
#include "util/u_blitter.h"
#include "util/u_sampler.h"
#include "util/u_simple_shaders.h"
#include "nir_builder.h"
#include "util/format/u_format.h"
#define XXH_INLINE_ALL
#include "util/xxhash.h"
#include "compiler/shader_enums.h"
#include <IOSurface/IOSurfaceRef.h>
#include "panfrost/pan_fence.h"   // vmg_surface_promise_resolve (Panfrost only)

static mesa_shader_stage gl_stage(enum vmg_stage s)
{
    return s == VMG_VERTEX ? MESA_SHADER_VERTEX : s == VMG_FRAGMENT ? MESA_SHADER_FRAGMENT : MESA_SHADER_COMPUTE;
}

// ---- IOSurface/buffer copies (when the driver cannot alias the memory) -------------------------------------------------

static bool copy_in_allowed(vmg_device *dev, vmg_texture *t);

// Rotated textures (MTLTextureDescriptor rotation, quarter turns): where texel (x, y) of a w x h texture lies in the
// surface, as an M4 stores it (tests/rotation.m compares ours with it).
static size_t rotated_offset(unsigned rotation, uint32_t x, uint32_t y, uint32_t w, uint32_t h, size_t bpr, unsigned bs)
{
    switch (rotation & 3) {
    case 1: return (size_t)x * bpr + (size_t)(h - 1 - y) * bs;
    case 2: return (size_t)(h - 1 - y) * bpr + (size_t)(w - 1 - x) * bs;
    case 3: return (size_t)(w - 1 - x) * bpr + (size_t)y * bs;
    }
    return (size_t)y * bpr + (size_t)x * bs;
}

static uint64_t g_rotated_gpu, g_rotated_cpu;

void vmg_rotation_counters(uint64_t *gpu, uint64_t *cpu)
{
    *gpu = __atomic_load_n(&g_rotated_gpu, __ATOMIC_RELAXED);
    *cpu = __atomic_load_n(&g_rotated_cpu, __ATOMIC_RELAXED);
}

// Fallback when the surface could not be imported: turned by the CPU in 32x32 blocks (a full landscape frame per copy).
static void rotated_copy(vmg_device *dev, vmg_texture *t, uint8_t *base, size_t bpr, bool to_texture)
{
    __atomic_fetch_add(&g_rotated_cpu, 1, __ATOMIC_RELAXED);
    uint32_t w = t->res->width0, h = t->res->height0;
    unsigned bs = util_format_get_blocksize(t->res->format);
    struct pipe_box box;
    u_box_2d(0, 0, (int)w, (int)h, &box);
    struct pipe_transfer *x = NULL;
    uint8_t *m = dev->pipe->texture_map(dev->pipe, t->res, 0, to_texture ? PIPE_MAP_WRITE | PIPE_MAP_DISCARD_RANGE : PIPE_MAP_READ,
                                        &box, &x);
    if (!m) return;
    for (uint32_t y0 = 0; y0 < h; y0 += 32)
        for (uint32_t x0 = 0; x0 < w; x0 += 32)
            for (uint32_t y = y0; y < MIN2(y0 + 32, h); y++)
                for (uint32_t i = x0; i < MIN2(x0 + 32, w); i++) {
                    uint8_t *tex = m + y * x->stride + i * bs, *surf = base + rotated_offset(t->desc.rotation, i, y, w, h, bpr, bs);
                    if (to_texture) memcpy(tex, surf, bs);
                    else memcpy(surf, tex, bs);
                }
    dev->pipe->texture_unmap(dev->pipe, x);
}

// Pixel (x, y) of the destination fetches the source texel rotated_offset puts it at for k quarter turns (Gallium's blit
// cannot transpose). A folded surface (fold > 1: fold rows of row_px texels as one texture row) is unfolded on the
// destination side and folded again on the source side; a folded source's size (mx + 1, my + 1) is given, else read.
struct vmg_turn_fs {
    unsigned k, fold_src, fold_dst, row_px, mx, my;
    void *cso;
    struct vmg_turn_fs *next;
};

static void *turn_fs_create(vmg_device *dev, const struct vmg_turn_fs *key)
{
    nir_builder b = nir_builder_init_simple_shader(MESA_SHADER_FRAGMENT, dev->screen->nir_options[MESA_SHADER_FRAGMENT], "vmg_rotate_fs");
    nir_shader *s = b.shader;
    s->info.fs.origin_upper_left = true;
    nir_variable *src = nir_variable_create(s, nir_var_uniform, glsl_texture_type(GLSL_SAMPLER_DIM_2D, false, GLSL_TYPE_FLOAT), "src");
    src->data.binding = 0;
    s->info.num_textures = 1;
    nir_variable *out = nir_variable_create(s, nir_var_shader_out, glsl_vec4_type(), "color");
    out->data.location = FRAG_RESULT_DATA0;
    nir_def *p = nir_f2i32(&b, nir_trim_vector(&b, nir_load_frag_coord(&b), 2));
    nir_def *x = nir_channel(&b, p, 0), *y = nir_channel(&b, p, 1);
    if (key->fold_dst > 1) {
        nir_def *u = x;
        x = nir_umod_imm(&b, u, key->row_px);
        y = nir_iadd(&b, nir_imul_imm(&b, y, key->fold_dst), nir_udiv_imm(&b, u, key->row_px));
    }
    nir_def *mx, *my;
    if (key->fold_src > 1) {
        mx = nir_imm_int(&b, (int)key->mx);
        my = nir_imm_int(&b, (int)key->my);
    } else {
        nir_def *m = nir_iadd_imm(&b, nir_txs(&b, .texture_index = 0, .dim = GLSL_SAMPLER_DIM_2D, .dest_type = nir_type_int32), -1);
        mx = nir_channel(&b, m, 0);
        my = nir_channel(&b, m, 1);
    }
    nir_def *cx = key->k == 0 ? x : key->k == 1 ? nir_isub(&b, mx, y) : key->k == 2 ? nir_isub(&b, mx, x) : y;
    nir_def *cy = key->k == 0 ? y : key->k == 1 ? x : key->k == 2 ? nir_isub(&b, my, y) : nir_isub(&b, my, x);
    // the row padding and the rows past the surface's end of a folded destination
    cx = nir_imin(&b, nir_imax(&b, cx, nir_imm_int(&b, 0)), mx);
    cy = nir_imin(&b, nir_imax(&b, cy, nir_imm_int(&b, 0)), my);
    if (key->fold_src > 1) {
        cx = nir_iadd(&b, cx, nir_imul_imm(&b, nir_umod_imm(&b, cy, key->fold_src), key->row_px));
        cy = nir_udiv_imm(&b, cy, key->fold_src);
    }
    nir_store_var(&b, out, nir_txf(&b, nir_vec2(&b, cx, cy), .texture_index = 0, .dim = GLSL_SAMPLER_DIM_2D, .dest_type = nir_type_float32), 0xf);
    // As vmg_shader_create: the position as an input where the driver does not take it as a system value (llvmpipe).
    nir_lower_sysvals_to_varyings_options sv = { .frag_coord = !dev->screen->caps.fs_position_is_sysval };
    NIR_PASS(_, s, nir_lower_sysvals_to_varyings, &sv);
    nir_shader_gather_info(s, nir_shader_get_entrypoint(s));
    BITSET_SET(s->info.textures_used, 0);
    if (dev->screen->finalize_nir) dev->screen->finalize_nir(dev->screen, s, true);
    nir_assign_io_var_locations(s, nir_var_shader_in);
    nir_assign_io_var_locations(s, nir_var_shader_out);
    struct pipe_shader_state state = { .type = PIPE_SHADER_IR_NIR, .ir.nir = s };
    return dev->pipe->create_fs_state(dev->pipe, &state);
}

static void *turn_fs(vmg_device *dev, const struct vmg_turn_fs *key)
{
    struct vmg_turn_fs *e;
    for (e = dev->turn_fs; e; e = e->next)
        if (e->k == key->k && e->fold_src == key->fold_src && e->fold_dst == key->fold_dst && e->row_px == key->row_px &&
            e->mx == key->mx && e->my == key->my)
            return e->cso;
    e = malloc(sizeof *e);
    *e = *key;
    e->cso = turn_fs_create(dev, key);
    e->next = dev->turn_fs;
    dev->turn_fs = e;
    return e->cso;
}

void vmg_turn_shaders_destroy(vmg_device *dev)
{
    for (struct vmg_turn_fs *e = dev->turn_fs, *n; e; e = n) {
        n = e->next;
        if (e->cso) dev->pipe->delete_fs_state(dev->pipe, e->cso);
        free(e);
    }
    dev->turn_fs = NULL;
}

// One draw turns the landscape texture into the surface (or the surface into it), in GPU order. The encoder's state is
// saved and restored around it (it may come in the middle of a pass); false (logged once): copy on the CPU.
static bool rotate_on_gpu(vmg_device *dev, vmg_texture *t, bool to_texture)
{
    struct pipe_context *pipe = dev->pipe;
    if (!dev->blitter && !dev->rotate_failed) {
        dev->blitter = util_blitter_create(pipe);
        enum tgsi_semantic pos = TGSI_SEMANTIC_POSITION;
        unsigned index = 0;
        dev->rotate_vs = util_make_vertex_passthrough_shader(pipe, 1, &pos, &index, false);
        dev->rotate_failed = !dev->blitter || !dev->rotate_vs;
        if (dev->rotate_failed) fprintf(stderr, "vmg: rotated textures: no GPU pass (blitter or shaders), turned on the CPU\n");
    }
    if (dev->rotate_failed) return false;
    unsigned fold = t->surface_fold > 1 ? t->surface_fold : 1;
    struct vmg_turn_fs key = {
        .k = to_texture ? t->desc.rotation & 3 : (4 - t->desc.rotation) & 3,
        .fold_src = to_texture ? fold : 1, .fold_dst = to_texture ? 1 : fold, .row_px = fold > 1 ? t->surface_row_px : 0,
    };
    if (key.fold_src > 1) {   // the surface's size, as the texture turned
        key.mx = (t->desc.rotation & 1 ? t->res->height0 : t->res->width0) - 1;
        key.my = (t->desc.rotation & 1 ? t->res->width0 : t->res->height0) - 1;
    }
    void *fs = turn_fs(dev, &key);
    if (!fs) return false;
    struct pipe_resource *src = to_texture ? t->surface_res : t->res, *dst = to_texture ? t->res : t->surface_res;
    enum pipe_format format = util_format_linear(t->res->format);
    struct pipe_sampler_view tmpl;
    u_sampler_view_default_template(&tmpl, src, format);
    struct pipe_sampler_view *view = pipe->create_sampler_view(pipe, src, &tmpl);
    if (!view) return false;
    struct pipe_surface surf;
    memset(&surf, 0, sizeof surf);
    surf.texture = dst;
    surf.format = format;
    struct blitter_context *bl = dev->blitter;
    vmg_render_pipeline *p = dev->pipeline;
    util_blitter_save_vertex_elements(bl, p ? p->velems : dev->velems_empty);
    util_blitter_save_vertex_shader(bl, p && p->desc.vertex ? p->desc.vertex->cso : NULL);
    util_blitter_save_geometry_shader(bl, NULL);
    util_blitter_save_tessctrl_shader(bl, NULL);
    util_blitter_save_tesseval_shader(bl, NULL);
    util_blitter_save_so_targets(bl, 0, NULL, MESA_PRIM_POINTS);
    util_blitter_save_rasterizer(bl, dev->raster_cso);
    util_blitter_save_fragment_shader(bl, p ? (p->fs_variant ? p->fs_variant : p->desc.fragment ? p->desc.fragment->cso : dev->fs_empty)
                                            : dev->fs_empty);
    util_blitter_save_blend(bl, p ? p->blend : dev->blend_default);
    util_blitter_save_depth_stencil_alpha(bl, dev->dsa ? dev->dsa->cso : dev->dsa_default);
    util_blitter_save_stencil_ref(bl, &dev->stencil_ref);
    util_blitter_save_sample_mask(bl, 0xffffffff, 1);
    util_blitter_save_viewport(bl, &dev->viewport);
    util_blitter_save_framebuffer(bl, &dev->fb);
    pipe->set_sampler_views(pipe, MESA_SHADER_FRAGMENT, 0, 1, 0, &view);
    pipe->bind_sampler_states(pipe, MESA_SHADER_FRAGMENT, 0, 1, &dev->sampler_default);
    util_blitter_custom_shader(bl, &surf, dst->width0, dst->height0, dev->rotate_vs, fs);
    // Unbound before the view goes; the next draw binds its own textures.
    pipe->set_sampler_views(pipe, MESA_SHADER_FRAGMENT, 0, 0, 1, NULL);
    if (pipe->sampler_view_release) pipe->sampler_view_release(pipe, view);
    else pipe_sampler_view_reference(&view, NULL);
    dev->stats.blits++;
    __atomic_fetch_add(&g_rotated_gpu, 1, __ATOMIC_RELAXED);
    return true;
}

// The chroma of luma texel x, as the M4 interpolates it: linear at the texel's centre (chroma texel (2x - 1) / 4,
// weights 3/4 and 1/4), edges clamped, rounded to 8 bits once.
static void chroma_taps(uint32_t x, uint32_t n, uint32_t *a, uint32_t *b, uint32_t *wa)
{
    int32_t i = x & 1 ? (int32_t)(x >> 1) : (int32_t)(x >> 1) - 1;
    *wa = x & 1 ? 3 : 1;
    *a = (uint32_t)CLAMP(i, 0, (int32_t)n - 1);
    *b = (uint32_t)CLAMP(i + 1, 0, (int32_t)n - 1);
}

// BGR10_XR surfaces: packed texels there, half floats in the texture.
static void xr_copy(vmg_device *dev, vmg_texture *t, uint8_t *base, size_t bpr, bool to_texture)
{
    uint32_t w = t->res->width0, h = t->res->height0;
    struct pipe_box box;
    u_box_2d(0, 0, (int)w, (int)h, &box);
    if (to_texture) {
        uint16_t *tmp = malloc((size_t)w * h * 8);
        if (!tmp) return;
        for (uint32_t y = 0; y < h; y++)
            for (uint32_t x = 0; x < w; x++) {
                uint32_t p;
                memcpy(&p, base + y * bpr + x * 4, 4);
                vmg_xr_unpack(t, p, tmp + 4 * ((size_t)y * w + x));
            }
        dev->pipe->texture_subdata(dev->pipe, t->res, 0, PIPE_MAP_WRITE, &box, tmp, w * 8, 0);
        free(tmp);
        return;
    }
    struct pipe_transfer *x = NULL;
    uint8_t *m = dev->pipe->texture_map(dev->pipe, t->res, 0, PIPE_MAP_READ, &box, &x);
    if (!m) return;
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t i = 0; i < w; i++) {
            uint16_t px[4];
            memcpy(px, m + y * x->stride + i * 8, 8);
            uint32_t p = vmg_xr_pack(t, px);
            memcpy(base + y * bpr + i * 4, &p, 4);
        }
    dev->pipe->texture_unmap(dev->pipe, x);
}

bool vmg_safe_alloc_on(void)
{
    static int on = -1;
    if (on < 0) on = getenv("VMG_SAFE_ALLOC") && atoi(getenv("VMG_SAFE_ALLOC")) > 0;
    return on;
}

bool vmg_ycbcr_txn_on(void)
{
    static int on = -1;
    if (on < 0) on = getenv("VMG_YCBCR_TXN") && atoi(getenv("VMG_YCBCR_TXN")) > 0;
    return on;
}

// Unset: the pool without a cap. VMG_YCBCR_BUDGET_MB=0: no pool, one copy per texture for its whole life.
uint64_t vmg_ycbcr_budget(void)
{
    static int64_t mb = -2;
    if (mb == -2) mb = getenv("VMG_YCBCR_BUDGET_MB") ? MAX2(atoll(getenv("VMG_YCBCR_BUDGET_MB")), 0) : -1;
    return mb < 0 ? UINT64_MAX : (uint64_t)mb << 20;
}

// texture_subdata that says whether it wrote: Gallium's returns nothing, and a refused staging texture or BO leaves the
// texture as it was. Checked with VMG_SAFE_ALLOC or VMG_YCBCR_TXN, else texture_subdata as before.
static bool upload(vmg_device *dev, struct pipe_resource *res, const struct pipe_box *box, const void *data, unsigned stride)
{
    if (!vmg_safe_alloc_on() && !vmg_ycbcr_txn_on()) {
        dev->pipe->texture_subdata(dev->pipe, res, 0, PIPE_MAP_WRITE, box, data, stride, 0);
        return true;
    }
    struct pipe_transfer *x = NULL;
    uint8_t *m = vmg_step_fails() ? NULL
                                  : dev->pipe->texture_map(dev->pipe, res, 0, PIPE_MAP_WRITE | PIPE_MAP_DISCARD_RANGE, box, &x);
    if (!m) return false;
    util_copy_box(m, res->format, x->stride, x->layer_stride, 0, 0, 0, box->width, box->height, box->depth, data, stride, 0,
                  0, 0, 0);
    dev->pipe->texture_unmap(dev->pipe, x);
    return true;
}

// The RGBA8 copies of 4:2:0 surfaces come from a pool (of at most VMG_YCBCR_BUDGET_MB, when set) instead of one
// per texture for its whole life (a 3264x2448 camera frame is 30.5 MiB; ten live ones were the recording's refusals).
// A texture holds a copy (owner) only within the command buffer that samples it: at the flush every copy goes back to
// the pool and its texture to a 1x1 stand-in, so textures an app keeps alive (CoreVideo's texture caches keep one per
// pool buffer) hold nothing between frames. The next copy-in leases again: a copy that holds the same surface, seed and
// conversion is taken back without converting, even while the GPU still reads it; otherwise an idle copy of its size
// whose GPU work has retired (the flush's fence), then a new one within the budget, then the least recently used idle
// copy (one of another size is freed). A busy copy is never converted into; with every copy busy and the budget full,
// the copy-in waits for the oldest flush.
// Copies nobody leased for a second are freed.
static bool cvt_busy(const vmg_device *dev, const struct vmg_cvt *c) { return c->used > dev->retired; }

static void cvt_retire(vmg_device *dev, uint64_t wait_for)
{
    while (dev->retire_count) {
        bool done = dev->screen->fence_finish(dev->screen, NULL, dev->retire[0].f,
                                              dev->retire[0].n <= wait_for ? OS_TIMEOUT_INFINITE : 0);
        if (!done) break;
        dev->retired = dev->retire[0].n;
        dev->screen->fence_reference(dev->screen, &dev->retire[0].f, NULL);
        memmove(&dev->retire[0], &dev->retire[1], --dev->retire_count * sizeof dev->retire[0]);
    }
    if (!dev->retire_count) dev->retired = dev->flushes;
}

static void cvt_free(vmg_device *dev, struct vmg_cvt *c)
{
    for (struct vmg_cvt **p = &dev->cvts; *p; p = &(*p)->next)
        if (*p == c) { *p = c->next; break; }
    dev->cvt_bytes -= c->bytes;
    if (c->owner) c->owner->cvt = NULL;
    pipe_resource_reference(&c->res, NULL);
    free(c);
}

// Frees idle copies nobody owns: all of them (all = true), else until bytes more fit in the budget.
static void cvt_trim(vmg_device *dev, uint64_t bytes, bool all)
{
    for (struct vmg_cvt *c = dev->cvts, *n; c && (all || dev->cvt_bytes + bytes > vmg_ycbcr_budget()); c = n) {
        n = c->next;
        if (!c->owner && !cvt_busy(dev, c)) cvt_free(dev, c);
    }
}

static bool cvt_unlease(vmg_device *dev, struct vmg_cvt *c);

static bool cvt_holds(const struct vmg_cvt *c, const vmg_texture *t, uint32_t seed, uint32_t pf)
{
    return c->valid && c->surface_id == t->surface_id && c->seed == seed && c->mtl_format == t->mtl_format &&
           c->pixel_format == pf;
}

static struct vmg_cvt *cvt_lease(vmg_device *dev, const vmg_texture *t, uint32_t seed, uint32_t pf)
{
    enum pipe_format format = t->mtl_format == 520 ? PIPE_FORMAT_R8G8B8A8_SRGB : PIPE_FORMAT_R8G8B8A8_UNORM;
    uint32_t w = t->desc.width, h = t->desc.height;
    struct vmg_cvt *any = NULL;
    for (struct vmg_cvt *c = dev->cvts; c; c = c->next) {
        if (c->owner || c->res->width0 != w || c->res->height0 != h || c->res->format != format) continue;
        if (cvt_holds(c, t, seed, pf)) return c;
        if (!any && !cvt_busy(dev, c)) any = c;
    }
    if (any) return any;
    uint64_t bytes = (uint64_t)w * h * 4;
    cvt_trim(dev, bytes, false);
    if (dev->cvt_bytes + bytes > vmg_ycbcr_budget()) {
        struct vmg_cvt *lru = NULL;
        for (struct vmg_cvt *c = dev->cvts; c; c = c->next)
            if (c->owner != t && !cvt_busy(dev, c) && c->res->width0 == w && c->res->height0 == h && c->res->format == format &&
                (!lru || c->used < lru->used))
                lru = c;
        if (lru) return cvt_unlease(dev, lru) ? lru : NULL;
        // none of this size: idle copies of other sizes give way, least recently used first
        while (dev->cvt_bytes + bytes > vmg_ycbcr_budget()) {
            lru = NULL;
            for (struct vmg_cvt *c = dev->cvts; c; c = c->next)
                if (c->owner != t && !cvt_busy(dev, c) && (!lru || c->used < lru->used)) lru = c;
            if (!lru || !cvt_unlease(dev, lru)) return NULL;
            cvt_free(dev, lru);
        }
    }
    struct pipe_resource templ;
    memset(&templ, 0, sizeof templ);
    templ.target = PIPE_TEXTURE_2D;
    templ.format = format;
    templ.width0 = w;
    templ.height0 = (uint16_t)h;
    templ.depth0 = templ.array_size = 1;
    templ.bind = PIPE_BIND_SAMPLER_VIEW;
    struct vmg_cvt *c = vmg_step_fails() ? NULL : calloc(1, sizeof *c);
    if (!c) return NULL;
    c->res = vmg_step_fails() ? NULL : dev->screen->resource_create(dev->screen, &templ);
    if (!c->res) { free(c); return NULL; }
    c->bytes = bytes;
    c->next = dev->cvts;
    dev->cvts = c;
    dev->cvt_bytes += bytes;
    return c;
}

struct pipe_resource *vmg_cvt_stub(vmg_device *dev)
{
    if (!dev->cvt_stub) {
        struct pipe_resource templ;
        memset(&templ, 0, sizeof templ);
        templ.target = PIPE_TEXTURE_2D;
        templ.format = PIPE_FORMAT_R8G8B8A8_UNORM;
        templ.width0 = templ.height0 = templ.depth0 = templ.array_size = 1;
        templ.bind = PIPE_BIND_SAMPLER_VIEW;
        dev->cvt_stub = vmg_step_fails() ? NULL : dev->screen->resource_create(dev->screen, &templ);
        if (dev->cvt_stub) {   // transparent black, as an unbound texture reads
            static const uint32_t zero = 0;
            struct pipe_box box;
            u_box_2d(0, 0, 1, 1, &box);
            dev->pipe->texture_subdata(dev->pipe, dev->cvt_stub, 0, PIPE_MAP_WRITE, &box, &zero, 4, 0);
        }
    }
    return dev->cvt_stub;
}

// Takes c from its texture, which keeps the 1x1 stand-in until its next copy-in leases again.
static bool cvt_unlease(vmg_device *dev, struct vmg_cvt *c)
{
    vmg_texture *o = c->owner;
    if (!o) return true;
    if (!vmg_cvt_stub(dev)) return false;
    if (o->view) {
        if (dev->pipe->sampler_view_release) dev->pipe->sampler_view_release(dev->pipe, o->view);
        else pipe_sampler_view_reference(&o->view, NULL);
        o->view = NULL;
    }
    pipe_resource_reference(&o->res, dev->cvt_stub);
    o->cvt = NULL;
    o->copy_epoch = 0;
    c->owner = NULL;
    return true;
}

bool vmg_texture_pooled_ready(vmg_device *dev, vmg_texture *t)
{
    return !t || !t->ycbcr || !vmg_ycbcr_budget() || vmg_texture_sync(dev, t, true);
}

void vmg_cvt_release(vmg_device *dev, vmg_texture *t)
{
    if (!t->cvt) return;
    t->cvt->owner = NULL;
    t->cvt = NULL;
}

void vmg_cvt_destroy(vmg_device *dev)
{
    cvt_retire(dev, UINT64_MAX);
    while (dev->cvts) cvt_free(dev, dev->cvts);
    pipe_resource_reference(&dev->cvt_stub, NULL);
}

static bool ycbcr_copy_in(vmg_device *dev, vmg_texture *t);

// The pool's copy-in (vmg_texture_sync): the texture's copy as it should be for this use, converted if it is not.
static bool cvt_sync(vmg_device *dev, vmg_texture *t)
{
    IOSurfaceRef s = (IOSurfaceRef)t->surface;
    struct vmg_cvt *c = t->cvt;
    if (c && t->copy_epoch == dev->copy_epoch) {   // already checked in this command buffer
        c->used = dev->flushes + 1;
        return true;
    }
    uint32_t seed = IOSurfaceGetSeed(s), pf = IOSurfaceGetPixelFormat(s);
    cvt_retire(dev, 0);
    if (!c || (!cvt_holds(c, t, seed, pf) && cvt_busy(dev, c))) {
        struct vmg_cvt *n = cvt_lease(dev, t, seed, pf);
        if (!n && !c) {
            uint64_t oldest = 0;
            for (struct vmg_cvt *b = dev->cvts; b; b = b->next)
                if (!b->owner && cvt_busy(dev, b) && (!oldest || b->used < oldest)) oldest = b->used;
            if (oldest && oldest <= dev->flushes) {
                cvt_retire(dev, oldest);
                n = cvt_lease(dev, t, seed, pf);
            }
        }
        if (n) {
            vmg_cvt_release(dev, t);
            n->owner = t;
            t->cvt = c = n;
            pipe_resource_reference(&t->res, n->res);
            if (t->view) {
                if (dev->pipe->sampler_view_release) dev->pipe->sampler_view_release(dev->pipe, t->view);
                else pipe_sampler_view_reference(&t->view, NULL);
                t->view = NULL;
            }
        } else if (!c) {
            return false;
        } else if (c->used <= dev->flushes) {
            cvt_retire(dev, c->used);   // no other copy fits: wait for the flush that last sampled it
        }
        // else sampled earlier in this command buffer: converted in place (Panfrost gives the batch a new BO)
    }
    c->used = dev->flushes + 1;
    dev->cvt_lease_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (cvt_holds(c, t, seed, pf)) {
        t->copy_epoch = dev->copy_epoch;
        return true;
    }
    c->valid = false;
    if (!ycbcr_copy_in(dev, t)) return false;
    t->copy_epoch = dev->copy_epoch;
    c->valid = true;
    c->surface_id = t->surface_id;
    c->seed = t->surface_seed;
    c->mtl_format = t->mtl_format;
    c->pixel_format = pf;
    return true;
}

// Format 542 (rgb444_texture): plane 0 is G, plane 1 is (B, R); alpha reads as 1 and is not stored.
static bool rgb444_copy(vmg_device *dev, vmg_texture *t, IOSurfaceRef s, bool to_texture)
{
    uint8_t *g = IOSurfaceGetBaseAddressOfPlane(s, 0), *br = IOSurfaceGetBaseAddressOfPlane(s, 1);
    size_t gbpr = IOSurfaceGetBytesPerRowOfPlane(s, 0), brbpr = IOSurfaceGetBytesPerRowOfPlane(s, 1);
    uint32_t w = t->res->width0, h = t->res->height0;
    struct pipe_box box;
    u_box_2d(0, 0, (int)w, (int)h, &box);
    if (to_texture) {
        uint8_t *m = vmg_safe_alloc_on() && vmg_step_fails() ? NULL : malloc((size_t)w * h * 4);
        if (!m) return !vmg_safe_alloc_on();
        vmg_staging_add((int64_t)w * h * 4);
        for (uint32_t y = 0; y < h; y++)
            for (uint32_t x = 0; x < w; x++) {
                uint8_t *o = m + ((size_t)y * w + x) * 4;
                const uint8_t *p = br + y * brbpr + 2 * x;
                o[0] = p[1]; o[1] = g[y * gbpr + x]; o[2] = p[0]; o[3] = 255;
            }
        bool ok = upload(dev, t->res, &box, m, w * 4);
        free(m);
        vmg_staging_add(-(int64_t)w * h * 4);
        return ok;
    }
    struct pipe_transfer *x = NULL;
    uint8_t *m = dev->pipe->texture_map(dev->pipe, t->res, 0, PIPE_MAP_READ, &box, &x);
    if (!m) return true;
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t i = 0; i < w; i++) {
            const uint8_t *px = m + y * x->stride + i * 4;
            uint8_t *p = br + y * brbpr + 2 * i;
            g[y * gbpr + i] = px[1]; p[0] = px[2]; p[1] = px[0];
        }
    dev->pipe->texture_unmap(dev->pipe, x);
    return true;
}

// ponytail: converted on the CPU at each change of the surface (seed); a GPU pass if large ones change every frame.
// VMG_YCBCR_TXN: a failed lock, staging allocation or upload leaves the texture without contents (false), never
// with a seed that says they are valid; the next use converts again.
static bool ycbcr_copy_in(vmg_device *dev, vmg_texture *t)
{
    bool txn = vmg_ycbcr_txn_on();
    IOSurfaceRef s = (IOSurfaceRef)t->surface;
    uint32_t seed = 0;
    int locked = txn && vmg_step_fails() ? -1 : IOSurfaceLock(s, kIOSurfaceLockReadOnly, &seed);
    if (txn && locked != 0) return false;
    const uint8_t *yp = IOSurfaceGetBaseAddressOfPlane(s, 0), *cp = IOSurfaceGetBaseAddressOfPlane(s, 1);
    size_t ybpr = IOSurfaceGetBytesPerRowOfPlane(s, 0), cbpr = IOSurfaceGetBytesPerRowOfPlane(s, 1);
    uint32_t cw = (uint32_t)IOSurfaceGetWidthOfPlane(s, 1), ch = (uint32_t)IOSurfaceGetHeightOfPlane(s, 1);
    bool video = IOSurfaceGetPixelFormat(s) == '420v', raw = t->mtl_format == 540;
    uint32_t w = t->res->width0, h = t->res->height0;
    // Built in cached memory, then uploaded as the other copies are (texture_subdata): byte writes straight into a
    // mapping of the texture (Panfrost's write-combined staging) took ~130 ms a 787x1705 surface.
    uint8_t *m = txn && vmg_step_fails() ? NULL : malloc((size_t)w * h * 4);
    bool ok = m != NULL;
    if (m) {
        vmg_staging_add((int64_t)w * h * 4);
        for (uint32_t j = 0; j < h; j++) {
            uint32_t r0, r1, wr;
            chroma_taps(j, ch, &r0, &r1, &wr);
            const uint8_t *c0 = cp + r0 * cbpr, *c1 = cp + r1 * cbpr, *yrow = yp + j * ybpr;
            uint8_t *o = m + (size_t)j * w * 4;
            for (uint32_t i = 0; i < w; i++, o += 4) {
                uint32_t a, b, wa;
                chroma_taps(i, cw, &a, &b, &wa);
                uint32_t wb = 4 - wa, wr1 = 4 - wr;
                uint32_t cb = (wr * (wa * c0[2 * a] + wb * c0[2 * b]) + wr1 * (wa * c1[2 * a] + wb * c1[2 * b]) + 8) >> 4;
                uint32_t cr = (wr * (wa * c0[2 * a + 1] + wb * c0[2 * b + 1]) + wr1 * (wa * c1[2 * a + 1] + wb * c1[2 * b + 1]) + 8) >> 4;
                if (raw) {
                    o[0] = (uint8_t)cr; o[1] = yrow[i]; o[2] = (uint8_t)cb; o[3] = 255;
                    continue;
                }
                // BT.601, video or full range (full: the M4's chroma is (C - 128) / 256, not / 255)
                float y = video ? 1.164383f * (yrow[i] - 16.0f) : yrow[i], k = video ? 1.0f : 255.0f / 256.0f;
                float u = k * (cb - 128.0f), v = k * (cr - 128.0f);
                float rgb[3] = { video ? y + 1.596027f * v : y + 1.402f * v,
                                 video ? y - 0.391762f * u - 0.812968f * v : y - 0.344136f * u - 0.714136f * v,
                                 video ? y + 2.017232f * u : y + 1.772f * u };
                for (int k = 0; k < 3; k++) o[k] = (uint8_t)CLAMP(rgb[k] + 0.5f, 0.0f, 255.0f);
                o[3] = 255;
            }
        }
        struct pipe_box box;
        u_box_2d(0, 0, (int)w, (int)h, &box);
        ok = upload(dev, t->res, &box, m, w * 4);
        free(m);
        vmg_staging_add(-(int64_t)w * h * 4);
    }
    IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
    if (!ok && (txn || vmg_safe_alloc_on())) return false;
    t->surface_seed = seed;
    t->surface_seed_valid = true;
    dev->stats.copy_in++;
    dev->stats.copy_in_bytes += (uint64_t)w * h * 4;
    return true;
}

// The per-stage CPU times of vmg_cb_stats: 0 when VMG_TRACE_FRAME is off.
static inline uint64_t stage_now(void)
{
    static int on = -1;
    if (on < 0) on = getenv("VMG_TRACE_FRAME") != NULL;
    return on ? mach_absolute_time() : 0;
}

static bool copy_texture_sync(vmg_device *dev, vmg_texture *t, bool to_texture);

bool vmg_texture_sync(vmg_device *dev, vmg_texture *t, bool to_texture)
{
    if (!t || !t->surface_copy || (!t->surface_id && !t->buffer)) return true;
    bool ok = t->ycbcr && to_texture && vmg_ycbcr_budget() ? cvt_sync(dev, t) : copy_texture_sync(dev, t, to_texture);
    if (!ok) {
        // no contents: the next use copies again, from the same seed if it has not moved
        t->copy_epoch = 0;
        t->surface_seed_valid = false;
        t->buffer_hash_valid = false;
        if (t->bcopy) t->bcopy->filled = false;
        dev->failures++;
    }
    return ok;
}

static bool copy_texture_sync(vmg_device *dev, vmg_texture *t, bool to_texture)
{
    // dev->copy_epoch changes at every command buffer and every copy-out (some surface/buffer changed): a texture
    // copies in once per change, not at every draw that samples it; after its own copy-out it is up to date.
    if (to_texture && t->copy_epoch == dev->copy_epoch) return true;
    if (to_texture && dev->copy_out_count && !copy_in_allowed(dev, t)) return true;
    // A surface whose seed has not moved since our last copy has the same contents: every CPU writer bumps it at
    // unlock, and a GPU writer of a surface with this pitch (any process) goes through a copied texture too, whose
    // copy-out writes under a lock. CoreAnimation samples unchanged layer surfaces at every frame: the copy (a full
    // texture upload) was made once per command buffer. VMG_SURFACE_RECOPY=1: copy them every time, as before.
    static int recopy = -1;
    if (recopy < 0) recopy = getenv("VMG_SURFACE_RECOPY") != NULL;
    if (to_texture && t->surface && t->surface_seed_valid && !recopy &&
        IOSurfaceGetSeed((IOSurfaceRef)t->surface) == t->surface_seed) {
        t->copy_epoch = dev->copy_epoch;
        return true;
    }
    if (!to_texture) dev->copy_epoch++;
    t->copy_epoch = dev->copy_epoch;
    if (t->ycbcr) return to_texture ? ycbcr_copy_in(dev, t) : true;   // only sampled: nothing to copy out
    IOSurfaceRef s = NULL;
    uint8_t *base;
    size_t bpr;
    if (t->buffer) {
        base = (uint8_t *)t->buffer->map + t->buffer_offset;
        bpr = t->buffer_bpr;
    } else {
        s = t->surface ? (IOSurfaceRef)CFRetain(t->surface) : IOSurfaceLookup(t->surface_id);
        if (!s) return !vmg_safe_alloc_on();
        bool planar = IOSurfaceGetPlaneCount(s) > 0;
        base = planar ? IOSurfaceGetBaseAddressOfPlane(s, t->plane) : IOSurfaceGetBaseAddress(s);
        bpr = planar ? IOSurfaceGetBytesPerRowOfPlane(s, t->plane) : IOSurfaceGetBytesPerRow(s);
    }
    uint32_t w = t->res->width0, h = t->res->height0;
    // A buffer has no seed: CoreAnimation's layer images (wallpaper, icons, glyphs) are buffer textures with pitches
    // Valhall cannot sample in place (not 64-byte multiples), and their full copy-in at every command buffer was most
    // of a frame (two wallpaper images ~14 MB, plus an upload blit each). The bytes are hashed instead (XXH3, a
    // fraction of the copy) and copied only when they changed. VMG_SURFACE_RECOPY=1 copies them every time.
    if (to_texture && t->buffer && !recopy && t->buffer->user_copy && !t->buffer->cpu_access) {
        struct vmg_buffer_copy *c = t->bcopy;
        if (c ? c->filled && c->gen == t->buffer->gpu_writes
              : t->buffer_hash_valid && t->buffer_gen == t->buffer->gpu_writes) return true;
        if (c) { c->gen = t->buffer->gpu_writes; c->filled = true; }
        t->buffer_gen = t->buffer->gpu_writes;
        t->buffer_hash_valid = true;
        // Nothing wrote the BO since its creation: the client's memory holds the same bytes, and it is cached.
        if (t->buffer->gpu_writes == 0 && t->buffer->user_ptr) base = (uint8_t *)t->buffer->user_ptr + t->buffer_offset;
    } else if (to_texture && t->buffer && !recopy) {
        t->buffer_gen = t->buffer->gpu_writes;
        size_t len = (size_t)bpr * (util_format_get_nblocksy(t->res->format, h) - 1) + util_format_get_stride(t->res->format, w);
        if (t->buffer_offset + len <= t->buffer->res->width0) {
            uint64_t h0 = stage_now();
            uint64_t hash = XXH3_64bits(base, len);
            if (h0) { dev->stats.hash_abs += mach_absolute_time() - h0; dev->stats.hash_bytes += len; }
            if (t->buffer_hash_valid && hash == t->buffer_hash) return true;
            t->buffer_hash = hash;
            t->buffer_hash_valid = true;
        }
    } else if (t->buffer) {
        t->buffer_hash_valid = false;   // copied out (the buffer now holds the texture) or recopy: hash again
        if (!to_texture) t->buffer->gpu_writes++;
        if (t->bcopy) t->bcopy->filled = false;
    }
    if (t->surface_res && s && rotate_on_gpu(dev, t, to_texture)) {
        t->surface_seed = IOSurfaceGetSeed(s);
        t->surface_seed_valid = true;
        CFRelease(s);
        return true;
    }
    uint32_t lock_seed = 0;
    bool safe = vmg_safe_alloc_on() && to_texture, ok = true;
    int locked = s ? (safe && vmg_step_fails() ? -1 : IOSurfaceLock(s, to_texture ? kIOSurfaceLockReadOnly : 0, &lock_seed)) : 0;
    if (safe && locked != 0) {
        CFRelease(s);
        return false;
    }
    // VMG_TRACE_SURF=1: every copy of a surface-backed texture (surface id, seed, how much of it is still zero).
    static int trace_surf = -1;
    if (trace_surf < 0) trace_surf = getenv("VMG_TRACE_SURF") != NULL;
    if (trace_surf && (s || t->buffer)) {
        unsigned zero = 0, n = 0, black = 0;
        uint64_t lum = 0;
        for (uint32_t y = 0; y < h; y += h / 16 + 1)
            for (uint32_t x = 0; x < w; x += w / 16 + 1, n++) {
                unsigned bs = util_format_get_blocksize(t->res->format), nz = 0;
                const uint8_t *px = base + y * bpr + (x / util_format_get_blockwidth(t->res->format)) * bs;
                for (unsigned k = 0; k < bs; k++) nz |= px[k];
                zero += !nz;
                if (bs == 4) { black += !(px[0] | px[1] | px[2]); lum += px[0] + px[1] + px[2]; }
            }
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        if (s)
            fprintf(stderr, "vmg: surf %u %ux%u %s seed %u, %u/%u samples zero, t %ld.%03ld\n", t->surface_id, w, h,
                    to_texture ? "in" : "out", IOSurfaceGetSeed(s), zero, n, (long)ts.tv_sec, ts.tv_nsec / 1000000);
        else
            fprintf(stderr, "vmg: buftex %p %ux%u %s %s, %u/%u samples zero, %u rgb black, mean %u, t %ld.%03ld\n", (void *)t,
                    w, h, util_format_short_name(t->res->format), to_texture ? "in" : "out", zero, n, black,
                    n ? (unsigned)(lum / (3 * n)) : 0, (long)ts.tv_sec, ts.tv_nsec / 1000000);
    }
    uint64_t bytes = (uint64_t)util_format_get_stride(t->res->format, w) * util_format_get_nblocksy(t->res->format, h);
    if (to_texture) { dev->stats.copy_in++; dev->stats.copy_in_bytes += bytes; }
    else { dev->stats.copy_out++; dev->stats.copy_out_bytes += bytes; }
    if (t->desc.rotation && s) {
        rotated_copy(dev, t, base, bpr, to_texture);
    } else if (t->rgb444 && s) {
        ok = rgb444_copy(dev, t, s, to_texture);
    } else if (vmg_texture_is_xr(t) && s) {
        xr_copy(dev, t, base, bpr, to_texture);
    } else if (to_texture) {
        struct pipe_box box;
        u_box_2d(0, 0, (int)w, (int)h, &box);
        ok = upload(dev, t->res, &box, base, (unsigned)bpr);
    } else {
        struct pipe_box box;
        u_box_2d(0, 0, (int)w, (int)h, &box);
        struct pipe_transfer *x = NULL;
        uint8_t *m = dev->pipe->texture_map(dev->pipe, t->res, 0, PIPE_MAP_READ, &box, &x);
        if (m) {
            unsigned row = util_format_get_stride(t->res->format, w);
            for (uint32_t y = 0; y < h; y++) memcpy(base + y * bpr, m + y * x->stride, row);
            dev->pipe->texture_unmap(dev->pipe, x);
        }
    }
    if (s) {
        uint32_t unlock_seed = 0;
        IOSurfaceUnlock(s, to_texture ? kIOSurfaceLockReadOnly : 0, &unlock_seed);
        // Copy-in: the seed the copied contents had (a writer that unlocks meanwhile moves it on, so we copy again).
        // Copy-out: the seed includes our own write, whose contents the texture already holds.
        t->surface_seed = to_texture ? lock_seed : unlock_seed;
        t->surface_seed_valid = true;
        CFRelease(s);
    }
    return ok || !safe;
}

// Copy-out after GPU writes. A copy-out maps the texture for reading, which submits and waits for the GPU: after every
// pass that rendered into a copied surface, the replay stopped until the GPU caught up. Surfaces are copied out once,
// at the flush (one wait for all of them); their contents only leave this command buffer from there. Until then a
// copy-in of the same surface into a texture with this resource is skipped (the resource is newer), and into another
// resource first copies the pending one out. Buffers stay immediate (the CPU may read a buffer between commands).
// VMG_EAGER_COPY_OUT=1: after every pass, as before.
void vmg_texture_written(vmg_device *dev, vmg_texture *t)
{
    if (!t || !t->surface_copy) return;
    static int eager = -1;
    if (eager < 0) eager = getenv("VMG_EAGER_COPY_OUT") != NULL;
    if (eager || t->buffer || !t->surface_id) { vmg_texture_sync(dev, t, false); return; }
    if (t->copy_out_pending) return;
    if (dev->copy_out_count == dev->copy_out_cap) {
        dev->copy_out_cap = dev->copy_out_cap ? dev->copy_out_cap * 2 : 16;
        dev->copy_out = realloc(dev->copy_out, dev->copy_out_cap * sizeof *dev->copy_out);
    }
    dev->copy_out[dev->copy_out_count++] = t;
    t->copy_out_pending = true;
}

static void copy_out_one(vmg_device *dev, unsigned i)
{
    vmg_texture *t = dev->copy_out[i];
    dev->copy_out[i] = dev->copy_out[--dev->copy_out_count];
    t->copy_out_pending = false;
    vmg_texture_sync(dev, t, false);
}

static void copy_out_all(vmg_device *dev)
{
    while (dev->copy_out_count) copy_out_one(dev, dev->copy_out_count - 1);
}

void vmg_texture_forget(vmg_device *dev, vmg_texture *t)
{
    if (!t || !t->copy_out_pending) return;
    for (unsigned i = 0; i < dev->copy_out_count; i++)
        if (dev->copy_out[i] == t) { copy_out_one(dev, i); return; }
}

void vmg_unbind_object(vmg_device *dev, const void *obj)
{
    // Metal keeps no binding across encoders, but these slots survive here: a later draw that does not rebind the slot
    // (the shader does not read it, or reads a default) must not dereference a freed object.
    for (unsigned st = 0; st < VMG_STAGES; st++) {
        struct vmg_stage_bindings *b = &dev->stage[st];
        for (unsigned i = 0; i < VMG_MAX_BUFFERS; i++)
            if (b->res[i] == obj) { b->res[i] = NULL; memset(&b->buffers[i], 0, sizeof b->buffers[i]); }
        for (unsigned i = 0; i < VMG_MAX_TEXTURES; i++) if (b->textures[i] == obj) b->textures[i] = NULL;
        for (unsigned i = 0; i < VMG_MAX_SAMPLERS; i++) if (b->samplers[i] == obj) b->samplers[i] = NULL;
    }
}

// Before a copy-in of t: false when a pending copy-out holds newer contents of the same resource; pending copy-outs
// of the same surface from other resources are made first.
static bool copy_in_allowed(vmg_device *dev, vmg_texture *t)
{
    for (unsigned i = 0; i < dev->copy_out_count;) {
        vmg_texture *o = dev->copy_out[i];
        if (o->res == t->res) return false;
        if (o->surface_id == t->surface_id && o->plane == t->plane) { copy_out_one(dev, i); continue; }
        i++;
    }
    return true;
}

// ---- Render passes --------------------------------------------------------------------------------------------------

static void set_surface(struct pipe_surface *ps, vmg_texture *t, unsigned level, unsigned slice, unsigned plane)
{
    memset(ps, 0, sizeof *ps);
    if (!t) return;
    ps->texture = t->res;
    ps->format = t->format;
    ps->level = t->first_level + level;
    unsigned layer = t->res->target == PIPE_TEXTURE_3D ? plane : t->first_layer + slice;
    ps->first_layer = ps->last_layer = (uint16_t)layer;
}

static uint64_t g_bounded_draws, g_bounded_px, g_clear_draws;   // process totals (GPU queue only writes them)

void vmg_bounds_counters(uint64_t *draws, uint64_t *kpx, uint64_t *clears)
{
    *draws = __atomic_load_n(&g_bounded_draws, __ATOMIC_RELAXED);
    *kpx = __atomic_load_n(&g_bounded_px, __ATOMIC_RELAXED) / 1000;
    *clears = __atomic_load_n(&g_clear_draws, __ATOMIC_RELAXED);
}

void vmg_stats_take(vmg_device *dev, vmg_cb_stats *out)
{
    *out = dev->stats;
    memset(&dev->stats, 0, sizeof dev->stats);
}

// Scaled passes (vmg_pass_desc.scale).
static bool pass_scalable(const vmg_pass_desc *p)
{
    if (p->depth.texture || p->stencil.texture || p->visibility || p->samples > 1) return false;
    unsigned n = 0;
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
        const vmg_attachment *a = &p->color[i];
        const vmg_texture *t = a->texture;
        if (!t) continue;
        if (a->load == VMG_LOAD_LOAD || a->resolve || t->lazy_samples || a->level || a->slice || a->depth_plane || t->first_level ||
            t->first_layer || t->res->target != PIPE_TEXTURE_2D || t->res->nr_samples > 1 || t->ycbcr || t->rgb444 ||
            t->desc.rotation || vmg_texture_is_xr(t) || util_format_is_pure_integer(t->format) ||
            t->res->width0 < 64 || t->res->height0 < 64)
            return false;
        n++;
    }
    return n != 0;
}

static vmg_texture *scaled_target(vmg_device *dev, const vmg_texture *like, uint32_t w, uint32_t h)
{
    for (struct vmg_scaled *s = dev->scaled; s; s = s->next)
        if (!s->busy && s->tex->format == like->format && s->tex->res->width0 == w && s->tex->res->height0 == h &&
            s->tex->desc.memoryless == like->desc.memoryless && s->tex->mtl_format == like->mtl_format) {
            s->busy = true;
            return s->tex;
        }
    vmg_texture_desc d = {0};
    d.type = VMG_TEX_2D;
    d.mtl_format = like->mtl_format;
    d.width = w;
    d.height = h;
    d.depth = d.array_length = d.mip_levels = d.samples = 1;
    d.render_target = true;
    d.memoryless = like->desc.memoryless;
    vmg_texture *t = vmg_texture_create(dev, &d);
    struct vmg_scaled *s = t ? calloc(1, sizeof *s) : NULL;
    if (!s) {
        if (t) vmg_texture_release(dev, t);
        return NULL;
    }
    s->tex = t;
    s->busy = true;
    s->next = dev->scaled;
    dev->scaled = s;
    return t;
}

static void scaled_release(vmg_device *dev, vmg_texture *t)
{
    for (struct vmg_scaled *s = dev->scaled; s; s = s->next)
        if (s->tex == t) s->busy = false;
}

void vmg_scaled_destroy(vmg_device *dev)
{
    while (dev->scaled) {
        struct vmg_scaled *s = dev->scaled;
        dev->scaled = s->next;
        vmg_texture_release(dev, s->tex);
        free(s);
    }
}

// The end of a scaled pass: what the pass stores goes up into the real attachments.
static void scaled_pass_upscale(vmg_device *dev)
{
    struct pipe_context *pipe = dev->pipe;
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
        const vmg_attachment *r = &dev->scale_real[i], *s = &dev->pass.color[i];
        if (!r->texture || !s->texture) continue;
        if (r->store != VMG_STORE_STORE && r->store != VMG_STORE_STORE_RESOLVE) continue;
        struct pipe_blit_info b = {0};
        b.src.resource = s->texture->res;
        b.src.format = s->texture->format;
        u_box_2d(0, 0, (int)s->texture->res->width0, (int)s->texture->res->height0, &b.src.box);
        b.dst.resource = r->texture->res;
        b.dst.format = r->texture->format;
        u_box_2d(0, 0, (int)r->texture->res->width0, (int)r->texture->res->height0, &b.dst.box);
        b.mask = PIPE_MASK_RGBA;
        b.filter = PIPE_TEX_FILTER_LINEAR;
        pipe->blit(pipe, &b);
        vmg_texture_written(dev, r->texture);
    }
}

// Surface rows a command buffer writes (vmg_surface_damage). Exact rows only where texture rows are surface rows.
static void dmg_note(vmg_device *dev, const vmg_texture *t, unsigned level, unsigned slice, uint32_t y0, uint32_t y1)
{
    if (dev->dmg_off || !t) return;
    const vmg_texture *b = t;
    while (!b->surface_id && b->parent) b = b->parent;
    if (!b->surface_id) return;
    if (level || slice || t->first_level || t->first_layer || b->plane || b->desc.rotation || b->surface_copy ||
        b->ycbcr || b->rgb444 || b->surface_res || b->buffer) {
        y0 = 0;
        y1 = ~0u;
    }
    unsigned i = 0;
    while (i < dev->dmg_count && dev->dmg[i].id != b->surface_id) i++;
    if (i == dev->dmg_count) {
        if (i == ARRAY_SIZE(dev->dmg)) return;   // not gathered: reported as all
        dev->dmg[i].id = b->surface_id;
        dev->dmg[i].y0 = dev->dmg[i].y1 = 0;
        dev->dmg_count++;
    }
    if (y1 == ~0u || dev->dmg[i].y1 == ~0u) {
        dev->dmg[i].y0 = 0;
        dev->dmg[i].y1 = ~0u;
    } else if (y1 > y0) {
        bool empty = dev->dmg[i].y1 <= dev->dmg[i].y0;
        dev->dmg[i].y0 = empty ? y0 : MIN2(dev->dmg[i].y0, y0);
        dev->dmg[i].y1 = empty ? y1 : MAX2(dev->dmg[i].y1, y1);
    }
}

// A draw's rows in every tracked attachment: its bounds within the scissor, or the scissor.
static void dmg_draw(vmg_device *dev, const struct pipe_scissor_state *bounds)
{
    uint32_t y0 = dev->scissor.miny, y1 = dev->scissor.maxy;
    if (bounds) {
        y0 = MAX2(y0, bounds->miny);
        y1 = MIN2(y1, bounds->maxy);
    }
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++)
        if (dev->dmg_pass[i]) dmg_note(dev, dev->dmg_pass[i], dev->pass.color[i].level, dev->pass.color[i].slice, y0, y1);
}

void vmg_cmd_begin_pass(vmg_device *dev, const vmg_pass_desc *pass)
{
    dev->stats.passes++;
    const vmg_pass_desc *metal = pass;
    vmg_pass_desc scaled_desc;
    float scale = pass->scale, pending_sx = 0, pending_sy = 0;
    dev->pass_sx = dev->pass_sy = 0;
    if (scale > 0 && scale < 1 && pass_scalable(pass)) {
        scaled_desc = *pass;
        bool ok = true;
        for (unsigned i = 0; i < VMG_MAX_COLOR && ok; i++) {
            const vmg_texture *t = pass->color[i].texture;
            if (!t) continue;
            uint32_t w = MAX2((uint32_t)ceilf(t->res->width0 * scale), 1u), h = MAX2((uint32_t)ceilf(t->res->height0 * scale), 1u);
            vmg_texture *s = scaled_target(dev, t, w, h);
            if (!s) ok = false;
            else scaled_desc.color[i].texture = s;
        }
        if (ok) {
            for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
                dev->scale_real[i] = pass->color[i];
                if (pass->color[i].texture && pending_sx == 0) {
                    pending_sx = (float)scaled_desc.color[i].texture->res->width0 / (float)pass->color[i].texture->res->width0;
                    pending_sy = (float)scaled_desc.color[i].texture->res->height0 / (float)pass->color[i].texture->res->height0;
                }
            }
            pass = &scaled_desc;
            dev->stats.scaled_passes++;
        } else {
            for (unsigned i = 0; i < VMG_MAX_COLOR; i++)
                if (scaled_desc.color[i].texture != pass->color[i].texture) scaled_release(dev, scaled_desc.color[i].texture);
        }
    }
    // VMG_MSAA_TILE: lazy memoryless multisampled attachments (vmg_screen.c). One the pass resolves is replaced by its resolve
    // texture, drawn at the attachment's sample count: the samples stay in tile memory and are averaged as the tile is
    // written back. One the pass discards gets a single-sample scratch, never written back. Anything else (a load, a
    // store) needs the real texture.
    vmg_pass_desc tile_desc;
    unsigned tile_s[VMG_MAX_COLOR + 1] = {0};
    bool tiled = false;
    memset(dev->tile_scratch, 0, sizeof dev->tile_scratch);
    for (unsigned i = 0; i < VMG_MAX_COLOR + 1; i++) {
        const vmg_attachment *a = i < VMG_MAX_COLOR ? &pass->color[i] : pass->depth.texture ? &pass->depth : &pass->stencil;
        vmg_texture *t = a->texture;
        if (!t || !t->lazy_samples) continue;
        if (!tiled) { tile_desc = *pass; tiled = true; }
        bool zs = i == VMG_MAX_COLOR;
        bool other_zs = zs && pass->depth.texture && pass->stencil.texture;
        bool both_fresh = !other_zs || (pass->stencil.texture == pass->depth.texture && pass->stencil.load != VMG_LOAD_LOAD &&
                                        pass->stencil.store == VMG_STORE_DONTCARE);
        const vmg_texture *r = a->resolve;
        bool plain = a->load != VMG_LOAD_LOAD && !a->level && !a->slice && !a->depth_plane && both_fresh;
        if (!zs && plain && a->store == VMG_STORE_RESOLVE && r && r->res->nr_samples <= 1 && r->format == t->format &&
            r->res->target == PIPE_TEXTURE_2D && !r->first_level && !r->first_layer && !a->resolve_level && !a->resolve_slice &&
            r->res->width0 == t->lazy_templ.width0 && r->res->height0 == t->lazy_templ.height0) {
            vmg_attachment *o = &tile_desc.color[i];
            o->texture = a->resolve;
            o->resolve = NULL;
            o->store = VMG_STORE_STORE;
            tile_s[i] = t->lazy_samples;
            dev->stats.tile_msaa++;
            continue;
        }
        if (plain && a->store == VMG_STORE_DONTCARE) {
            vmg_texture *s = scaled_target(dev, t, t->lazy_templ.width0, t->lazy_templ.height0);
            if (s) {
                dev->tile_scratch[i] = s;
                tile_s[i] = t->lazy_samples;
                dev->stats.tile_msaa++;
                if (zs) {
                    if (tile_desc.depth.texture == t) tile_desc.depth.texture = s;
                    if (tile_desc.stencil.texture == t) tile_desc.stencil.texture = s;
                } else {
                    tile_desc.color[i].texture = s;
                }
                continue;
            }
        }
        vmg_texture_realize(dev, t);
    }
    if (tiled) pass = &tile_desc;
    // Rows written: per draw for a loaded attachment drawn as it is; all for a cleared, discarded, scaled or replaced one.
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
        const vmg_attachment *a = &metal->color[i];
        dev->dmg_pass[i] = NULL;
        if (a->resolve && (a->store == VMG_STORE_RESOLVE || a->store == VMG_STORE_STORE_RESOLVE))
            dmg_note(dev, a->resolve, a->resolve_level, a->resolve_slice, 0, ~0u);
        if (!a->texture) continue;
        bool per_draw = a->load == VMG_LOAD_LOAD && pending_sx == 0 && pass->color[i].texture == a->texture && !a->depth_plane;
        dmg_note(dev, a->texture, a->level, a->slice, 0, per_draw ? 0 : ~0u);
        if (per_draw) dev->dmg_pass[i] = a->texture;
    }
    struct pipe_context *pipe = dev->pipe;
    dev->pass = *pass;
    static int trace_draw = -1;   // VMG_TRACE_DRAW=1: every pass (attachments, load/store) and draw (shader, blend)
    if (trace_draw < 0) trace_draw = getenv("VMG_TRACE_DRAW") != NULL;
    if (trace_draw) {
        fprintf(stderr, "vmg: pass");
        for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
            const vmg_attachment *a = &pass->color[i];
            if (!a->texture) continue;
            fprintf(stderr, " c%u %p %ux%u %s load %d store %d clear %.2f,%.2f,%.2f,%.2f", i, (void *)a->texture,
                    a->texture->res->width0, a->texture->res->height0, util_format_short_name(a->texture->format), a->load,
                    a->store, a->clear[0], a->clear[1], a->clear[2], a->clear[3]);
            if (a->texture->surface_id) fprintf(stderr, " surf %u", a->texture->surface_id);
            if (a->texture->desc.memoryless) fprintf(stderr, " memoryless");
        }
        if (pass->stencil.texture) fprintf(stderr, " stencil load %d clear %u", pass->stencil.load, pass->stencil.clear_stencil);
        if (pass->depth.texture) fprintf(stderr, " depth load %d", pass->depth.load);
        fprintf(stderr, "\n");
    }
    struct pipe_framebuffer_state *fb = &dev->fb;
    memset(fb, 0, sizeof *fb);
    uint32_t w = 0, h = 0;
    unsigned ncb = 0;
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
        const vmg_attachment *a = &pass->color[i];
        if (!a->texture) continue;
        vmg_texture_sync(dev, a->texture, true);
        set_surface(&fb->cbufs[i], a->texture, a->level, a->slice, a->depth_plane);
        fb->cbufs[i].nr_samples = tile_s[i];
        ncb = i + 1;
        uint32_t lw = u_minify(a->texture->res->width0, a->texture->first_level + a->level);
        uint32_t lh = u_minify(a->texture->res->height0, a->texture->first_level + a->level);
        w = w ? MIN2(w, lw) : lw;
        h = h ? MIN2(h, lh) : lh;
    }
    fb->nr_cbufs = (uint8_t)ncb;
    vmg_texture *zs = pass->depth.texture ? pass->depth.texture : pass->stencil.texture;
    if (zs) {
        const vmg_attachment *a = pass->depth.texture ? &pass->depth : &pass->stencil;
        set_surface(&fb->zsbuf, zs, a->level, a->slice, a->depth_plane);
        fb->zsbuf.nr_samples = tile_s[VMG_MAX_COLOR];
        uint32_t lw = u_minify(zs->res->width0, zs->first_level + a->level), lh = u_minify(zs->res->height0, zs->first_level + a->level);
        w = w ? MIN2(w, lw) : lw;
        h = h ? MIN2(h, lh) : lh;
    }
    if (!w || !h) { w = MAX2(pass->width, 1); h = MAX2(pass->height, 1); }
    fb->width = w;
    fb->height = h;
    fb->layers = (uint16_t)MAX2(pass->layers, 1);
    uint32_t fb_samples = vmg_device_sample_count(dev, pass->samples);
    fb->samples = (uint8_t)(fb_samples > 1 ? fb_samples : 0);
    pipe->set_framebuffer_state(pipe, fb);
    dev->in_pass = true;
    dev->pass_draws = 0;

    // Metal defaults for the pass: viewport and scissor cover the framebuffer.
    vmg_viewport vp = { 0, 0, w, h, 0, 1 };
    vmg_cmd_set_viewport(dev, &vp);
    dev->scissor.minx = dev->scissor.miny = 0;
    dev->scissor.maxx = (uint16_t)w;
    dev->scissor.maxy = (uint16_t)h;
    pipe->set_scissor_states(pipe, 0, 1, &dev->scissor);
    dev->pass_sx = pending_sx;
    dev->pass_sy = pending_sy;
    uint32_t samples = 1;
    for (unsigned i = 0; i < ncb; i++) if (pass->color[i].texture) samples = MAX2(samples, (uint32_t)MAX2(pass->color[i].texture->res->nr_samples, 1));
    for (unsigned i = 0; i < VMG_MAX_COLOR + 1; i++) samples = MAX2(samples, tile_s[i]);
    dev->pass.samples = samples;
    dev->raster.multisample = samples > 1;   // single-sample: pixel centers (llvmpipe uses sample positions otherwise)

    // Load actions.
    for (unsigned i = 0; i < ncb; i++) {
        const vmg_attachment *a = &pass->color[i];
        if (!a->texture || a->load != VMG_LOAD_CLEAR) continue;
        union pipe_color_union c;
        if (util_format_is_pure_sint(a->texture->format)) for (int k = 0; k < 4; k++) c.i[k] = (int)a->clear[k];
        else if (util_format_is_pure_uint(a->texture->format)) for (int k = 0; k < 4; k++) c.ui[k] = (unsigned)a->clear[k];
        else for (int k = 0; k < 4; k++) c.f[k] = (float)a->clear[k];
        pipe->clear(pipe, PIPE_CLEAR_COLOR0 << i, 0, 0, NULL, &c, 0, 0);
    }
    unsigned zsclear = 0;
    if (pass->depth.texture && pass->depth.load == VMG_LOAD_CLEAR) zsclear |= PIPE_CLEAR_DEPTH;
    if (pass->stencil.texture && pass->stencil.load == VMG_LOAD_CLEAR && util_format_has_stencil(util_format_description(zs->format)))
        zsclear |= PIPE_CLEAR_STENCIL;
    if (zsclear) pipe->clear(pipe, zsclear, 0, 0xff, NULL, NULL, pass->depth.clear[0], pass->stencil.clear_stencil);

    // Every encoder starts from Metal's default state.
    dev->raster.cull_face = PIPE_FACE_NONE;
    dev->raster.front_ccw = 0;   // MTLWindingClockwise (see vmg_cmd_set_raster)
    dev->raster.fill_front = dev->raster.fill_back = PIPE_POLYGON_MODE_FILL;
    dev->raster.depth_clip_near = dev->raster.depth_clip_far = 1;
    dev->raster.offset_tri = 0; dev->raster.offset_units = dev->raster.offset_scale = dev->raster.offset_clamp = 0;
    dev->raster_dirty = true;
    dev->pipeline = NULL;
    dev->dsa = NULL;
    pipe->bind_depth_stencil_alpha_state(pipe, dev->dsa_default);
    dev->visibility_mode = 0;
}

static void end_visibility(vmg_device *dev);

void vmg_cmd_set_color_store(vmg_device *dev, unsigned index, enum vmg_store store)
{
    if (!dev->in_pass || index >= VMG_MAX_COLOR) return;
    dev->pass.color[index].store = store;
    if (dev->pass_sx > 0) dev->scale_real[index].store = store;   // a scaled pass: the real attachment too
}

void vmg_cmd_end_pass(vmg_device *dev)
{
    struct pipe_context *pipe = dev->pipe;
    end_visibility(dev);
    if (dev->pass_sx > 0) scaled_pass_upscale(dev);
    const vmg_pass_desc *pass = &dev->pass;
    // Resolves.
    const vmg_attachment *atts[VMG_MAX_COLOR + 2];
    unsigned n = 0;
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) atts[n++] = &pass->color[i];
    atts[n++] = &pass->depth;
    for (unsigned i = 0; i < n; i++) {
        const vmg_attachment *a = atts[i];
        if (!a->texture || !a->resolve || (a->store != VMG_STORE_RESOLVE && a->store != VMG_STORE_STORE_RESOLVE)) continue;
        struct pipe_blit_info b = {0};
        b.src.resource = a->texture->res;
        b.src.format = a->texture->format;
        b.src.level = a->texture->first_level + a->level;
        u_box_3d(0, 0, (int)(a->texture->first_layer + a->slice), (int)u_minify(a->texture->res->width0, b.src.level),
                 (int)u_minify(a->texture->res->height0, b.src.level), 1, &b.src.box);
        b.dst.resource = a->resolve->res;
        b.dst.format = a->resolve->format;
        b.dst.level = a->resolve->first_level + a->resolve_level;
        unsigned dl = a->resolve->res->target == PIPE_TEXTURE_3D ? a->resolve_depth_plane : a->resolve->first_layer + a->resolve_slice;
        u_box_3d(0, 0, (int)dl, b.src.box.width, b.src.box.height, 1, &b.dst.box);
        b.mask = util_format_is_depth_or_stencil(b.src.format) ? PIPE_MASK_Z : PIPE_MASK_RGBA;
        b.filter = PIPE_TEX_FILTER_NEAREST;
        pipe->blit(pipe, &b);
        vmg_texture_written(dev, a->resolve);
    }
    // Store actions: discard what Metal does not keep. A dontCare store leaves the attachment undefined, memoryless or
    // not: CoreAnimation's second color attachment (full screen, load and store dontCare) was written back at the end
    // of every pass, ~11 MB each, 4+ passes per home screen frame. VMG_KEEP_DONTCARE=1: only memoryless ones, as before.
    // A memoryless attachment is never kept, whatever store action it was given.
    static int keep_dontcare = -1;
    if (keep_dontcare < 0) keep_dontcare = getenv("VMG_KEEP_DONTCARE") != NULL;
    for (unsigned i = 0; i < n; i++) {
        const vmg_attachment *a = atts[i];
        if (!a->texture) continue;
        bool dropped = a->store == VMG_STORE_DONTCARE || a->store == VMG_STORE_RESOLVE || a->texture->desc.memoryless;
        if (dropped && (a->texture->desc.memoryless || (!keep_dontcare && !a->texture->surface_id && !a->texture->buffer))) {
            dev->stats.discarded++;
            if (pipe->invalidate_resource) pipe->invalidate_resource(pipe, a->texture->res);
        } else vmg_texture_written(dev, a->texture);
    }
    for (unsigned i = 0; i < VMG_MAX_COLOR + 1; i++)
        if (dev->tile_scratch[i]) scaled_release(dev, dev->tile_scratch[i]), dev->tile_scratch[i] = NULL;
    memset(dev->dmg_pass, 0, sizeof dev->dmg_pass);
    // A folded texture is sampled through another resource over the same memory, which Panfrost does not know was
    // written: the pass is submitted now, so a later batch that samples it comes after it.
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++)
        if (pass->color[i].texture && pass->color[i].texture->fold) { pipe->flush(pipe, NULL, 0); break; }
    if (dev->pass_sx > 0) {
        for (unsigned i = 0; i < VMG_MAX_COLOR; i++)
            if (dev->pass.color[i].texture) scaled_release(dev, dev->pass.color[i].texture);
        dev->pass_sx = dev->pass_sy = 0;
    }
    dev->in_pass = false;
    // Neutral state: the pipeline objects of this pass may be released (on this queue) before the next one.
    pipe->bind_vertex_elements_state(pipe, dev->velems_empty);
    pipe->bind_blend_state(pipe, dev->blend_default);
    pipe->bind_fs_state(pipe, dev->fs_empty);
    pipe->bind_vs_state(pipe, NULL);
    dev->fold_cso[VMG_VERTEX] = dev->fold_cso[VMG_FRAGMENT] = NULL;
    pipe->bind_depth_stencil_alpha_state(pipe, dev->dsa_default);
    for (unsigned s = 0; s < 2; s++) {
        mesa_shader_stage gs = gl_stage((enum vmg_stage)s);
        pipe->set_sampler_views(pipe, gs, 0, 0, VMG_MAX_TEXTURES, NULL);
        pipe->set_shader_buffers(pipe, gs, 0, VMG_MAX_BUFFERS, NULL, 0);
        void *none[VMG_MAX_SAMPLERS + 16] = {0};
        for (unsigned k = 0; k < VMG_MAX_SAMPLERS + 16; k++) none[k] = dev->sampler_default;
        pipe->bind_sampler_states(pipe, gs, 0, VMG_MAX_SAMPLERS + 16, none);
    }
    dev->pipeline = NULL;
    dev->dsa = NULL;
}

// ---- State ----------------------------------------------------------------------------------------------------------

void vmg_cmd_set_render_pipeline(vmg_device *dev, vmg_render_pipeline *p)
{
    struct pipe_context *pipe = dev->pipe;
    dev->pipeline = p;
    pipe->bind_vs_state(pipe, p->desc.vertex ? p->desc.vertex->cso : NULL);
    pipe->bind_fs_state(pipe, p->fs_variant ? p->fs_variant : p->desc.fragment ? p->desc.fragment->cso : dev->fs_empty);
    dev->fold_cso[VMG_VERTEX] = dev->fold_cso[VMG_FRAGMENT] = NULL;
    pipe->bind_blend_state(pipe, p->blend);
    pipe->bind_vertex_elements_state(pipe, p->velems);
    pipe->set_sample_mask(pipe, 0xffffffff);
    if (dev->raster.rasterizer_discard != !p->desc.rasterization_enabled) {
        dev->raster.rasterizer_discard = !p->desc.rasterization_enabled;
        dev->raster_dirty = true;
    }
    for (unsigned s = 0; s < 2; s++) dev->stage[s].dirty_buffers = dev->stage[s].dirty_textures = dev->stage[s].dirty_samplers = ~0u;
}

void vmg_cmd_set_viewport(vmg_device *dev, const vmg_viewport *vp)
{
    struct pipe_viewport_state *v = &dev->viewport;
    double sx = dev->pass_sx > 0 ? dev->pass_sx : 1, sy = dev->pass_sy > 0 ? dev->pass_sy : 1;   // a scaled pass
    v->scale[0] = (float)(vp->w * sx * 0.5);
    v->scale[1] = (float)(-vp->h * sy * 0.5);
    v->scale[2] = (float)(vp->zfar - vp->znear);
    v->translate[0] = (float)((vp->x + vp->w * 0.5) * sx);
    v->translate[1] = (float)((vp->y + vp->h * 0.5) * sy);
    v->translate[2] = (float)vp->znear;
    v->swizzle_x = PIPE_VIEWPORT_SWIZZLE_POSITIVE_X;
    v->swizzle_y = PIPE_VIEWPORT_SWIZZLE_POSITIVE_Y;
    v->swizzle_z = PIPE_VIEWPORT_SWIZZLE_POSITIVE_Z;
    v->swizzle_w = PIPE_VIEWPORT_SWIZZLE_POSITIVE_W;
    dev->pipe->set_viewport_states(dev->pipe, 0, 1, v);
}

void vmg_cmd_set_scissor(vmg_device *dev, uint32_t x, uint32_t y, uint32_t w, uint32_t h)
{
    if (dev->pass_sx > 0) {   // a scaled pass: the rectangle grows to the pixels it touches
        uint32_t x1 = (uint32_t)ceil((x + w) * dev->pass_sx), y1 = (uint32_t)ceil((y + h) * dev->pass_sy);
        x = (uint32_t)floor(x * dev->pass_sx);
        y = (uint32_t)floor(y * dev->pass_sy);
        w = x1 - x;
        h = y1 - y;
    }
    dev->scissor.minx = (uint16_t)MIN2(x, dev->fb.width);
    dev->scissor.miny = (uint16_t)MIN2(y, dev->fb.height);
    dev->scissor.maxx = (uint16_t)MIN2(x + w, dev->fb.width);
    dev->scissor.maxy = (uint16_t)MIN2(y + h, dev->fb.height);
    dev->pipe->set_scissor_states(dev->pipe, 0, 1, &dev->scissor);
}

void vmg_cmd_set_raster(vmg_device *dev, uint8_t cull, uint8_t winding, uint8_t fill, uint8_t depth_clip)
{
    struct pipe_rasterizer_state *r = &dev->raster;
    // MTLCullMode None 0, Front 1, Back 2. MTLWinding Clockwise 0, CounterClockwise 1: Metal evaluates the winding
    // in its y-up NDC; our viewport flips y, which reverses the orientation Gallium sees.
    r->cull_face = cull == 1 ? PIPE_FACE_FRONT : cull == 2 ? PIPE_FACE_BACK : PIPE_FACE_NONE;
    r->front_ccw = winding == 1;
    r->fill_front = r->fill_back = fill == 1 ? PIPE_POLYGON_MODE_LINE : PIPE_POLYGON_MODE_FILL;
    r->depth_clip_near = r->depth_clip_far = depth_clip == 0;   // MTLDepthClipModeClip 0, Clamp 1
    r->depth_clamp = depth_clip == 1;
    dev->raster_dirty = true;
}

void vmg_cmd_set_depth_bias(vmg_device *dev, float bias, float slope, float clamp)
{
    struct pipe_rasterizer_state *r = &dev->raster;
    r->offset_tri = r->offset_line = r->offset_point = bias != 0 || slope != 0;
    r->offset_units = bias;
    r->offset_scale = slope;
    r->offset_clamp = clamp;
    r->offset_units_unscaled = 0;
    dev->raster_dirty = true;
}

void vmg_cmd_set_dsa(vmg_device *dev, vmg_dsa *dsa)
{
    dev->dsa = dsa;
    dev->pipe->bind_depth_stencil_alpha_state(dev->pipe, dsa ? dsa->cso : dev->dsa_default);
}

void vmg_cmd_set_stencil_ref(vmg_device *dev, uint32_t front, uint32_t back)
{
    dev->stencil_ref.ref_value[0] = (uint8_t)front;
    dev->stencil_ref.ref_value[1] = (uint8_t)back;
    dev->pipe->set_stencil_ref(dev->pipe, dev->stencil_ref);
}

void vmg_cmd_set_blend_color(vmg_device *dev, const float rgba[4])
{
    struct pipe_blend_color c;
    memcpy(c.color, rgba, sizeof c.color);
    dev->pipe->set_blend_color(dev->pipe, &c);
}

void vmg_cmd_set_buffer(vmg_device *dev, enum vmg_stage stage, unsigned slot, vmg_resource *buf, size_t offset, size_t stride)
{
    if (slot >= VMG_MAX_BUFFERS) return;
    struct vmg_stage_bindings *b = &dev->stage[stage];
    struct pipe_shader_buffer *sb = &b->buffers[slot];
    sb->buffer = buf ? buf->res : NULL;
    b->res[slot] = buf;           // gpu_writes: counted at the draws whose shaders write it (bind_stage)
    sb->buffer_offset = (unsigned)offset;
    sb->buffer_size = buf ? (unsigned)(buf->res->width0 - offset) : 0;
    b->strides[slot] = (uint32_t)stride;
    b->dirty_buffers |= 1u << slot;
}

void vmg_cmd_set_buffer_offset(vmg_device *dev, enum vmg_stage stage, unsigned slot, size_t offset)
{
    if (slot >= VMG_MAX_BUFFERS) return;
    struct vmg_stage_bindings *b = &dev->stage[stage];
    struct pipe_shader_buffer *sb = &b->buffers[slot];
    if (!sb->buffer) return;
    sb->buffer_offset = (unsigned)offset;
    sb->buffer_size = (unsigned)(sb->buffer->width0 - offset);
    b->dirty_buffers |= 1u << slot;
}

void vmg_cmd_set_texture(vmg_device *dev, enum vmg_stage stage, unsigned slot, vmg_texture *tex)
{
    if (slot >= VMG_MAX_TEXTURES) return;
    static int trace = -1;
    if (trace < 0) trace = getenv("VMG_TRACE") != NULL;
    static int trace_draw = -1;
    if (trace_draw < 0) trace_draw = getenv("VMG_TRACE_DRAW") ? atoi(getenv("VMG_TRACE_DRAW")) : 0;
    if (trace_draw == 2 && tex && tex->surface_id)
        fprintf(stderr, "vmg: sample surf %u %ux%u%s\n", tex->surface_id, tex->res->width0, tex->res->height0,
                tex->surface_copy ? " (copy)" : "");
    if (trace && tex)
        fprintf(stderr, "vmg: stage %d texture %u: %p %ux%u %s levels %u %s%s\n", stage, slot, (void *)tex, tex->res->width0, tex->res->height0,
                util_format_short_name(tex->res->format), tex->res->last_level + 1,
                tex->buffer ? "buffer-copy" : tex->surface_copy ? "surface-copy" : tex->surface_id ? "surface" : "plain",
                tex->parent ? " (view)" : "");
    dev->stage[stage].textures[slot] = tex;
    dev->stage[stage].dirty_textures |= 1u << slot;
}

void vmg_cmd_set_sampler(vmg_device *dev, enum vmg_stage stage, unsigned slot, vmg_sampler *s, float lod_min, float lod_max)
{
    if (slot >= VMG_MAX_SAMPLERS) return;
    s = vmg_sampler_clamped(dev, s, lod_min, lod_max);
    static int trace_draw = -1;
    if (trace_draw < 0) trace_draw = getenv("VMG_TRACE_DRAW") && atoi(getenv("VMG_TRACE_DRAW")) == 1;
    if (trace_draw && s)
        fprintf(stderr, "vmg: stage %d sampler %u: wrap %u %u filter %u %u norm %d border %.0f,%.0f,%.0f,%.0f\n", stage, slot,
                s->state.wrap_s, s->state.wrap_t, s->state.min_img_filter, s->state.mag_img_filter, !s->state.unnormalized_coords,
                s->state.border_color.f[0], s->state.border_color.f[1], s->state.border_color.f[2], s->state.border_color.f[3]);
    dev->stage[stage].samplers[slot] = s;
    dev->stage[stage].dirty_samplers |= 1u << slot;
}

// ---- Visibility (occlusion) queries ---------------------------------------------------------------------------------

typedef struct { struct pipe_query *q; vmg_resource *buffer; size_t offset; bool boolean; } vis_entry;
static vis_entry *g_vis;   // queries of the command buffers not yet flushed (GPU queue only)
static unsigned g_vis_count, g_vis_cap;

static void end_visibility(vmg_device *dev)
{
    if (!dev->occlusion) return;
    dev->pipe->end_query(dev->pipe, dev->occlusion);
    if (g_vis_count == g_vis_cap) { g_vis_cap = g_vis_cap ? g_vis_cap * 2 : 32; g_vis = realloc(g_vis, g_vis_cap * sizeof *g_vis); }
    g_vis[g_vis_count++] = (vis_entry){ dev->occlusion, dev->pass.visibility, dev->visibility_offset, dev->visibility_mode == 1 };
    dev->occlusion = NULL;
}

void vmg_cmd_set_visibility(vmg_device *dev, uint8_t mode, size_t offset)
{
    // MTLVisibilityResultMode: Disabled 0, Boolean 1, Counting 2
    end_visibility(dev);
    dev->visibility_mode = mode;
    dev->visibility_offset = offset;
    if (!mode || !dev->pass.visibility) return;
    dev->occlusion = dev->pipe->create_query(dev->pipe, mode == 1 ? PIPE_QUERY_OCCLUSION_PREDICATE : PIPE_QUERY_OCCLUSION_COUNTER, 0);
    if (dev->occlusion) dev->pipe->begin_query(dev->pipe, dev->occlusion);
}

// ---- Draw-time binding ----------------------------------------------------------------------------------------------

// Surface textures a shader stored into (write/read_write textures): copied out like render targets, after the work.
static void stage_images_written(vmg_device *dev, enum vmg_stage stage, const vmg_shader *sh)
{
    for (uint32_t w = sh->refl.textures_written; w; w &= w - 1) {
        vmg_texture *t = dev->stage[stage].textures[__builtin_ctz(w)];
        dmg_note(dev, t, 0, 0, 0, ~0u);
        vmg_texture_written(dev, t);
    }
}

static void bind_stage(vmg_device *dev, enum vmg_stage stage, vmg_shader *sh, const uint32_t *extra_header, unsigned extra_words)
{
    struct pipe_context *pipe = dev->pipe;
    mesa_shader_stage gs = gl_stage(stage);
    struct vmg_stage_bindings *b = &dev->stage[stage];
    const vmg_reflection *r = &sh->refl;
    // VMG_FOLDED_TEX: textures bound here that are sampled folded select a variant of the shader, which reads their sizes
    // and the samplers' modes from constant buffer 2 (vmg_fold.c).
    uint32_t fmask = 0;
    if (sh->nir_pre)
        for (uint32_t u = r->textures_used & ~r->textures_written; u; u &= u - 1)
            if (b->textures[__builtin_ctz(u)] && b->textures[__builtin_ctz(u)]->fold) fmask |= 1u << __builtin_ctz(u);
    if (fmask || dev->fold_cso[stage]) {
        void *base = sh->cso, *want = NULL;
        uint32_t attached = ~0u;
        if (stage == VMG_FRAGMENT && dev->pipeline && dev->pipeline->fs_variant) {
            base = dev->pipeline->fs_variant;
            attached = 0;
            for (unsigned i = 0; i < VMG_MAX_COLOR; i++) if (dev->pipeline->desc.color[i].format) attached |= 1u << i;
        }
        if (fmask) want = vmg_fold_variant(dev, sh, fmask, attached);
        if (want != dev->fold_cso[stage]) {
            void *cso = want ? want : base;
            if (stage == VMG_VERTEX) pipe->bind_vs_state(pipe, cso);
            else if (stage == VMG_FRAGMENT) pipe->bind_fs_state(pipe, cso);
            else pipe->bind_compute_state(pipe, cso);
            dev->fold_cso[stage] = want;
        }
        if (want) {
            vmg_fold_table(dev, stage, sh, dev->fold_table[stage]);
            struct pipe_constant_buffer fc = { .buffer = NULL, .buffer_offset = 0, .buffer_size = VMG_FOLD_TABLE_BYTES,
                                               .user_buffer = dev->fold_table[stage] };
            pipe->set_constant_buffer(pipe, gs, VMG_FOLD_UBO, &fc);
        }
    }
    // Constant buffer 0: system values (buffer bases, grid, threadgroup offsets, sample count).
    uint32_t *header = dev->sysvals[stage];
    memset(header, 0, VMG_SYSVAL_HEADER);
    // Buffers this shader may write: buffer textures over them copy in again (vmg_texture_sync), pushes read them
    // synchronized.
    for (uint32_t w = r->buffers_written & r->buffers_used; w; w &= w - 1) {
        vmg_resource *res = b->res[__builtin_ctz(w)];
        if (res) res->gpu_writes++;
    }
    // Push window: the bytes of the small constant buffers, from the bound buffer (a setBytes chunk or a buffer).
    for (uint32_t p = r->push_slots; p; p &= p - 1) {
        unsigned slot = __builtin_ctz(p), size = r->push_size[slot];
        uint8_t *dst = (uint8_t *)header + VMG_SYSVAL_HEADER + r->push_offset[slot];
        vmg_resource *res = b->res[slot];
        size_t off = b->buffers[slot].buffer_offset;
        if (!res || !res->res || off >= res->res->width0) { memset(dst, 0, size); continue; }
        unsigned n = (unsigned)MIN2((size_t)size, res->res->width0 - off);
        if (res->gpu_writes) {
            // The GPU may have written it (blit, compute): a mapped read waits for those writes.
            struct pipe_box box;
            u_box_1d((int)off, (int)n, &box);
            struct pipe_transfer *x = NULL;
            const uint8_t *m = pipe->buffer_map(pipe, res->res, 0, PIPE_MAP_READ, &box, &x);
            if (m) { memcpy(dst, m, n); pipe->buffer_unmap(pipe, x); } else memset(dst, 0, n);
        } else {
            const uint8_t *src = res->user_ptr && !res->cpu_access ? (const uint8_t *)res->user_ptr : (const uint8_t *)res->map;
            if (src) memcpy(dst, src + off, n); else memset(dst, 0, n);
        }
        if (n < size) memset(dst + n, 0, size - n);
    }
    if (extra_header) memcpy(header, extra_header, extra_words * 4);
    header[12] = dev->pass.samples ? dev->pass.samples : 1;
    header[15] = 0;
    for (unsigned i = 0; i < VMG_MAX_TEXTURES; i++)
        if (b->textures[i]) header[15] |= 1u << i;
    struct pipe_shader_buffer ssbo[VMG_MAX_BUFFERS];
    static int base_on = -1;
    if (base_on < 0) base_on = getenv("VMG_SSBO_BASE") != NULL;
    unsigned align_req = base_on ? MAX2(dev->screen->caps.shader_buffer_offset_alignment, 4) : 4;
    uint32_t used = r->buffers_used;
    unsigned count = used ? 32 - __builtin_clz(used) : 0;
    for (unsigned i = 0; i < count; i++) {
        ssbo[i] = b->buffers[i];
        if (!(used & (1u << i)) || !ssbo[i].buffer) { memset(&ssbo[i], 0, sizeof ssbo[i]); continue; }
        unsigned off = ssbo[i].buffer_offset, aligned = off & ~(align_req - 1);
        header[16 + i] = off - aligned;
        ssbo[i].buffer_offset = aligned;
        ssbo[i].buffer_size = ssbo[i].buffer->width0 - aligned;
    }
    pipe->set_shader_buffers(pipe, gs, 0, count, count ? ssbo : NULL, r->buffers_written);
    static int trace = -1;
    if (trace < 0) trace = getenv("VMG_TRACE") != NULL;
    if (trace)
        for (unsigned i = 0; i < count; i++)
            fprintf(stderr, "vmg: stage %d ssbo %u res %p off %u size %u base %u\n", stage, i, (void *)ssbo[i].buffer,
                    ssbo[i].buffer_offset, ssbo[i].buffer_size, header[16 + i]);
    struct pipe_constant_buffer cb = { .buffer = NULL, .buffer_offset = 0,
                                       .buffer_size = VMG_SYSVAL_HEADER + (r->push_slots ? VMG_PUSH_WINDOW : 0), .user_buffer = header };
    pipe->set_constant_buffer(pipe, gs, 0, &cb);
    if (sh->pool_buffer) {
        struct pipe_constant_buffer pc = { .buffer = sh->pool_buffer, .buffer_offset = 0, .buffer_size = sh->pool_buffer->width0 };
        pipe->set_constant_buffer(pipe, gs, 1, &pc);
    }
    // Textures (sampler views) and images.
    struct pipe_sampler_view *views[VMG_MAX_TEXTURES] = {0};
    uint32_t tused = r->textures_used;
    unsigned tcount = tused ? 32 - __builtin_clz(tused) : 0;
    for (unsigned i = 0; i < tcount; i++) {
        vmg_texture *t = b->textures[i];
        if (!t || !(tused & (1u << i))) continue;
        // first: a pooled 4:2:0 copy (VMG_YCBCR_BUDGET_MB) may change the texture's resource
        if (t->surface_copy && !vmg_texture_sync(dev, t, true)) {   // also inside a pass: CoreAnimation samples them in draws
            dev->bind_failed = true;
            continue;
        }
        if (!t->view) {
            vmg_texture_realize(dev, t);
            struct pipe_sampler_view tmpl = {0};
            tmpl.format = t->format;
            tmpl.target = t->target;
            tmpl.swizzle_r = t->swizzle[0]; tmpl.swizzle_g = t->swizzle[1]; tmpl.swizzle_b = t->swizzle[2]; tmpl.swizzle_a = t->swizzle[3];
            if (t->target == PIPE_BUFFER) {
                tmpl.u.buf.offset = t->buf_view_offset;
                tmpl.u.buf.size = t->buf_view_size ? t->buf_view_size : t->res->width0;
            } else {
                tmpl.u.tex.first_level = t->first_level; tmpl.u.tex.last_level = t->last_level;
                tmpl.u.tex.first_layer = t->first_layer; tmpl.u.tex.last_layer = t->last_layer;
            }
            t->view = vmg_safe_alloc_on() && vmg_step_fails() ? NULL
                                                              : pipe->create_sampler_view(pipe, t->fold_res ? t->fold_res : t->res, &tmpl);
            if (!t->view && vmg_safe_alloc_on()) {
                dev->bind_failed = true;
                dev->failures++;
            }
        }
        views[i] = t->view;
    }
    pipe->set_sampler_views(pipe, gs, 0, tcount, 0, views);
    uint32_t iused = r->textures_written;
    if (iused) {
        struct pipe_image_view img[VMG_MAX_TEXTURES];
        unsigned icount = 32 - __builtin_clz(iused);
        memset(img, 0, sizeof img);
        for (unsigned i = 0; i < icount; i++) {
            vmg_texture *t = b->textures[i];
            if (!t || !(iused & (1u << i))) continue;
            img[i].resource = t->res;
            img[i].format = t->format;
            img[i].access = img[i].shader_access = PIPE_IMAGE_ACCESS_READ_WRITE;
            if (t->target == PIPE_BUFFER) { img[i].u.buf.offset = t->buf_view_offset; img[i].u.buf.size = t->buf_view_size ? t->buf_view_size : t->res->width0; }
            else {
                img[i].u.tex.level = t->first_level;
                img[i].u.tex.first_layer = t->first_layer;
                img[i].u.tex.last_layer = t->last_layer;
                img[i].u.tex.single_layer_view = t->first_layer == t->last_layer && t->res->array_size > 1;
            }
        }
        pipe->set_shader_images(pipe, gs, 0, icount, 0, img);
    }
    // Samplers: Metal slots, then the shader's constexpr samplers.
    void *samplers[32] = {0};
    unsigned scount = 0;
    for (unsigned i = 0; i < VMG_MAX_SAMPLERS; i++) {
        if (!(r->samplers_used & (1u << i))) continue;
        samplers[i] = b->samplers[i] ? b->samplers[i]->cso : dev->sampler_default;
        scount = i + 1;
    }
    for (unsigned i = 0; i < r->constexpr_samplers; i++) {
        samplers[VMG_CONSTEXPR_SAMPLER_BASE + i] = sh->constexpr_samplers[i] ? sh->constexpr_samplers[i]->cso : dev->sampler_default;
        scount = VMG_CONSTEXPR_SAMPLER_BASE + i + 1;
    }
    for (unsigned i = 0; i < scount; i++) if (!samplers[i]) samplers[i] = dev->sampler_default;
    if (scount) pipe->bind_sampler_states(pipe, gs, 0, scount, samplers);
    if (trace && scount)
        for (unsigned i = 0; i < scount; i++)
            fprintf(stderr, "vmg: stage %d sampler %u %p%s\n", stage, i, samplers[i], samplers[i] == dev->sampler_default ? " (default)" : "");
}

static void flush_raster(vmg_device *dev)
{
    if (!dev->raster_dirty) return;
    struct hash_entry *he = _mesa_hash_table_search(dev->raster_cache, &dev->raster);
    void *cso;
    if (he) cso = he->data;
    else {
        struct pipe_rasterizer_state *key = malloc(sizeof *key);
        *key = dev->raster;
        cso = dev->pipe->create_rasterizer_state(dev->pipe, key);
        _mesa_hash_table_insert(dev->raster_cache, key, cso);
    }
    dev->pipe->bind_rasterizer_state(dev->pipe, cso);
    dev->raster_cso = cso;
    dev->raster_dirty = false;
}

static enum mesa_prim prim_of(uint8_t p)
{
    // MTLPrimitiveType: Point 0, Line 1, LineStrip 2, Triangle 3, TriangleStrip 4
    static const enum mesa_prim m[5] = { MESA_PRIM_POINTS, MESA_PRIM_LINES, MESA_PRIM_LINE_STRIP, MESA_PRIM_TRIANGLES, MESA_PRIM_TRIANGLE_STRIP };
    return p < 5 ? m[p] : MESA_PRIM_TRIANGLES;
}

// P5: the pass's first draw writes constant colours over the whole framebuffer with nothing else going on: a clear.
static bool draw_as_clear(vmg_device *dev, const vmg_render_pipeline *p, const struct pipe_scissor_state *bounds)
{
    uint32_t mask, bits[VMG_MAX_COLOR][4];
    const struct pipe_framebuffer_state *fb = &dev->fb;
    if (dev->pass_draws != 0 || dev->dsa || dev->visibility_mode || p->desc.alpha_to_coverage || dev->raster.cull_face != PIPE_FACE_NONE ||
        fb->samples > 1 || !vmg_bounds_clear_colors(p->desc.fragment, &mask, bits))
        return false;
    if (bounds->minx != 0 || bounds->miny != 0 || bounds->maxx < fb->width || bounds->maxy < fb->height) return false;
    unsigned buffers = 0;
    for (unsigned i = 0; i < fb->nr_cbufs; i++) {
        if (!fb->cbufs[i].texture) continue;
        const vmg_color_attachment *c = &p->desc.color[i];
        if (!(mask & (1u << i))) {
            if (c->write_mask) return false;   // written by something we do not know
            continue;
        }
        if (c->write_mask == 0) continue;     // not written: untouched by the draw too
        if (c->enabled || c->write_mask != 0xf) return false;
        buffers |= PIPE_CLEAR_COLOR0 << i;
    }
    if (!buffers) return false;
    for (unsigned i = 0; i < fb->nr_cbufs; i++) {
        if (!(buffers & (PIPE_CLEAR_COLOR0 << i))) continue;
        union pipe_color_union cc;
        memcpy(cc.ui, bits[i], sizeof cc.ui);   // float outputs clear float/unorm targets, integer bits integer ones
        dev->pipe->clear(dev->pipe, PIPE_CLEAR_COLOR0 << i, 0, 0, NULL, &cc, 0, 0);
    }
    return true;
}

static void cmd_draw(vmg_device *dev, const vmg_draw_info *d);

void vmg_cmd_draw(vmg_device *dev, const vmg_draw_info *d)
{
    uint64_t t0 = stage_now();
    cmd_draw(dev, d);
    if (t0) dev->stats.draw_abs += mach_absolute_time() - t0;
}

static void cmd_draw(vmg_device *dev, const vmg_draw_info *d)
{
    dev->stats.draws++;
    vmg_render_pipeline *p = dev->pipeline;
    if (!p || !p->desc.vertex) return;
    struct pipe_context *pipe = dev->pipe;
    // P4: a scissor from the draw's vertices, so the batch (and its tile loads/stores) covers only what is drawn.
    struct pipe_scissor_state bounds;
    uint64_t t0 = stage_now();
    bool bounded = vmg_bounds_draw(dev, p, d, &bounds);
    if (t0) dev->stats.bounds_abs += mach_absolute_time() - t0;
    dmg_draw(dev, bounded ? &bounds : NULL);
    if (bounded && draw_as_clear(dev, p, &bounds)) {
        dev->pass_draws++;
        dev->stats.clear_draws++;
        __atomic_fetch_add(&g_clear_draws, 1, __ATOMIC_RELAXED);
        return;
    }
    dev->pass_draws++;
    bool bounds_known = bounded;
    bounded = bounded && (bounds.minx != dev->scissor.minx || bounds.miny != dev->scissor.miny ||
                          bounds.maxx != dev->scissor.maxx || bounds.maxy != dev->scissor.maxy);
    if (bounded) {
        uint64_t full = (uint64_t)(dev->scissor.maxx - dev->scissor.minx) * (dev->scissor.maxy - dev->scissor.miny);
        uint64_t saved = full - (uint64_t)(bounds.maxx - bounds.minx) * (bounds.maxy - bounds.miny);
        dev->stats.bounded_draws++;
        dev->stats.bounded_px += saved;
        __atomic_fetch_add(&g_bounded_draws, 1, __ATOMIC_RELAXED);
        __atomic_fetch_add(&g_bounded_px, saved, __ATOMIC_RELAXED);
        pipe->set_scissor_states(pipe, 0, 1, &bounds);
    }
    flush_raster(dev);
    t0 = stage_now();
    dev->bind_failed = false;
    bind_stage(dev, VMG_VERTEX, p->desc.vertex, NULL, 0);
    if (p->desc.fragment) bind_stage(dev, VMG_FRAGMENT, p->desc.fragment, NULL, 0);
    if (t0) dev->stats.bind_abs += mach_absolute_time() - t0;
    if (dev->bind_failed) {   // a texture it samples has no contents (counted in dev->failures)
        if (bounded) pipe->set_scissor_states(pipe, 0, 1, &dev->scissor);
        return;
    }
    static int trace_cb = -1;
    if (trace_cb < 0) trace_cb = getenv("VMG_TRACE_CB") != NULL;
    if (trace_cb) {
        const char *n = p->desc.fragment ? p->desc.fragment->name : p->desc.vertex->name;
        unsigned i = 0;
        while (i < dev->cb_fs_count && strcmp(dev->cb_fs[i], n)) i++;
        if (i == dev->cb_fs_count && i < 24) dev->cb_fs[dev->cb_fs_count++] = n;
        dev->cb_draws++;
    }
    static int trace_draw = -1;   // VMG_TRACE_DRAW=2: passes and sampled IOSurfaces only (light enough for animations)
    if (trace_draw < 0) trace_draw = getenv("VMG_TRACE_DRAW") ? atoi(getenv("VMG_TRACE_DRAW")) : 0;
    if (trace_draw == 1) {
        const vmg_color_attachment *c = &p->desc.color[0];
        fprintf(stderr, "vmg: draw %s/%s prim %u count %u inst %u blend %d %u,%u,%u,%u op %u,%u mask %x scissor %u,%u-%u,%u%s%s",
                p->desc.vertex->name, p->desc.fragment ? p->desc.fragment->name : "-", d->primitive, d->count,
                d->instance_count, c->enabled, c->src_rgb, c->dst_rgb, c->src_alpha, c->dst_alpha, c->rgb_op, c->alpha_op,
                c->write_mask, dev->scissor.minx, dev->scissor.miny, dev->scissor.maxx, dev->scissor.maxy,
                dev->dsa ? " dsa" : "", p->fs_variant ? " variant" : "");
        for (unsigned i = 1; i < VMG_MAX_COLOR; i++) {
            const vmg_color_attachment *ci = &p->desc.color[i];
            if (ci->format) fprintf(stderr, " c%u fmt %u blend %d %u,%u,%u,%u op %u,%u mask %x", i, ci->format, ci->enabled, ci->src_rgb,
                                    ci->dst_rgb, ci->src_alpha, ci->dst_alpha, ci->rgb_op, ci->alpha_op, ci->write_mask);
        }
        if (bounded) fprintf(stderr, " bounds %u,%u-%u,%u", bounds.minx, bounds.miny, bounds.maxx, bounds.maxy);
        else if (bounds_known) fprintf(stderr, " bounds full");
        else if (p->desc.vertex->bounds) fprintf(stderr, " bounds ? (%s)", vmg_bounds_why());
        fprintf(stderr, "\n");
    }
    // Vertex buffers: the vertex stage's buffer slots the vertex descriptor reads.
    struct pipe_vertex_buffer vb[VMG_MAX_VERTEX_ATTRIBS];
    memset(vb, 0, sizeof vb);
    for (unsigned i = 0; i < p->velem_buffers; i++) {
        const struct pipe_shader_buffer *sb = &dev->stage[VMG_VERTEX].buffers[p->velem_buffer[i]];
        vb[i].buffer.resource = sb->buffer;
        vb[i].buffer_offset = sb->buffer_offset;
    }
    if (p->velem_buffers) pipe->set_vertex_buffers(pipe, p->velem_buffers, vb);

    struct pipe_draw_info info = {0};
    info.mode = prim_of(d->primitive);
    info.start_instance = d->base_instance;
    info.instance_count = MAX2(d->instance_count, 1);
    struct pipe_draw_start_count_bias draw = { .start = d->start, .count = d->count, .index_bias = 0 };
    if (d->index_buffer) {
        info.index_size = d->index_size;
        info.index.resource = d->index_buffer->res;
        info.primitive_restart = true;   // Metal always restarts strips at the all-ones index
        info.restart_index = d->index_size == 2 ? 0xffff : 0xffffffff;
        draw.start = (unsigned)(d->index_offset / d->index_size);
        draw.index_bias = d->base_vertex;
    }
    struct pipe_draw_indirect_info ind = {0};
    if (d->indirect) {
        ind.buffer = d->indirect->res;
        ind.offset = (unsigned)d->indirect_offset;
        ind.draw_count = 1;
        ind.stride = d->index_buffer ? 20 : 16;
    }
    t0 = stage_now();
    pipe->draw_vbo(pipe, &info, 0, d->indirect ? &ind : NULL, &draw, 1);
    if (t0) dev->stats.vbo_abs += mach_absolute_time() - t0;
    stage_images_written(dev, VMG_VERTEX, p->desc.vertex);
    if (p->desc.fragment) stage_images_written(dev, VMG_FRAGMENT, p->desc.fragment);
    if (bounded) pipe->set_scissor_states(pipe, 0, 1, &dev->scissor);
}

void vmg_cmd_dispatch(vmg_device *dev, const vmg_dispatch_info *d)
{
    dev->stats.dispatches++;
    vmg_shader *k = d->pipeline->kernel;
    struct pipe_context *pipe = dev->pipe;
    uint32_t header[16] = {0};
    header[13] = d->tile[0];   // byte 52: tile width (tile dispatches)
    header[14] = d->tile[1];   // byte 56: tile height
    // Threadgroup arguments, packed after the shader's static threadgroup memory.
    uint32_t off = align(k->refl.static_shared, 16), dyn = 0;
    for (unsigned i = 0; i < 8; i++) {
        header[i] = off + dyn;
        if (k->refl.dynamic_shared_slots & (1u << i)) dyn += align(d->shared_sizes[i], 16);
    }
    for (unsigned i = 0; i < 3; i++) {
        uint32_t th = MAX2(d->threads[i], 1);
        header[8 + i] = d->grid[0] ? d->grid[i] : MAX2(d->groups[i], 1) * th;
    }
    pipe->bind_compute_state(pipe, k->cso);
    dev->fold_cso[VMG_COMPUTE] = NULL;
    dev->bind_failed = false;
    bind_stage(dev, VMG_COMPUTE, k, header, 16);
    if (dev->bind_failed) return;
    struct pipe_grid_info g = {0};
    g.work_dim = 3;
    for (unsigned i = 0; i < 3; i++) {
        g.block[i] = MAX2(d->threads[i], 1);
        if (d->grid[0]) {
            uint32_t total = MAX2(d->grid[i], 1);
            g.grid[i] = DIV_ROUND_UP(total, g.block[i]);
            g.last_block[i] = total % g.block[i];
        } else g.grid[i] = MAX2(d->groups[i], 1);
    }
    g.variable_shared_mem = dyn;
    if (d->indirect) { g.indirect = d->indirect->res; g.indirect_offset = (unsigned)d->indirect_offset; }
    pipe->launch_grid(pipe, &g);
    stage_images_written(dev, VMG_COMPUTE, k);
    // As after render passes: nothing of the kernel stays bound once it may be released.
    pipe->bind_compute_state(pipe, NULL);
    pipe->set_sampler_views(pipe, MESA_SHADER_COMPUTE, 0, 0, VMG_MAX_TEXTURES, NULL);
    pipe->set_shader_buffers(pipe, MESA_SHADER_COMPUTE, 0, VMG_MAX_BUFFERS, NULL, 0);
    pipe->set_shader_images(pipe, MESA_SHADER_COMPUTE, 0, 0, VMG_MAX_TEXTURES, NULL);
}

// ---- Blits ----------------------------------------------------------------------------------------------------------

void vmg_cmd_copy_buffer(vmg_device *dev, vmg_resource *src, size_t so, vmg_resource *dst, size_t doff, size_t size)
{
    dev->stats.blits++;
    struct pipe_box box;
    u_box_1d((int)so, (int)size, &box);
    dst->gpu_writes++;
    dev->pipe->resource_copy_region(dev->pipe, dst->res, 0, (unsigned)doff, 0, 0, src->res, 0, &box);
}

void vmg_cmd_fill_buffer(vmg_device *dev, vmg_resource *dst, size_t off, size_t size, uint8_t value)
{
    dev->stats.blits++;
    uint32_t v = value * 0x01010101u;
    dst->gpu_writes++;
    if (!(off & 3) && !(size & 3)) dev->pipe->clear_buffer(dev->pipe, dst->res, (unsigned)off, (unsigned)size, &v, 4);
    else dev->pipe->clear_buffer(dev->pipe, dst->res, (unsigned)off, (unsigned)size, &value, 1);
}

void vmg_cmd_copy_texture(vmg_device *dev, vmg_texture *src, unsigned ss, unsigned sl, uint32_t sx, uint32_t sy, uint32_t sz,
                          uint32_t w, uint32_t h, uint32_t d, vmg_texture *dst, unsigned ds, unsigned dl, uint32_t dx, uint32_t dy, uint32_t dz)
{
    dev->stats.blits++;
    static int trace_draw = -1;
    if (trace_draw < 0) trace_draw = getenv("VMG_TRACE_DRAW") != NULL;
    if (trace_draw)
        fprintf(stderr, "vmg: copy %p (%u,%u) %ux%u -> %p (%u,%u)\n", (void *)src, sx, sy, w, h, (void *)dst, dx, dy);
    if (!vmg_texture_sync(dev, src, true) || !vmg_texture_pooled_ready(dev, dst)) return;
    struct pipe_box box;
    unsigned slayer = src->res->target == PIPE_TEXTURE_3D ? sz : src->first_layer + ss;
    unsigned dlayer = dst->res->target == PIPE_TEXTURE_3D ? dz : dst->first_layer + ds;
    u_box_3d((int)sx, (int)sy, (int)slayer, (int)w, (int)h, (int)MAX2(d, 1), &box);
    // Panfrost's resource_copy_region is the generic CPU copy: it maps both textures (submits and waits for the GPU
    // work on them) and reads write-combined memory. Same-format copies between colour textures the GPU can render
    // go through the blitter instead, in GPU order (VMG_CPU_TEXTURE_COPY=1: always the CPU copy).
    static int cpu_copy = -1;
    if (cpu_copy < 0) cpu_copy = getenv("VMG_CPU_TEXTURE_COPY") != NULL;
    // (a folded source's in-place resource cannot be sampled: its rows are copied on the CPU)
    bool gpu_copy = dev->panfrost && !cpu_copy && !src->fold && src->res != dst->res && src->res->format == dst->res->format &&
                    src->res->nr_samples <= 1 && dst->res->nr_samples <= 1 &&
                    !util_format_is_depth_or_stencil(src->res->format) && !util_format_is_compressed(src->res->format) &&
                    dev->screen->is_format_supported(dev->screen, dst->res->format, dst->res->target, 0, 0, PIPE_BIND_RENDER_TARGET) &&
                    dev->screen->is_format_supported(dev->screen, src->res->format, src->res->target, 0, 0, PIPE_BIND_SAMPLER_VIEW);
    if (gpu_copy) {
        struct pipe_blit_info b = {0};
        b.src.resource = src->res; b.src.format = src->res->format; b.src.level = src->first_level + sl; b.src.box = box;
        b.dst.resource = dst->res; b.dst.format = dst->res->format; b.dst.level = dst->first_level + dl;
        u_box_3d((int)dx, (int)dy, (int)dlayer, (int)w, (int)h, (int)MAX2(d, 1), &b.dst.box);
        b.mask = util_format_get_mask(src->res->format);
        b.filter = PIPE_TEX_FILTER_NEAREST;
        dev->pipe->blit(dev->pipe, &b);
    } else if (util_format_get_blocksize(src->res->format) == util_format_get_blocksize(dst->res->format) &&
        src->res->nr_samples == dst->res->nr_samples)
        dev->pipe->resource_copy_region(dev->pipe, dst->res, dst->first_level + dl, dx, dy, dlayer, src->res, src->first_level + sl, &box);
    else {
        struct pipe_blit_info b = {0};
        b.src.resource = src->res; b.src.format = src->format; b.src.level = src->first_level + sl; b.src.box = box;
        b.dst.resource = dst->res; b.dst.format = dst->format; b.dst.level = dst->first_level + dl;
        u_box_3d((int)dx, (int)dy, (int)dlayer, (int)w, (int)h, (int)MAX2(d, 1), &b.dst.box);
        b.mask = util_format_get_mask(src->format);
        b.filter = PIPE_TEX_FILTER_NEAREST;
        dev->pipe->blit(dev->pipe, &b);
    }
    dmg_note(dev, dst, dl, dst->res->target == PIPE_TEXTURE_3D ? 0 : ds, dy, dy + h);
    vmg_texture_written(dev, dst);
}

void vmg_cmd_copy_buffer_to_texture(vmg_device *dev, vmg_resource *src, size_t off, size_t row_pitch, size_t image_pitch,
                                    vmg_texture *dst, unsigned slice, unsigned level, uint32_t x, uint32_t y, uint32_t z,
                                    uint32_t w, uint32_t h, uint32_t d)
{
    dev->stats.blits++;
    if (!vmg_texture_pooled_ready(dev, dst)) return;
    // Read the buffer through a synchronized map (waits for earlier GPU writes to it), then upload.
    struct pipe_box sbox;
    u_box_1d((int)off, (int)(image_pitch * MAX2(d, 1) ? image_pitch * MAX2(d, 1) : row_pitch * h), &sbox);
    if (sbox.x + sbox.width > (int)src->res->width0) sbox.width = (int)src->res->width0 - sbox.x;
    struct pipe_transfer *x0 = NULL;
    uint8_t *data = dev->pipe->buffer_map(dev->pipe, src->res, 0, PIPE_MAP_READ, &sbox, &x0);
    if (!data) return;
    vmg_texture_write(dev, dst, level, slice, x, y, z, w, h, d, data, row_pitch, image_pitch ? image_pitch : row_pitch * h);
    dev->pipe->buffer_unmap(dev->pipe, x0);
    dmg_note(dev, dst, level, dst->res->target == PIPE_TEXTURE_3D ? 0 : slice, y, y + h);
    vmg_texture_written(dev, dst);
}

void vmg_cmd_copy_texture_to_buffer(vmg_device *dev, vmg_texture *src, unsigned slice, unsigned level, uint32_t x, uint32_t y,
                                    uint32_t z, uint32_t w, uint32_t h, uint32_t d, vmg_resource *dst, size_t off,
                                    size_t row_pitch, size_t image_pitch)
{
    dev->stats.blits++;
    if (!vmg_texture_sync(dev, src, true)) return;
    struct pipe_box dbox;
    size_t total = image_pitch ? image_pitch * MAX2(d, 1) : row_pitch * h;
    u_box_1d((int)off, (int)MIN2(total, dst->res->width0 - off), &dbox);
    struct pipe_transfer *x0 = NULL;
    dst->gpu_writes++;
    uint8_t *out = dev->pipe->buffer_map(dev->pipe, dst->res, 0, PIPE_MAP_WRITE, &dbox, &x0);
    if (!out) return;
    vmg_texture_read(dev, src, level, slice, x, y, z, w, h, d, out, row_pitch, image_pitch ? image_pitch : row_pitch * h);
    dev->pipe->buffer_unmap(dev->pipe, x0);
}

void vmg_cmd_generate_mipmaps(vmg_device *dev, vmg_texture *t)
{
    dev->stats.blits++;
    util_gen_mipmap(dev->pipe, t->res, t->format, t->first_level, t->last_level, t->first_layer, t->last_layer,
                    PIPE_TEX_FILTER_LINEAR);
}

void vmg_cmd_barrier(vmg_device *dev)
{
    if (dev->pipe->memory_barrier) dev->pipe->memory_barrier(dev->pipe, PIPE_BARRIER_ALL);
    if (dev->pipe->texture_barrier && dev->in_pass) dev->pipe->texture_barrier(dev->pipe, PIPE_TEXTURE_BARRIER_SAMPLER);
}

// ---- Submission -----------------------------------------------------------------------------------------------------

struct vmg_fence_ext { struct vmg_fence base; vis_entry *vis; unsigned vis_count; bool resolved; };

void vmg_flush(vmg_device *dev, vmg_fence **out)
{
    copy_out_all(dev);
    dev->copy_epoch++;
    if (dev->cb_draws) {
        char line[512];
        int len = 0;
        for (unsigned i = 0; i < dev->cb_fs_count && len < (int)sizeof line - 1; i++)
            len += snprintf(line + len, sizeof line - (size_t)len, "%s%s", i ? " " : "", dev->cb_fs[i]);
        static int every = -1;   // VMG_TRACE_CB=2: every command buffer, not only when the set changes
        if (every < 0) every = getenv("VMG_TRACE_CB") && atoi(getenv("VMG_TRACE_CB")) >= 2;
        if (every || strcmp(line, dev->cb_last)) {
            fprintf(stderr, "vmg: cb: %u draws: %s\n", dev->cb_draws, line);
            memcpy(dev->cb_last, line, sizeof line);
        }
        dev->cb_fs_count = dev->cb_draws = 0;
    }
    struct pipe_fence_handle *f = NULL;
    bool pool = vmg_ycbcr_budget() != 0;
    dev->pipe->flush(dev->pipe, out || g_vis_count || pool ? &f : NULL, 0);
    if (pool) {
        // the pool's copies sampled by this flush are busy until its fence signals (cvt_retire)
        if (dev->retire_count == ARRAY_SIZE(dev->retire)) cvt_retire(dev, dev->retire[0].n);
        dev->flushes++;
        dev->retire[dev->retire_count].n = dev->flushes;
        dev->retire[dev->retire_count].f = NULL;
        dev->screen->fence_reference(dev->screen, &dev->retire[dev->retire_count++].f, f);
        for (struct vmg_cvt *c = dev->cvts; c; c = c->next)
            if (c->owner) cvt_unlease(dev, c);
        cvt_retire(dev, 0);
        if (clock_gettime_nsec_np(CLOCK_MONOTONIC) - dev->cvt_lease_ns > 1000000000ull) cvt_trim(dev, 0, true);
    }
    vmg_res_report(dev);
    struct vmg_fence_ext *fe = NULL;
    if (out || g_vis_count) {
        fe = calloc(1, sizeof *fe);
        __atomic_add_fetch(&vmg_live_fences, 1, __ATOMIC_RELAXED);
        fe->base.fence = f;
        fe->vis = g_vis; fe->vis_count = g_vis_count;
        g_vis = NULL; g_vis_count = g_vis_cap = 0;
    }
    if (out) *out = &fe->base;
    else if (fe) {
        // Visibility results with no fence to wait on: wait now.
        vmg_fence_wait(dev, &fe->base, UINT64_MAX);
        vmg_fence_release(dev, &fe->base);
    } else if (f) {
        dev->screen->fence_reference(dev->screen, &f, NULL);
    }
}

static void resolve_visibility(vmg_device *dev, struct vmg_fence_ext *fe)
{
    if (fe->resolved) return;
    fe->resolved = true;
    // Metal: the value at an offset is the result of all the draws that used it in the pass (zeroed first).
    for (unsigned i = 0; i < fe->vis_count; i++) if (fe->vis[i].buffer && fe->vis[i].buffer->map)
        memset((uint8_t *)fe->vis[i].buffer->map + fe->vis[i].offset, 0, 8);
    for (unsigned i = 0; i < fe->vis_count; i++) {
        vis_entry *e = &fe->vis[i];
        union pipe_query_result r = {0};
        if (dev->pipe->get_query_result(dev->pipe, e->q, true, &r) && e->buffer && e->buffer->map) {
            e->buffer->gpu_writes++;
            uint64_t *slot = (uint64_t *)((uint8_t *)e->buffer->map + e->offset);
            if (e->boolean) *slot = *slot || r.b;
            else *slot += r.u64;
        }
        dev->pipe->destroy_query(dev->pipe, e->q);
    }
    free(fe->vis);
    fe->vis = NULL;
    fe->vis_count = 0;
}

bool vmg_fence_wait(vmg_device *dev, vmg_fence *fence, uint64_t timeout_ns)
{
    if (!fence) return true;
    struct vmg_fence_ext *fe = (struct vmg_fence_ext *)fence;
    bool done = !fence->fence || dev->screen->fence_finish(dev->screen, NULL, fence->fence, timeout_ns);
    if (done) resolve_visibility(dev, fe);
    return done;
}

bool vmg_fence_wait_gpu(vmg_device *dev, vmg_fence *fence, uint64_t timeout_ns)
{
    // fence_finish only touches the screen (thread safe), never the pipe_context.
    return !fence || !fence->fence || dev->screen->fence_finish(dev->screen, NULL, fence->fence, timeout_ns);
}

uint32_t vmg_surface_promise(vmg_device *dev, const uint32_t *surface_ids, unsigned count)
{
    uint32_t h = 0;
    if (!dev->panfrost || !count || count > 16 || drmSurfacePromiseXNU(dev->fd, surface_ids, count, 0, &h)) return 0;
    return h;
}

void vmg_surface_damage(vmg_device *dev, const uint32_t *surface_ids, unsigned count)
{
    while (dev->panfrost && !dev->dmg_off && count) {
        uint32_t r[16][4];   // struct vgpu_damage_rect: surface_id, y0, y1, pad
        unsigned n = MIN2(count, (unsigned)ARRAY_SIZE(r));
        for (unsigned k = 0; k < n; k++) {
            r[k][0] = surface_ids[k]; r[k][1] = 0; r[k][2] = ~0u; r[k][3] = 0;
            for (unsigned i = 0; i < dev->dmg_count; i++)
                if (dev->dmg[i].id == surface_ids[k]) { r[k][1] = dev->dmg[i].y0; r[k][2] = dev->dmg[i].y1; }
        }
        if (drmSurfaceDamageXNU(dev->fd, r, n)) dev->dmg_off = true;   // the kernel does not take them: stop asking
        surface_ids += n;
        count -= n;
    }
    dev->dmg_count = 0;
}

void vmg_surface_damage_reset(vmg_device *dev)
{
    dev->dmg_count = 0;
}

void vmg_surface_promise_resolve(vmg_device *dev, uint32_t promise, vmg_fence *fence)
{
    if (!promise) return;
    // Panfrost's fence is a syncobj holding the fence of the flush's last job (pan_fence.h).
    struct pipe_fence_handle *f = fence ? fence->fence : NULL;
    if (f && !drmSyncobjCopyXNU(dev->fd, promise, f->syncobj)) drmSyncobjReleaseXNU(dev->fd, promise);
    else drmSyncobjDestroy(dev->fd, promise);   // destroying it signals the promise at once
}

bool vmg_fence_has_results(vmg_fence *fence)
{
    return fence && ((struct vmg_fence_ext *)fence)->vis_count;
}

void vmg_fence_release(vmg_device *dev, vmg_fence *fence)
{
    if (!fence) return;
    struct vmg_fence_ext *fe = (struct vmg_fence_ext *)fence;
    if (fe->vis_count) { vmg_fence_wait(dev, fence, UINT64_MAX); }
    if (fence->fence) dev->screen->fence_reference(dev->screen, &fence->fence, NULL);
    free(fe);
    __atomic_sub_fetch(&vmg_live_fences, 1, __ATOMIC_RELAXED);
}

void vmg_cmd_dispatch_tile(vmg_device *dev, vmg_compute_pipeline *kernel, uint32_t tile_w, uint32_t tile_h, const uint32_t threads[3])
{
    if (!dev->in_pass || !kernel) return;
    vmg_pass_desc saved = dev->pass;
    vmg_render_pipeline *pipeline = dev->pipeline;
    vmg_dsa *dsa = dev->dsa;
    struct pipe_rasterizer_state raster = dev->raster;
    struct pipe_viewport_state viewport = dev->viewport;
    struct pipe_scissor_state scissor = dev->scissor;
    bool scissor_set = dev->scissor_set;
    uint32_t w = dev->fb.width, h = dev->fb.height;
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) dmg_note(dev, saved.color[i].texture, saved.color[i].level, saved.color[i].slice, 0, ~0u);
    // 1. end the pass keeping every attachment
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) if (dev->pass.color[i].texture) dev->pass.color[i].store = VMG_STORE_STORE;
    if (dev->pass.depth.texture) dev->pass.depth.store = VMG_STORE_STORE;
    if (dev->pass.stencil.texture) dev->pass.stencil.store = VMG_STORE_STORE;
    vmg_cmd_end_pass(dev);
    // the rendered attachments are read as images, and the kernel's image writes are loaded by the pass that follows:
    // Gallium orders neither without a barrier (G2 kept the unmodified pattern on the phone)
    if (dev->pipe->memory_barrier) dev->pipe->memory_barrier(dev->pipe, PIPE_BARRIER_ALL);
    // 2. the tile kernel: one threadgroup per tile, attachments as images
    for (unsigned i = 0; i < VMG_MAX_COLOR && VMG_TILE_IMAGE_BASE + i < VMG_MAX_TEXTURES; i++)
        if (saved.color[i].texture) vmg_cmd_set_texture(dev, VMG_COMPUTE, VMG_TILE_IMAGE_BASE + i, saved.color[i].texture);
    tile_w = MAX2(tile_w, 1); tile_h = MAX2(tile_h, 1);
    vmg_dispatch_info d = {0};
    d.pipeline = kernel;
    d.groups[0] = DIV_ROUND_UP(w, tile_w); d.groups[1] = DIV_ROUND_UP(h, tile_h); d.groups[2] = 1;
    for (unsigned k = 0; k < 3; k++) d.threads[k] = MAX2(threads[k], 1);
    d.tile[0] = tile_w; d.tile[1] = tile_h;
    vmg_cmd_dispatch(dev, &d);
    if (dev->pipe->memory_barrier) dev->pipe->memory_barrier(dev->pipe, PIPE_BARRIER_ALL);
    for (unsigned i = 0; i < VMG_MAX_COLOR && VMG_TILE_IMAGE_BASE + i < VMG_MAX_TEXTURES; i++)
        if (saved.color[i].texture) vmg_cmd_set_texture(dev, VMG_COMPUTE, VMG_TILE_IMAGE_BASE + i, NULL);
    // 3. the pass again, loading the attachments, with the encoder's state
    vmg_pass_desc again = saved;
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) if (again.color[i].texture) again.color[i].load = VMG_LOAD_LOAD;
    if (again.depth.texture) again.depth.load = VMG_LOAD_LOAD;
    if (again.stencil.texture) again.stencil.load = VMG_LOAD_LOAD;
    vmg_cmd_begin_pass(dev, &again);
    dev->stats.passes--;   // the same Metal pass
    if (pipeline) vmg_cmd_set_render_pipeline(dev, pipeline);
    if (dsa) vmg_cmd_set_dsa(dev, dsa);
    dev->raster = raster;
    dev->raster_dirty = true;
    dev->viewport = viewport;
    dev->pipe->set_viewport_states(dev->pipe, 0, 1, &viewport);
    dev->scissor = scissor;
    dev->scissor_set = scissor_set;
    dev->pipe->set_scissor_states(dev->pipe, 0, 1, &scissor);
}
