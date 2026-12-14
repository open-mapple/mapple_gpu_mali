// SPDX-License-Identifier: GPL-3.0-or-later
// Mapple Metal - Gallium back-end internals shared by the vmg_*.c files (never included by Objective-C).
#pragma once
#include "vmg.h"
#include <pthread.h>
#include "pipe/p_context.h"
#include "pipe/p_defines.h"
#include "pipe/p_screen.h"
#include "pipe/p_state.h"
#include "util/format/u_formats.h"

struct nir_shader;
struct nir_shader_compiler_options;
struct util_dynarray;
struct blitter_context;

// Constant buffer 0 of every stage: per-draw system values (layout in vmg_air.c); constant buffer 1: the shader's pool.
#define VMG_SYSVAL_HEADER 192
#define VMG_FOLD_UBO 2              // VMG_FOLDED_TEX: constant buffer of the folded textures' sizes (vmg_fold.c)
#define VMG_FOLD_TABLE_BYTES 640
// Then the push window: the bytes of small constant buffers (vmg_reflection.push_slots), copied in at each draw.
#define VMG_PUSH_WINDOW 256

struct vmg_resource {
    struct pipe_resource *res;
    struct pipe_transfer *transfer;   // persistent map of a buffer (contents)
    void *map;
    size_t size;
    // Buffer textures over this buffer (vmg_texture_sync) copy in again only after something may have changed it:
    // the GPU (every command that may write it bumps gpu_writes) or the CPU. A newBufferWithBytesNoCopy buffer the
    // driver could not alias (user_copy: the bytes were copied into the BO at creation) changes on the CPU only
    // through -contents (cpu_access); every other buffer is hashed.
    uint64_t gpu_writes;
    bool user_copy;
    volatile bool cpu_access;
    void *user_ptr;                   // user_copy: the client's memory (cached; the BO mapping is write-combined)
    // user_copy buffers: the copied textures over them, shared by every texture over the same region with the same
    // layout. CoreAnimation makes new texture objects over the same image buffers (the wallpaper, ~10 MB, when the
    // home screen comes back): each started with its own full copy-in.
    struct vmg_buffer_copy *copies;
};

struct vmg_buffer_copy {
    struct vmg_buffer_copy *next;
    size_t offset, bpr;
    struct pipe_resource *res;        // owned reference
    uint64_t gen;                     // buffer->gpu_writes at its last copy-in
    bool filled;
};

