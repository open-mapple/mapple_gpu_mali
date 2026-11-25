// SPDX-License-Identifier: GPL-3.0-or-later
// Folded-row sampling (VMG_FOLDED_TEX=1, Panfrost). An IOSurface whose rows are a multiple of 16 but not of 64 bytes
// (4512: CoreAnimation's full-screen layers) is rendered in place, but Valhall samples such rows wrong. It is also
// imported as a "folded" texture: f rows side by side as one row of f * bpr bytes, a multiple of 64. A shader that
// samples it gets a variant where those texture instructions read the folded texture texel by texel (txf), with the
// filtering, wrapping and size query done in the shader. The sizes and sampler modes come from constant buffer 2,
// filled per draw (vmg_exec.c), so one variant per set of folded slots serves every surface size.
//
// Constant buffer 2: per texture slot n, at 16 * n: uint4 (width, height, texels per surface row, log2 fold);
// per sampler slot n, at 512 + 4 * n: bit 0 linear, bits 1-3 wrap s and bits 4-6 wrap t (0 clamp to edge, 1 repeat,
// 2 mirrored repeat, 3 clamp to zero), bit 7 coordinates in pixels.
#include "vmg_internal.h"
#include <stdlib.h>
#include "nir.h"
#include "nir_builder.h"

bool vmg_fold_on(void)
{
    static int on = -1;
    if (on < 0) {
        const char *isa = getenv("VMG_ISA");
        on = getenv("VMG_FOLDED_TEX") && atoi(getenv("VMG_FOLDED_TEX")) > 0 && !(isa && atoi(isa) > 0);
        if (getenv("VMG_FOLDED_TEX") && atoi(getenv("VMG_FOLDED_TEX")) > 0 && !on)
            fprintf(stderr, "vmg: VMG_FOLDED_TEX needs the NIR path (VMG_ISA=0): off\n");
    }
    return on;
}

static nir_def *table(nir_builder *b, unsigned comps, unsigned offset)
{
    return nir_load_ubo(b, comps, 32, nir_imm_int(b, VMG_FOLD_UBO), nir_imm_int(b, (int)offset), .align_mul = 4,
                        .align_offset = 0, .range_base = 0, .range = VMG_FOLD_TABLE_BYTES);
}

// c mod d for d > 0, in [0, d) (no integer division on Valhall: through float, then corrected by one step)
static nir_def *imod_pos(nir_builder *b, nir_def *c, nir_def *d)
{
    nir_def *q = nir_f2i32(b, nir_ffloor(b, nir_fdiv(b, nir_i2f32(b, c), nir_i2f32(b, d))));
    nir_def *r = nir_isub(b, c, nir_imul(b, q, d));
    r = nir_bcsel(b, nir_ilt_imm(b, r, 0), nir_iadd(b, r, d), r);
    return nir_bcsel(b, nir_ige(b, r, d), nir_isub(b, r, d), r);
}

// The texel coordinate c on an axis of d texels under wrap mode m; *inside: false when clamp to zero leaves the texture.
static nir_def *wrap(nir_builder *b, nir_def *c, nir_def *d, nir_def *m, nir_def **inside)
{
    nir_def *last = nir_iadd_imm(b, d, -1);
    nir_def *clamped = nir_imin(b, nir_imax(b, c, nir_imm_int(b, 0)), last);
    nir_def *rep = imod_pos(b, c, d);
    nir_def *m2 = imod_pos(b, c, nir_ishl_imm(b, d, 1));
    nir_def *mir = nir_bcsel(b, nir_ilt(b, m2, d), m2, nir_isub(b, nir_iadd(b, last, d), m2));
    *inside = nir_ior(b, nir_ine_imm(b, m, 3), nir_iand(b, nir_ige_imm(b, c, 0), nir_ilt(b, c, d)));
    return nir_bcsel(b, nir_ieq_imm(b, m, 1), rep, nir_bcsel(b, nir_ieq_imm(b, m, 2), mir, clamped));
}

// The texel (x, y) of the surface, read from the folded texture: row y is in folded row y >> s, after (y & (2^s - 1))
// surface rows of `row` texels.
static nir_def *fetch(nir_builder *b, const nir_tex_instr *orig, nir_def *x, nir_def *y, nir_def *row, nir_def *s)
{
    nir_def *lane = nir_iand(b, y, nir_iadd_imm(b, nir_ishl(b, nir_imm_int(b, 1), s), -1));
    nir_def *fx = nir_iadd(b, x, nir_imul(b, lane, row)), *fy = nir_ushr(b, y, s);
    nir_tex_instr *t = nir_tex_instr_create(b->shader, 2);
    t->op = nir_texop_txf;
    t->sampler_dim = GLSL_SAMPLER_DIM_2D;
    t->dest_type = orig->dest_type;
    t->texture_index = orig->texture_index;
    t->sampler_index = 0;
    t->coord_components = 2;
    t->src[0] = nir_tex_src_for_ssa(nir_tex_src_coord, nir_vec2(b, fx, fy));
    t->src[1] = nir_tex_src_for_ssa(nir_tex_src_lod, nir_imm_int(b, 0));
    nir_def_init(&t->instr, &t->def, 4, 32);
    nir_builder_instr_insert(b, &t->instr);
    return &t->def;
}

