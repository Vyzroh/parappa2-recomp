// The native renderer's draw: vertices and the texture are read through
// buffer addresses in the push constants.
#extension GL_EXT_buffer_reference : require
#extension GL_EXT_scalar_block_layout : require

struct Vert {
	vec2 p;     // target pixels at 1x
	float z;    // 0..1, greater is nearer
	float q;
	vec2 st;    // texel coordinates (FST) or s, t (with q)
	uint c;     // RGBA8, PS2 scale (0x80 is 1.0)
	uint pad;
};
layout(buffer_reference, scalar) readonly buffer Verts { Vert v[]; };
layout(buffer_reference, scalar) readonly buffer Texels { uint t[]; };

layout(push_constant, scalar) uniform PC {
	Verts verts;
	Texels tex;
	vec2 target;   // target size at 1x
	ivec2 tsize;   // texture size (TW, TH as texels)
	uint flags;    // TME 1, FST 2, bilinear 4, TCC 8, TFX << 4 (2 bits), render target 64
	uint wrap;     // WMS | WMT << 2
	ivec4 region;  // MINU, MAXU, MINV, MAXV (region clamp or repeat masks)
	uint atest;    // ATE | ATST << 1 | AREF << 4 | AFAIL << 12
	float scale;   // host render scale (1x, 2x, ...)
} pc;
