#version 460
#extension GL_EXT_shader_explicit_arithmetic_types_int64 : require
#include "common.glsl"

struct MeshVert {
	vec4 pos;   // x, y, z, w (1.0 except skinned output)
	vec4 rgba;  // r, g, b, a (0..255 float, PS2 scale)
	vec2 st;    // s, t
	vec2 pad;
};
layout(buffer_reference, scalar) readonly buffer MeshVerts { MeshVert v[]; };
layout(buffer_reference, scalar) readonly buffer MeshIndices { uint i[]; };
layout(buffer_reference, scalar) readonly buffer MeshUBO {
	MeshVerts   verts;     // offset 0
	MeshIndices indices;   // offset 8 (0 if non-indexed)
	mat4        mvp;       // offset 16 (column-major mat_screen * mat1)
	vec4        params;    // offset 80: x=z_off, y=rgb_mul, z=alpha_mul, w=half_y
	vec4        uv_scroll; // offset 96: x=du, y=dv, z=z_inv_max, w=mode (0=persp, 1=SCREEN, 2=CONTOUR, 3=line quad, 4=REFMAP)
	vec4        pad;       // offset 112: CONTOUR odd alpha in x, or REFMAP eye_pos in xyz
	mat4        mat1;      // offset 128: node model matrix for REFMAP
	uint64_t    mip[8];    // offset 192: mesh3d.frag's mip levels and LOD
	mat4        clip;      // offset 256: VU1's clip matrix * mat1 (zero: no clip test)
	uint64_t    tex;       // offset 320: mesh3d.frag's texture, size, flags, wrap, region, alpha test
	ivec2       tsize;
	uint        flags;
	uint        wrap;
	ivec4       region;
	uint        atest;
	uint        first;     // offset 364: the draw's first vertex in its vkCmdDraw (368B total)
};

// VU1's CLIP: a corner is out when |x|, |y| or |z| exceeds |w| in clip space.
bool clip_out(MeshUBO u, uint vi) {
	vec4 c = u.clip * u.verts.v[vi].pos;
	return any(greaterThan(abs(c.xyz), vec3(abs(c.w))));
}

layout(location = 0) noperspective out vec4 col;
layout(location = 1) out vec3 stq;
layout(location = 2) out float zdep;
layout(location = 3) flat out uint zclamp;
layout(location = 4) noperspective out vec3 bary; // the corner's screen-linear weight (mesh3d.frag's cut_colour)
layout(location = 5) flat out uint tri_id;
layout(location = 6) flat out uint rec_off;

// The GS draws a line as a quad one pixel wide across its minor axis: triangles a, b, b2
// and a, b2, a2, where a2 and b2 are a and b one pixel down (x-major) or right (y-major).
// Mode 3 takes each index pair as a line and emits those six corners.
const uint LINE_END[6] = uint[6](0u, 1u, 1u, 0u, 1u, 0u);
const float LINE_OFF[6] = float[6](0.0, 0.0, 1.0, 0.0, 1.0, 1.0);

