#version 460
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require
#include "common.glsl"

// sprite.frag for 3D meshes, plus the GS's mipmapping: a material with
// TEX1.MXL > 0 picks its level per pixel from LOD = log2(1/|Q|) * 2^L + K
// (K alone under LCM), samples with MMAG when LOD <= 0 and MMIN otherwise.

layout(buffer_reference, scalar) readonly buffer MeshMip {
	uint64_t  pad0[24];     // the vertex stage's part (192 bytes)
	uint64_t  lvl[6];       // offset 192: texel buffers of levels 1..6
	vec4      lod;          // offset 240: x = 2^L, y = K, z = MXL, w = MMAG | MMIN << 1 | LCM << 4
};

layout(location = 0) noperspective in vec4 col;
layout(location = 1) in vec3 stq;
layout(location = 2) in float zdep;
layout(location = 3) flat in uint zclamp;
layout(location = 4) noperspective in vec3 bary;
layout(location = 5) flat in uint tri_id;
layout(location = 6) flat in uint rec_off; // this draw's MeshUBO in the frame's records (mesh3d.vert)
layout(location = 0) out vec4 outc;

struct MeshVert {
	vec4 pos;
	vec4 rgba;
	vec2 st;
	vec2 pad;
};
layout(buffer_reference, scalar) readonly buffer MeshVerts { MeshVert v[]; };
layout(buffer_reference, scalar) readonly buffer MeshIndices { uint i[]; };
layout(buffer_reference, scalar) readonly buffer MeshUBO {
	MeshVerts   verts;
	MeshIndices indices;
	mat4        mvp;
	vec4        params;
	vec4        uv_scroll;
	vec4        pad;
	mat4        mat1;
	uint64_t    mip[8];
	mat4        clip;
	uint64_t    tex;      // offset 320: what sprite.frag takes from the push constants
	ivec2       tsize;
	uint        flags;    // TME 1, FST 2, bilinear 4, TCC 8, TFX << 4 (2 bits), render target 64
	uint        wrap;     // WMS | WMT << 2
	ivec4       region;   // MINU, MAXU, MINV, MAXV
	uint        atest;    // ATE | ATST << 1 | AREF << 4 | AFAIL << 12
	uint        first;
};

uint64_t rec_addr() { return uint64_t(pc.verts) + uint64_t(rec_off); }

// The draw's texture and test state, from its record (main).
Texels m_tex;
ivec2 m_tsize;
uint m_flags, m_wrap, m_atest;
ivec4 m_region;