static nir_def *src_of(nir_tex_instr *tex, nir_tex_src_type type)
{
    int i = nir_tex_instr_src_index(tex, type);
    return i < 0 ? NULL : tex->src[i].src.ssa;
}

static bool lower(nir_builder *b, nir_instr *instr, void *data)
{
    uint32_t mask = *(uint32_t *)data;
    if (instr->type != nir_instr_type_tex) return false;
    nir_tex_instr *tex = nir_instr_as_tex(instr);
    if (tex->texture_index >= 32 || !(mask & (1u << tex->texture_index))) return false;
    if (tex->sampler_dim != GLSL_SAMPLER_DIM_2D || tex->is_array || tex->is_shadow ||
        nir_tex_instr_src_index(tex, nir_tex_src_texture_offset) >= 0 || tex->def.bit_size != 32) {
        static int logged;
        if (logged++ < 8) fprintf(stderr, "vmg: folded texture %u read by an instruction it cannot fold (op %d), left as is\n",
                                  tex->texture_index, tex->op);
        return false;
    }
    if (tex->op != nir_texop_txs && tex->op != nir_texop_txf && tex->op != nir_texop_tex && tex->op != nir_texop_txb &&
        tex->op != nir_texop_txl && tex->op != nir_texop_txd && tex->op != nir_texop_tg4)
        return false;
    b->cursor = nir_before_instr(instr);
    nir_def *info = table(b, 4, 16 * tex->texture_index);
    nir_def *w = nir_channel(b, info, 0), *h = nir_channel(b, info, 1), *row = nir_channel(b, info, 2), *s = nir_channel(b, info, 3);
    nir_def *res;
    if (tex->op == nir_texop_txs) {
        nir_def *wh[4] = { w, h, nir_imm_int(b, 1), nir_imm_int(b, 1) };
        res = nir_vec(b, wh, tex->def.num_components);
        nir_def_replace(&tex->def, res);
        return true;
    }
    nir_def *coord = src_of(tex, nir_tex_src_coord), *off = src_of(tex, nir_tex_src_offset);
    if (tex->op == nir_texop_txf) {
        nir_def *x = nir_channel(b, coord, 0), *y = nir_channel(b, coord, 1);
        if (off) { x = nir_iadd(b, x, nir_channel(b, off, 0)); y = nir_iadd(b, y, nir_channel(b, off, 1)); }
        x = nir_imin(b, nir_imax(b, x, nir_imm_int(b, 0)), nir_iadd_imm(b, w, -1));
        y = nir_imin(b, nir_imax(b, y, nir_imm_int(b, 0)), nir_iadd_imm(b, h, -1));
        nir_def_replace(&tex->def, fetch(b, tex, x, y, row, s));
        return true;
    }
    nir_def *flags = table(b, 1, 512 + 4 * (tex->sampler_index & 31));
    nir_def *ws = nir_iand_imm(b, nir_ushr_imm(b, flags, 1), 7), *wt = nir_iand_imm(b, nir_ushr_imm(b, flags, 4), 7);
    nir_def *pixels = nir_ine_imm(b, nir_iand_imm(b, flags, 0x80), 0);
    nir_def *u = nir_channel(b, coord, 0), *v = nir_channel(b, coord, 1);
    nir_def *px = nir_bcsel(b, pixels, u, nir_fmul(b, u, nir_i2f32(b, w)));
    nir_def *py = nir_bcsel(b, pixels, v, nir_fmul(b, v, nir_i2f32(b, h)));
    nir_def *ox = off ? nir_channel(b, off, 0) : nir_imm_int(b, 0), *oy = off ? nir_channel(b, off, 1) : nir_imm_int(b, 0);
    bool flt = nir_alu_type_get_base_type(tex->dest_type) == nir_type_float;
    // The four texels around (px, py) - 0.5, in tg4's order: (x0, y1), (x1, y1), (x1, y0), (x0, y0)
    nir_def *fx = nir_fadd_imm(b, px, -0.5f), *fy = nir_fadd_imm(b, py, -0.5f);
    nir_def *x0 = nir_iadd(b, nir_f2i32(b, nir_ffloor(b, fx)), ox), *y0 = nir_iadd(b, nir_f2i32(b, nir_ffloor(b, fy)), oy);
    if (tex->op == nir_texop_tg4 || !flt) {
        if (tex->op == nir_texop_tg4) {
            nir_def *quad[4][2] = { { x0, nir_iadd_imm(b, y0, 1) }, { nir_iadd_imm(b, x0, 1), nir_iadd_imm(b, y0, 1) },
                                    { nir_iadd_imm(b, x0, 1), y0 }, { x0, y0 } };
            nir_def *out[4];
            for (unsigned k = 0; k < 4; k++) {
                nir_def *in_x, *in_y;
                nir_def *cx = wrap(b, quad[k][0], w, ws, &in_x), *cy = wrap(b, quad[k][1], h, wt, &in_y);
                nir_def *t = nir_channel(b, fetch(b, tex, cx, cy, row, s), tex->component);
                out[k] = nir_bcsel(b, nir_iand(b, in_x, in_y), t, nir_imm_int(b, 0));
            }
            res = nir_vec(b, out, 4);
        } else {   // integer formats: nearest only
            nir_def *in_x, *in_y;
            nir_def *ix = nir_iadd(b, nir_f2i32(b, nir_ffloor(b, px)), ox), *iy = nir_iadd(b, nir_f2i32(b, nir_ffloor(b, py)), oy);
            nir_def *cx = wrap(b, ix, w, ws, &in_x), *cy = wrap(b, iy, h, wt, &in_y);
            res = nir_bcsel(b, nir_iand(b, in_x, in_y), fetch(b, tex, cx, cy, row, s), nir_imm_zero(b, 4, 32));
        }
        nir_def_replace(&tex->def, res);
        return true;
    }
    nir_push_if(b, nir_ine_imm(b, nir_iand_imm(b, flags, 1), 0));
    nir_def *lin;
    {
        nir_def *wx = nir_ffract(b, fx), *wy = nir_ffract(b, fy);
        nir_def *in[4], *c[4];
        nir_def *xs[2] = { x0, nir_iadd_imm(b, x0, 1) }, *ys[2] = { y0, nir_iadd_imm(b, y0, 1) };
        for (unsigned k = 0; k < 4; k++) {
            nir_def *in_x, *in_y;
            nir_def *cx = wrap(b, xs[k & 1], w, ws, &in_x), *cy = wrap(b, ys[k >> 1], h, wt, &in_y);
            in[k] = nir_iand(b, in_x, in_y);
            c[k] = nir_bcsel(b, in[k], fetch(b, tex, cx, cy, row, s), nir_imm_zero(b, 4, 32));
        }
        nir_def *top = nir_flrp(b, c[0], c[1], wx), *bot = nir_flrp(b, c[2], c[3], wx);
        lin = nir_flrp(b, top, bot, wy);
    }
    nir_push_else(b, NULL);
    nir_def *near;
    {
        nir_def *in_x, *in_y;
        nir_def *ix = nir_iadd(b, nir_f2i32(b, nir_ffloor(b, px)), ox), *iy = nir_iadd(b, nir_f2i32(b, nir_ffloor(b, py)), oy);
        nir_def *cx = wrap(b, ix, w, ws, &in_x), *cy = wrap(b, iy, h, wt, &in_y);
        near = nir_bcsel(b, nir_iand(b, in_x, in_y), fetch(b, tex, cx, cy, row, s), nir_imm_zero(b, 4, 32));
    }
    nir_pop_if(b, NULL);
    res = nir_if_phi(b, lin, near);
    nir_def_replace(&tex->def, res);
    return true;
}