// One vkCmdDraw draws a run of adjacent draws (core.odin's record): pc.verts is
// the frame's per-draw records (MeshUBO), pc.tex a table of each triangle's
// record (a byte offset), and vx the vertex's index within its own draw.
void main() {
	rec_off = pc.tex.t[uint(gl_VertexIndex) / 3u];
	MeshUBO u = MeshUBO(uint64_t(pc.verts) + uint64_t(rec_off));
	uint vx = uint(gl_VertexIndex) - u.first;
	bool line_quad = u.uv_scroll.w > 2.5 && u.uv_scroll.w < 3.5;
	bool is_refmap = u.uv_scroll.w > 3.5;
	uint corner = vx % 6u;
	uint vi;
	vec2 line_off = vec2(0.0);
	if (line_quad) {
		uint seg = vx / 6u;
		uint ia = u.indices.i[seg * 2u], ib = u.indices.i[seg * 2u + 1u];
		vec4 pa = u.mvp * u.verts.v[ia].pos, pb = u.mvp * u.verts.v[ib].pos;
		vi = LINE_END[corner] == 0u ? ia : ib;
		if (pa.w > 0.0 && pb.w > 0.0) {
			vec2 d = floor(pb.xy / pb.w * 16.0) / 16.0 - floor(pa.xy / pa.w * 16.0) / 16.0;
			line_off = abs(d.x) >= abs(d.y) ? vec2(0.0, LINE_OFF[corner]) : vec2(LINE_OFF[corner], 0.0);
		}
	} else {
		vi = (uint64_t(u.indices) != 0ul) ? u.indices.i[vx] : vx;
	}
	MeshVert mv = u.verts.v[vi];
	vec4 scr = u.mvp * mv.pos;
	zdep = 0.0;
	zclamp = 0u;
	bary = vec3(equal(uvec3(vx % 3u), uvec3(0u, 1u, 2u)));
	tri_id = vx / 3u;

	if (u.uv_scroll.w > 0.5 && u.uv_scroll.w < 1.5) {
		// SCREEN: no perspective divide
		vec2 p = floor(scr.xy * 16.0) / 16.0 - vec2(2048.0 - pc.target.x * 0.5, 2048.0 - pc.target.y * 0.5 + u.params.w) + 0.5 / max(pc.scale, 1.0);
		gl_Position = vec4(p / pc.target * 2.0 - 1.0, clamp((scr.z + u.params.x) * u.uv_scroll.z, 0.0, 1.0), 1.0);
		stq = vec3(mv.st + u.uv_scroll.xy, 1.0);
	} else {
		// NORMAL / BOTHFACE / ANTILINE (0.0) and CONTOUR (2.0): hardware perspective clip space
		float w = scr.w;
		float ox = 2048.0 - 0.5 / max(pc.scale, 1.0);
		float oy = 2048.0 + u.params.w - 0.5 / max(pc.scale, 1.0);
		// VU1 writes XY with ftoi4 (12.4 fixed point): snap to 1/16 pixel, keeping clip space
		// (w) so the near plane still clips and S/T stay perspective-correct like the GS's S/Q.
		vec2 sxy = w > 0.0 ? (floor(scr.xy / w * 16.0) / 16.0 + line_off) * w : scr.xy;
		gl_Position = vec4((sxy.x - ox * w) / (pc.target.x * 0.5), (sxy.y - oy * w) / (pc.target.y * 0.5), (scr.z + u.params.x * w) * u.uv_scroll.z, w);
		// VU1 sets ADC on a corner when any corner of its triangle (of its line, for
		// ANTILINE) is out of its clip volume (the +-2048-pixel guard band): the GS
		// draws none of it. Program 0x6d8 clips such triangles instead (clip zero).
		bool dropped = false, cut = false;
		// pad.w 1: program 0x6d8, which cuts a triangle with a corner out of the screen
		// box (clip) and draws the polygon, its new corners' colours taken along the
		// clip-space edges.
		bool clips = u.uv_scroll.w < 0.5 && u.pad.w > 0.5;
		if (line_quad) {
			uint seg = vx / 6u;
			dropped = clip_out(u, u.indices.i[seg * 2u]) || clip_out(u, u.indices.i[seg * 2u + 1u]);
		} else if (uint64_t(u.indices) != 0ul) {
			uint tri = vx / 3u * 3u;
			for (uint k = 0u; k < 3u; k++) {
				uint tk = u.indices.i[tri + k];
				if (clips) cut = cut || clip_out(u, tk); else dropped = dropped || clip_out(u, tk);
				// The GS clamps Z to its depth format's range where Vulkan would clip the
				// triangle at depth 0 or 1: such triangles take their depth per pixel.
				vec4 sk = u.mvp * u.verts.v[tk].pos;
				float dk = (sk.z / sk.w + u.params.x) * u.uv_scroll.z;
				if (sk.w <= 0.0 || dk < 0.0 || dk > 1.0) zclamp = 1u;
			}
		}
		if (zclamp != 0u) {
			zdep = gl_Position.z;
			gl_Position.z = 0.5 * w;
		}
		if (dropped) gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
		if (cut) zclamp |= 2u;
		if (is_refmap) {
			// REFMAP (VU1 0xd88): reflect V = mat1*pos - eye across N = mat3(mat1)*normal
			vec3 P = (u.mat1 * mv.pos).xyz;
			vec3 N = mat3(u.mat1) * vec3(mv.st, mv.pad.x);
			vec3 V = P - u.pad.xyz;
			float nn = dot(N, N);
			float vlen = length(V);
			vec3 R = nn > 0.0 ? (2.0 * dot(N, V) / nn) * N - V : -V;
			vec2 r_hat = vlen > 0.0 ? R.xy / vlen : vec2(0.0);
			stq = vec3(u.uv_scroll.xy + (r_hat + 1.0) * 0.5, 1.0);
		} else {
			stq = vec3(mv.st + u.uv_scroll.xy, 1.0);
		}
	}

	vec4 c = min(mv.rgba, 255.0);
	if (u.uv_scroll.w > 1.5 && u.uv_scroll.w < 2.5) {
		c.a *= (vi & 1u) == 0u ? u.params.z : u.pad.x; // even vertices 0x2c.z*y, odd 0x2c.w*y
	} else {
		c.rgb *= u.params.y;
	}
	col = clamp(c, 0.0, 255.0);
}
