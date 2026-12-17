#version 460
#include "common.glsl"

layout(location = 0) noperspective out vec4 col;
layout(location = 1) out vec3 stq;

void main() {
	Vert v = pc.verts.v[gl_VertexIndex];
	vec2 p = v.p + 0.5 / max(pc.scale, 1.0);
	gl_Position = vec4(p / pc.target * 2.0 - 1.0, v.z, 1.0);
	col = vec4(uvec4(v.c, v.c >> 8, v.c >> 16, v.c >> 24) & 0xffu);
	stq = vec3(v.st, v.q);
}