struct vmg_texture {
    struct pipe_resource *res;        // owned reference
    struct vmg_texture *parent;       // views keep their parent alive
    enum pipe_format format;          // view format
    enum pipe_texture_target target;  // view target
    unsigned first_level, last_level, first_layer, last_layer;
    uint8_t swizzle[4];               // PIPE_SWIZZLE_*
    struct pipe_sampler_view *view;   // created on first sampling (GPU queue)
    vmg_texture_desc desc;
    unsigned mtl_format;
    // IOSurface textures the driver cannot alias (llvmpipe with another stride): copied in before use and out after
    // writes, on the GPU queue.
    uint32_t surface_id; unsigned plane;
    bool surface_copy;
    bool ycbcr;                       // a two-plane 4:2:0 surface in one RGBA8 texture (vmg_screen.c ycbcr_texture)
    bool rgb444;                      // a two-plane 4:4:4 RGB surface (format 542) in one RGBA8 texture, copied both ways
    void *surface;                    // IOSurfaceRef of a copied surface texture (retained: a lookup is a kernel call)
    uint32_t surface_seed;            // seed after the last copy (CPU writers bump it at unlock): unchanged = no copy-in
    bool surface_seed_valid;
    struct pipe_resource *surface_res; // the surface itself (portrait), copied (and turned) into/from res on the GPU
    uint32_t surface_fold, surface_row_px; // surface_res holds surface_fold rows of surface_row_px texels per texture row
    // Linear textures over a buffer the driver cannot alias (Panfrost: no user memory): same, from/to the buffer.
    vmg_resource *buffer; size_t buffer_offset, buffer_bpr;
    uint32_t buf_view_offset, buf_view_size;   // PIPE_BUFFER view straight on a buffer's resource (bytes; size 0 = whole)
    uint64_t buffer_hash;             // XXH3 of the buffer bytes at the last copy-in: unchanged = no copy-in
    uint64_t buffer_gen;              // buffer->gpu_writes at the last copy-in (user_copy buffers: no hashing)
    struct vmg_buffer_copy *bcopy;    // user_copy buffers: the shared copy this texture samples (else NULL)
    bool buffer_hash_valid;
    uint64_t copy_epoch;              // dev->copy_epoch at the last copy (see vmg_texture_sync)
    bool copy_out_pending;            // the GPU wrote it this command buffer; copied out at the flush (vmg_flush)
    // VMG_MSAA_TILE: a memoryless multisampled texture made lazily. res is a 1x1 stand-in until a pass needs the real
    // one (lazy_templ, lazy_samples samples); a pass that resolves or discards it draws its samples in tile memory only.
    unsigned lazy_samples;
    struct pipe_resource lazy_templ;
    // VMG_FOLDED_TEX (vmg_fold.c): an IOSurface rendered in place (res, rows not a multiple of 64 bytes) and sampled
    // through fold_res, the same memory with 2^fold_shift surface rows of fold_stride_px texels per texture row.
    struct pipe_resource *fold_res;
    uint8_t fold, fold_shift;
    uint32_t fold_stride_px;
    struct vmg_cvt *cvt;              // VMG_YCBCR_BUDGET_MB: the pooled RGBA8 copy a 4:2:0 texture holds (else NULL)
};

// Copied textures (surface_copy): IOSurface/buffer -> texture (to_texture) or back. False only when VMG_SAFE_ALLOC or
// VMG_YCBCR_TXN found the copy failed: the texture then has no valid contents (dev->failures counts it).
bool vmg_texture_sync(vmg_device *dev, vmg_texture *t, bool to_texture);
// The switches of the safe failure paths: VMG_SAFE_ALLOC=1 checks allocations and uploads and skips the draw, dispatch
// or copy whose texture failed; VMG_YCBCR_TXN=1 commits a 4:2:0 conversion (seed, epoch) only once it succeeded (both
// off by default). The RGBA8 copies of 4:2:0 surfaces come from a pool, within VMG_YCBCR_BUDGET_MB=n MiB when set;
// VMG_YCBCR_BUDGET_MB=0 turns the pool off (vmg_exec.c).
bool vmg_safe_alloc_on(void);
bool vmg_ycbcr_txn_on(void);
uint64_t vmg_ycbcr_budget(void);
void vmg_cvt_release(vmg_device *dev, vmg_texture *t);
struct pipe_resource *vmg_cvt_stub(vmg_device *dev);
// A pooled 4:2:0 texture's resource made its copy before a CPU or blit access to it; false: none could be had.
bool vmg_texture_pooled_ready(vmg_device *dev, vmg_texture *t);
void vmg_cvt_destroy(vmg_device *dev);
// A checked allocation, lock or map: true when the test hook (vmg_fail_step) says this one fails.
bool vmg_step_fails(void);
// Live counts (vmg_screen.c): textures, 4:2:0 copies and their bytes, CPU staging bytes (now and peak), fences.
extern int64_t vmg_live_textures, vmg_live_ycbcr, vmg_live_ycbcr_bytes, vmg_staging_bytes, vmg_staging_peak, vmg_live_fences;
void vmg_staging_add(int64_t bytes);
void vmg_res_report(vmg_device *dev);
void vmg_turn_shaders_destroy(vmg_device *dev);
// BGR10_XR(_sRGB), packed in memory and half floats in the texture (vmg_screen.c).
bool vmg_texture_is_xr(const vmg_texture *t);
void vmg_xr_unpack(const vmg_texture *t, uint32_t packed, uint16_t out[4]);
uint32_t vmg_xr_pack(const vmg_texture *t, const uint16_t in[4]);
// After the GPU wrote a copied texture: copy-out now (buffers) or at the flush (surfaces, vmg_flush).
void vmg_texture_written(vmg_device *dev, vmg_texture *t);
// A texture going away: its pending copy-out is made now.
void vmg_texture_forget(vmg_device *dev, vmg_texture *t);
// Drops every binding slot that still points at an object being freed (buffer, texture or sampler).
void vmg_unbind_object(vmg_device *dev, const void *obj);

