#version 460
#include "common.glsl"

layout(location = 0) noperspective in vec4 col;
layout(location = 1) in vec3 stq;
layout(location = 0) out vec4 outc;

int wrap1(int x, int size, uint mode, int lo, int hi) {
	if (mode == 0u) return x & (size - 1);            // repeat
	if (mode == 1u) return clamp(x, 0, size - 1);     // clamp
	if (mode == 2u) return clamp(x, lo, hi);          // region clamp
	return (x & lo) | hi;                             // region repeat
}

vec4 texel(int x, int y) {
	x = wrap1(x, pc.tsize.x, pc.wrap & 3u, pc.region.x, pc.region.y);
	y = wrap1(y, pc.tsize.y, (pc.wrap >> 2) & 3u, pc.region.z, pc.region.w);
	uint t = pc.tex.t[y * pc.tsize.x + x];
	vec4 v = vec4(uvec4(t, t >> 8, t >> 16, t >> 24) & 0xffu);
	// A render target holds alpha as a/128 on the UNORM scale: back to the PS2's.
	if ((pc.flags & 64u) != 0u) v.a = floor(v.a * 128.0 / 255.0 + 0.5);
	return v;
}

void main() {
	vec4 c = col;
	if ((pc.flags & 1u) != 0u) {
		vec2 uv = (pc.flags & 2u) != 0u ? stq.xy : stq.xy / stq.z * vec2(pc.tsize);
		vec4 t;
		if ((pc.flags & 4u) != 0u) {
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
		bool tcc = (pc.flags & 8u) != 0u;
		uint tfx = (pc.flags >> 4) & 3u;
		if (tfx == 0u) {          // modulate
			c.rgb = t.rgb * col.rgb / 128.0;
			c.a = tcc ? t.a * col.a / 128.0 : col.a;
		} else if (tfx == 1u) {   // decal
			c.rgb = t.rgb;
			c.a = tcc ? t.a : col.a;
		} else if (tfx == 2u) {   // highlight
			c.rgb = t.rgb * col.rgb / 128.0 + col.a;
			c.a = tcc ? t.a + col.a : col.a;
		} else {                  // highlight 2
			c.rgb = t.rgb * col.rgb / 128.0 + col.a;
			c.a = tcc ? t.a : col.a;
		}
		c = floor(c);
	}
	if ((pc.atest & 1u) != 0u && ((pc.atest >> 12) & 3u) == 0u) {
		uint atst = (pc.atest >> 1) & 7u;
		int aref = int((pc.atest >> 4) & 0xffu);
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