// Program 0x6d8's clipper (VU1 0x23a0, 0x1f18): the triangle's corners are cut in
// clip space against the screen box, planes +z, +x, +y, -y, -x, -z in turn, keeping
// the polygon's order; a new corner takes its colour along the clip-space edge
// (ftoi0 at the output, 0x26e8) and the GS fills the polygon as a fan from its first
// corner, colours linear on the screen. bary is the pixel's screen-linear weights of
// the triangle's corners; a corner a (weights of the three corners in clip space) is
// a * w / dot(a, w) on the screen.
vec4 cut_colour() {
	MeshUBO u = MeshUBO(rec_addr());
	vec4 Q[9], C[9];
	vec3 A[9];
	vec3 w3;
	for (uint k = 0u; k < 3u; k++) {
		MeshVert mv = u.verts.v[u.indices.i[tri_id * 3u + k]];
		Q[k] = u.clip * mv.pos;
		w3[k] = (u.mvp * mv.pos).w;
		vec4 c = min(mv.rgba, 255.0);
		c.rgb *= u.params.y;
		C[k] = clamp(c, 0.0, 255.0);
		A[k] = vec3(equal(uvec3(k), uvec3(0u, 1u, 2u)));
	}
	int n = 3;
	for (int p = 0; p < 6; p++) {
		vec4 Q2[9], C2[9];
		vec3 A2[9];
		int m = 0;
		for (int i = 0; i < n && m < 8; i++) {
			int j = i + 1 == n ? 0 : i + 1;
			vec4 qi = Q[i], qj = Q[j];
			float di, dj;
			if (p == 0)      { di = qi.w - qi.z; dj = qj.w - qj.z; }
			else if (p == 1) { di = qi.w - qi.x; dj = qj.w - qj.x; }
			else if (p == 2) { di = qi.w - qi.y; dj = qj.w - qj.y; }
			else if (p == 3) { di = qi.w + qi.y; dj = qj.w + qj.y; }
			else if (p == 4) { di = qi.w + qi.x; dj = qj.w + qj.x; }
			else             { di = qi.w + qi.z; dj = qj.w + qj.z; }
			if (di >= 0.0) { Q2[m] = qi; C2[m] = C[i]; A2[m] = A[i]; m++; }
			if ((di >= 0.0) != (dj >= 0.0)) {
				float t = di / (di - dj);
				Q2[m] = mix(qi, qj, t); C2[m] = mix(C[i], C[j], t); A2[m] = mix(A[i], A[j], t); m++;
			}
		}
		n = m;
		for (int i = 0; i < n; i++) { Q[i] = Q2[i]; C[i] = C2[i]; A[i] = A2[i]; }
		if (n < 3) return col;
	}
	vec2 B[9];
	for (int i = 0; i < n; i++) {
		vec3 b = A[i] * w3;
		B[i] = b.xy / (b.x + b.y + b.z);
		C[i] = floor(C[i]);
	}
	vec2 f = bary.xy / (bary.x + bary.y + bary.z);
	float best = -1e30;
	vec4 res = col;
	for (int k = 1; k + 1 < n; k++) {
		vec2 e1 = B[k] - B[0], e2 = B[k + 1] - B[0], d = f - B[0];
		float det = e1.x * e2.y - e1.y * e2.x;
		if (abs(det) < 1e-12) continue;
		float l1 = (d.x * e2.y - d.y * e2.x) / det, l2 = (e1.x * d.y - e1.y * d.x) / det;
		float l0 = 1.0 - l1 - l2;
		float mn = min(l0, min(l1, l2));
		if (mn > best) { best = mn; res = C[0] * l0 + C[k] * l1 + C[k + 1] * l2; }
	}
	if (best < -0.01) return col;
	return clamp(floor(res), 0.0, 255.0);
}

// A triangle with a corner the GS's Z range does not hold (mesh3d.vert's zclamp 1),
// often one behind the camera: its depth at this pixel from the plane of its three
// corners. The pixel's homogeneous weights l (sum l*w = 1, sum l*(x - px*w) = 0 and
// the same in y) give z/w = sum l*z, which stays exact where interpolating 1/w over
// the w = 0 clip does not. Corners in front are snapped to 1/16 pixel as VU1's ftoi4,
// except in a triangle VU1 cuts: the GS gets the cut polygon's corners, not these.
float plane_depth() {
	MeshUBO u = MeshUBO(rec_addr());
	float s = max(pc.scale, 1.0);
	vec2 g = vec2(2048.0, 2048.0 + u.params.w) - 0.5 / s + gl_FragCoord.xy / s - pc.target * 0.5;
	mat3 m;
	vec3 z;
	for (int k = 0; k < 3; k++) {
		vec4 h = u.mvp * u.verts.v[u.indices.i[tri_id * 3u + uint(k)]].pos;
		if (h.w > 0.0 && (zclamp & 2u) == 0u) h.xy = floor(h.xy / h.w * 16.0) / 16.0 * h.w;
		m[k] = vec3(h.x - g.x * h.w, h.y - g.y * h.w, h.w);
		z[k] = h.z;
	}
	vec3 l = inverse(m) * vec3(0.0, 0.0, 1.0);
	return clamp((dot(l, z) + u.params.x) * u.uv_scroll.z, 0.0, 1.0);
}

int wrap1(int x, int size, uint mode, int lo, int hi) {
	if (mode == 0u) return x & (size - 1);            // repeat
	if (mode == 1u) return clamp(x, 0, size - 1);     // clamp
	if (mode == 2u) return clamp(x, lo, hi);          // region clamp
	return (x & lo) | hi;                             // region repeat
}