struct vmg_sampler {
    void *cso;
    struct pipe_sampler_state state;
    struct vmg_sampler *clamped;      // the same sampler with a bind's LOD clamps (setSamplerState:lodMinClamp:...), freed with it
};
struct vmg_dsa { void *cso; };

struct vmg_shader {
    enum vmg_stage stage;
    void *cso;                        // driver shader (vs/fs/compute state)
    vmg_reflection refl;
    struct pipe_resource *pool_buffer; // constant buffer 1 (NULL when the shader has no constant tables)
    uint8_t *pool; size_t pool_size;
    struct vmg_sampler *constexpr_samplers[16];
    char name[64];                    // entry point (traces)
    // Fragment shaders writing several colours keep their NIR: a pipeline without an attachment for one of them gets a
    // variant without that output (Metal drops the write; Panfrost would read a blend descriptor past its table).
    struct nir_shader *nir_keep; uint32_t colors_written;
    // Direct AIR -> Valhall ISA path (VMG_ISA=1, driver/isa): the compiled program behind the CSO, and a copy of the
    // input for fragment variants (outputs without an attachment dropped, B7).
    struct vmg_isa_program *isa;
    struct vmg_isa_input *isa_in;
    // P4/P5 (vmg_bounds.c): vertex shaders evaluated on the CPU for draw bounds; constant-colour clear shaders.
    struct vmg_shader_bounds *bounds;
    // VMG_FOLDED_TEX: its NIR before finalize_nir, and the variants made from it (folded slots, colour attachments).
    struct nir_shader *nir_pre;
    struct { uint32_t mask, attached; void *cso; } fold_var[8];
    unsigned fold_vars;
};

struct vmg_render_pipeline {
    vmg_render_pipeline_desc desc;
    void *blend, *velems;
    void *fs_variant;                 // fragment shader without the outputs that have no attachment (NULL: the shader's)
    struct vmg_isa_program *fs_variant_isa;   // its program on the ISA path
    unsigned velem_buffer[VMG_MAX_VERTEX_ATTRIBS];   // Metal buffer slot of each Gallium vertex buffer
    unsigned velem_buffers;
    uint32_t velem_strides[VMG_MAX_VERTEX_ATTRIBS];
};

struct vmg_compute_pipeline { vmg_shader *kernel; };

struct vmg_fence { struct pipe_fence_handle *fence; };

// Encoder state on the GPU queue (vmg_exec.c).
struct vmg_stage_bindings {
    struct pipe_shader_buffer buffers[VMG_MAX_BUFFERS];
    vmg_resource *res[VMG_MAX_BUFFERS];   // the buffers bound there (push window copies, write tracking)
    uint32_t strides[VMG_MAX_BUFFERS];
    vmg_texture *textures[VMG_MAX_TEXTURES];
    vmg_sampler *samplers[VMG_MAX_SAMPLERS];
    uint32_t dirty_buffers, dirty_textures, dirty_samplers;
};

struct vmg_device {
    struct pipe_screen *screen;
    struct pipe_context *pipe;
    struct sw_winsys *winsys;         // llvmpipe
    int fd;                           // panfrost: vgpu connection
    vmg_device_info info;
    bool panfrost;