bool vmg_fold_lower(nir_shader *nir, uint32_t mask)
{
    bool progress = nir_shader_instructions_pass(nir, lower, nir_metadata_none, &mask);
    if (progress && nir->info.num_ubos < VMG_FOLD_UBO + 1) nir->info.num_ubos = VMG_FOLD_UBO + 1;
    return progress;
}

void vmg_fold_table(vmg_device *dev, enum vmg_stage stage, const vmg_shader *sh, uint32_t *t)
{
    const struct vmg_stage_bindings *bd = &dev->stage[stage];
    memset(t, 0, VMG_FOLD_TABLE_BYTES);
    for (unsigned i = 0; i < VMG_MAX_TEXTURES; i++) {
        const vmg_texture *x = bd->textures[i];
        if (!x || !x->fold) continue;
        t[4 * i] = x->res->width0;
        t[4 * i + 1] = x->res->height0;
        t[4 * i + 2] = x->fold_stride_px;
        t[4 * i + 3] = x->fold_shift;
    }
    for (unsigned i = 0; i < 32; i++) {
        const vmg_sampler *s = i < VMG_MAX_SAMPLERS ? bd->samplers[i]
                             : i - VMG_CONSTEXPR_SAMPLER_BASE < sh->refl.constexpr_samplers ? sh->constexpr_samplers[i - VMG_CONSTEXPR_SAMPLER_BASE] : NULL;
        uint32_t f = 0;
        if (s) {
            const struct pipe_sampler_state *st = &s->state;
            unsigned wm[2] = { st->wrap_s, st->wrap_t };
            if (st->min_img_filter == PIPE_TEX_FILTER_LINEAR || st->mag_img_filter == PIPE_TEX_FILTER_LINEAR) f |= 1;
            for (unsigned k = 0; k < 2; k++) {
                unsigned m = wm[k] == PIPE_TEX_WRAP_REPEAT ? 1 : wm[k] == PIPE_TEX_WRAP_MIRROR_REPEAT ? 2
                           : wm[k] == PIPE_TEX_WRAP_CLAMP_TO_BORDER ? 3 : 0;
                f |= m << (1 + 3 * k);
            }
            if (st->unnormalized_coords) f |= 0x80;
        }
        t[128 + i] = f;
    }
}