vec4 texel_of(Texels tb, ivec2 sz, ivec4 rg, int x, int y) {
	x = wrap1(x, sz.x, m_wrap & 3u, rg.x, rg.y);
	y = wrap1(y, sz.y, (m_wrap >> 2) & 3u, rg.z, rg.w);
	uint t = tb.t[y * sz.x + x];
	vec4 v = vec4(uvec4(t, t >> 8, t >> 16, t >> 24) & 0xffu);
	// A render target holds alpha as a/128 on the UNORM scale: back to the PS2's.
	if ((m_flags & 64u) != 0u) v.a = floor(v.a * 128.0 / 255.0 + 0.5);
	return v;
}

vec4 texel(int x, int y) {
	return texel_of(m_tex, m_tsize, m_region, x, y);
}

// Level n's sample as the GS takes it under mipmapping: bilinear with 8-bit
// weights from texel centres at .5 (less 1/512), blended in integers.
ivec4 mip_level(MeshMip m, int n, vec2 st, bool bilinear) {
	ivec2 sz = max(m_tsize >> n, ivec2(1));
	// Region clamp bounds are in level-0 texels: the GS shifts them per level.
	ivec4 rg = m_region;
	if ((m_wrap & 3u) == 2u) rg.xy >>= n;
	if (((m_wrap >> 2) & 3u) == 2u) rg.zw >>= n;
	Texels tb = n == 0 ? m_tex : Texels(m.lvl[n - 1]);
	vec2 uv = st * vec2(sz);
	if (!bilinear) {
		ivec2 i = ivec2(floor(uv));
		return ivec4(texel_of(tb, sz, rg, i.x, i.y));
	}
	vec2 f = uv - (0.5 - 1.0 / 512.0);
	vec2 fl = floor(f);
	ivec2 i = ivec2(fl);
	ivec2 a = ivec2((f - fl) * 256.0);
	ivec4 c00 = ivec4(texel_of(tb, sz, rg, i.x, i.y)), c10 = ivec4(texel_of(tb, sz, rg, i.x + 1, i.y));
	ivec4 c01 = ivec4(texel_of(tb, sz, rg, i.x, i.y + 1)), c11 = ivec4(texel_of(tb, sz, rg, i.x + 1, i.y + 1));
	ivec4 top = c00 + ((c10 - c00) * a.x) / 256;
	ivec4 bot = c01 + ((c11 - c01) * a.x) / 256;
	return top + ((bot - top) * a.y) / 256;
}

// The GS's LOD in 1/2^23ths: log2(1/|Q|) taken as the float's exponent plus
// its mantissa read linearly, clamped to +-16, times 2^L, plus K (1:7:4).
int gs_lod(MeshMip m, float q) {
	int x = 0;
	if ((uint(m.lod.w) & 16u) == 0u) {
		x = clamp((127 << 23) - int(floatBitsToUint(abs(q))), -16 << 23, 16 << 23) << findLSB(uint(m.lod.x));
	}
	return x + (int(round(m.lod.y * 16.0)) << 19);
}