    // GPU queue state
    struct vmg_stage_bindings stage[VMG_STAGES];
    uint32_t sysvals[VMG_STAGES][(VMG_SYSVAL_HEADER + VMG_PUSH_WINDOW) / 4];   // constant buffer 0 (drivers read user buffers at draw time)
    vmg_render_pipeline *pipeline;
    struct pipe_framebuffer_state fb;
    vmg_pass_desc pass;
    bool in_pass;
    uint32_t pass_draws;              // draws so far in this pass (P5: only the first may become a clear)
    // Rows [y0, y1) of each IOSurface written since vmg_surface_damage (y1 = ~0u: all), for the display's partial copy;
    // dmg_pass: this pass's surface colour attachments whose rows each draw adds.
    struct { uint32_t id, y0, y1; } dmg[16]; unsigned dmg_count;
    vmg_texture *dmg_pass[VMG_MAX_COLOR];
    bool dmg_off;                     // the kernel does not take them (older kernel, or mp_idle_damage off)
    // VMG_TRACE_CB: fragment shaders drawn by the current command buffer (printed at the flush when the set changes)
    const char *cb_fs[24]; unsigned cb_fs_count, cb_draws; char cb_last[512];
    uint64_t copy_epoch;               // bumped by every vmg_flush and every copy-out of a copied texture
    vmg_cb_stats stats;                // VMG_TRACE_FRAME (vmg_stats_take)
    vmg_texture **copy_out; unsigned copy_out_count, copy_out_cap;   // surface textures written, copied out at the flush
    struct pipe_rasterizer_state raster;
    void *raster_cso; bool raster_dirty;
    struct hash_table *raster_cache;  // pipe_rasterizer_state -> cso
    vmg_dsa *dsa;
    struct pipe_stencil_ref stencil_ref;
    struct pipe_viewport_state viewport;
    struct pipe_scissor_state scissor; bool scissor_set;
    struct pipe_query *occlusion; uint8_t visibility_mode; size_t visibility_offset;
    void *sampler_default;            // for unbound sampler slots
    void *dsa_default;                // Metal's default: no depth/stencil test
    void *fs_empty;                   // depth-only pipelines (no fragment function)
    void *velems_empty, *blend_default;   // neutral state bound between passes, so released pipelines' objects
                                          // are never left bound (u_blitter saves and restores bound state)
    struct pipe_sampler_view *null_view;
    // Rotated surface textures (vmg_exec.c): a blitter of our own, and a fragment shader per quarter turn.
    struct blitter_context *blitter;
    void *rotate_vs;
    struct vmg_turn_fs *turn_fs;          // one per quarter turn and fold (vmg_exec.c)
    bool rotate_failed;
    // Scaled passes (vmg_exec.c): per axis, the fraction the current pass is drawn at (0: full size), the real
    // attachments it ends in, and the transient targets kept for the next one.
    float pass_sx, pass_sy;
    vmg_attachment scale_real[VMG_MAX_COLOR];
    struct vmg_scaled *scaled;
    vmg_texture *tile_scratch[VMG_MAX_COLOR + 1];   // VMG_MSAA_TILE: discarded targets of the current pass
    void *fold_cso[VMG_STAGES];                      // VMG_FOLDED_TEX: the variant bound for a stage (NULL: the base)
    uint32_t fold_table[VMG_STAGES][VMG_FOLD_TABLE_BYTES / 4];
    uint64_t failures;                // copies and bindings that failed (VMG_SAFE_ALLOC, VMG_YCBCR_TXN): the command buffer errs
    bool bind_failed;                 // a texture the current draw or dispatch needs has no contents: it is skipped
    // VMG_YCBCR_BUDGET_MB: the pooled copies, their bytes, flushes made, the newest known retired, and the fences of
    // flushes not yet known retired (oldest first).
    struct vmg_cvt *cvts;
    uint64_t cvt_bytes, flushes, retired, cvt_lease_ns;
    struct pipe_resource *cvt_stub;   // the 1x1 stand-in of a 4:2:0 texture without a copy (vmg_cvt_stub)
    struct { uint64_t n; struct pipe_fence_handle *f; } retire[16];
    unsigned retire_count;
};