void main() {
	MeshUBO r = MeshUBO(rec_addr());
	m_tex = Texels(r.tex);
	m_tsize = r.tsize;
	m_flags = r.flags;
	m_wrap = r.wrap;
	m_region = r.region;
	m_atest = r.atest;
	// The plane's depth clamped as the GS clamps Z, or the fixed-function depth.
	// Z_FIXED (mesh3d_z_fixed.frag.spv) is for draws with no zclamp 1 triangle or
	// no use for the depth (core.odin's draw_mesh3d): without the export the GPU
	// may test depth before this shader runs (AMD's early-Z and Hi-Z).
#ifndef Z_FIXED
	gl_FragDepth = (zclamp & 1u) != 0u ? plane_depth() : gl_FragCoord.z;
#endif
	// The GS truncates its Gouraud colour per pixel; a triangle VU1 cut (mesh3d.vert)
	// takes the clipped polygon's.
	vec4 vc0 = (zclamp & 2u) != 0u ? cut_colour() : floor(col);
	vec4 c = vc0;
	if ((m_flags & 1u) != 0u) {
		vec4 t;
		MeshMip m = MeshMip(rec_addr());
		if ((m_flags & 2u) == 0u && m.lod.z > 0.5) {
			uint md = uint(m.lod.w);
			// Q is 1/w: gl_FragCoord.w.
			int lod = gs_lod(m, gl_FragCoord.w);
			vec2 st = stq.xy / stq.z;
			if (lod <= 0) {
				t = vec4(mip_level(m, 0, st, (md & 1u) != 0u));
			} else {
				uint mmin = (md >> 1) & 7u;
				int mxl = int(m.lod.z);
				bool bil = mmin == 1u || mmin >= 4u;
				if (mmin == 2u || mmin == 4u) {
					t = vec4(mip_level(m, min((lod + (1 << 22)) >> 23, mxl), st, bil));
				} else if (mmin == 3u || mmin == 5u) {
					int n = min(lod >> 23, mxl);
					ivec4 c0 = mip_level(m, n, st, bil);
					if (n < mxl) c0 += ((mip_level(m, n + 1, st, bil) - c0) * ((lod >> 15) & 0xff)) / 256;
					t = vec4(c0);
				} else {
					t = vec4(mip_level(m, 0, st, bil));
				}
			}
		} else {
			vec2 uv = (m_flags & 2u) != 0u ? stq.xy : stq.xy / stq.z * vec2(m_tsize);
			if ((m_flags & 4u) != 0u) {
				// The GS's bilinear: texel centres at .5, 4-bit weights.
				vec2 f = uv - 0.5;
				ivec2 i = ivec2(floor(f));
				vec2 w = floor(fract(f) * 16.0) / 16.0;
				t = mix(mix(texel(i.x, i.y), texel(i.x + 1, i.y), w.x),
				        mix(texel(i.x, i.y + 1), texel(i.x + 1, i.y + 1), w.x), w.y);
			} else {
				ivec2 i = ivec2(floor(uv));
				t = texel(i.x, i.y);
			}
		}
		bool tcc = (m_flags & 8u) != 0u;
		uint tfx = (m_flags >> 4) & 3u;
		vec4 vc = vc0;
		if (tfx == 0u) {          // modulate
			c.rgb = t.rgb * vc.rgb / 128.0;
			c.a = tcc ? t.a * vc.a / 128.0 : vc.a;
		} else if (tfx == 1u) {   // decal
			c.rgb = t.rgb;
			c.a = tcc ? t.a : vc.a;
		} else if (tfx == 2u) {   // highlight
			c.rgb = t.rgb * vc.rgb / 128.0 + vc.a;
			c.a = tcc ? t.a + vc.a : vc.a;
		} else {                  // highlight 2
			c.rgb = t.rgb * vc.rgb / 128.0 + vc.a;
			c.a = tcc ? t.a : vc.a;
		}
		c = floor(c);
	}
	if ((m_atest & 1u) != 0u && ((m_atest >> 12) & 3u) == 0u) {
		uint atst = (m_atest >> 1) & 7u;
		int aref = int((m_atest >> 4) & 0xffu);
		int a = int(c.a);
		bool pass = false;
		if (atst == 1u) pass = true;
		else if (atst == 2u) pass = a < aref;
		else if (atst == 3u) pass = a <= aref;
		else if (atst == 4u) pass = a == aref;
		else if (atst == 5u) pass = a >= aref;
		else if (atst == 6u) pass = a > aref;
		else if (atst == 7u) pass = a != aref;
		if (!pass) discard;
	}
	// Colour on the 0..255 scale, alpha on the PS2's (0x80 is 1.0), so that
	// fixed-function blending by source or destination alpha is the GS's.
	outc = vec4(min(c.rgb, 255.0) / 255.0, c.a / 128.0);
}