// A pooled RGBA8 copy of a 4:2:0 surface: owned by at most one texture; its contents are those of (surface_id, seed)
// converted as mtl_format from pixel_format when valid. used: the flush that last sampled it (busy until retired).
struct vmg_cvt {
    struct vmg_cvt *next;
    struct pipe_resource *res;
    vmg_texture *owner;
    uint64_t bytes, used;
    uint32_t surface_id, seed, mtl_format, pixel_format;
    bool valid;
};

struct vmg_scaled { struct vmg_scaled *next; vmg_texture *tex; bool busy; };
void vmg_scaled_destroy(vmg_device *dev);
bool vmg_msaa_tile_on(void);
// vmg_fold.c
bool vmg_fold_on(void);
bool vmg_fold_lower(struct nir_shader *nir, uint32_t mask);
void vmg_fold_table(vmg_device *dev, enum vmg_stage stage, const vmg_shader *sh, uint32_t *table);
void *vmg_fold_variant(vmg_device *dev, vmg_shader *sh, uint32_t mask, uint32_t attached);
void vmg_texture_realize(vmg_device *dev, vmg_texture *t);

// vmg_air.c
struct nir_shader *vmg_air_translate(const struct nir_shader_compiler_options *options, const vmg_air_input *in,
                                     vmg_reflection *refl, struct util_dynarray *pool, char **error);
char **vmg_air_vertex_outputs_uncached(const void *bitcode, size_t size, unsigned *count, char **error);
// vmg_formats.c
enum pipe_format vmg_pipe_format(unsigned mtl_format);
vmg_sampler *vmg_sampler_clamped(vmg_device *dev, vmg_sampler *s, float lod_min, float lod_max);
enum pipe_format vmg_vertex_format(unsigned mtl_vertex_format);

// vmg_bounds.c (P4/P5 of docs/ANALISI-PRESTAZIONI-2026-11-06.md)
struct vmg_shader_bounds *vmg_bounds_create(vmg_device *dev, const vmg_air_input *in, enum vmg_stage stage, const char *name);
void vmg_bounds_free(struct vmg_shader_bounds *b);
// Scissor covering a draw's vertices (within Metal's scissor); false = unknown (keep Metal's).
bool vmg_bounds_draw(vmg_device *dev, const vmg_render_pipeline *p, const vmg_draw_info *d, struct pipe_scissor_state *out);
const char *vmg_bounds_why(void);   // why the last vmg_bounds_draw said false (traces)
// Colours a fragment shader writes with constants only (mask) and their bits; false = not such a shader.
bool vmg_bounds_clear_colors(const vmg_shader *fs, uint32_t *mask, uint32_t bits[][4]);
bool vmg_format_is_depth(unsigned mtl_format), vmg_format_is_stencil(unsigned mtl_format);
bool vmg_format_is_integer(unsigned mtl_format), vmg_format_is_signed_integer(unsigned mtl_format);

// vmg_drm.c: an fd standing for an IOSurface plane, that libdrm-xnu's drmPrimeFDToHandle imports through
// VGPU_SEL_IMPORT_IOSURFACE (so Panfrost's resource_from_handle needs no change).
int vmg_drm_surface_fd(int device_fd, uint32_t surface_id, unsigned plane);
void vmg_drm_surface_fd_close(int fd);
// An fd standing for one of this process's BOs (GEM handle): Panfrost's import of it finds the BO it already has.
// Closed with vmg_drm_surface_fd_close.
int vmg_drm_bo_fd(int device_fd, uint32_t handle);
// libdrm-xnu (xf86drm.h, not included here).
int drmSurfacePromiseXNU(int fd, const uint32_t *surface_ids, uint32_t count, uint32_t timeout_ms, uint32_t *handle);
int drmSurfaceDamageXNU(int fd, const void *rects, uint32_t count);
int drmSyncobjCopyXNU(int fd, uint32_t dst, uint32_t src);
int drmSyncobjReleaseXNU(int fd, uint32_t handle);
int drmSyncobjDestroy(int fd, uint32_t handle);

char *vmg_strdup_printf(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
