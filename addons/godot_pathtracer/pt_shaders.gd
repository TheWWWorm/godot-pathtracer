extends RefCounted
## GLSL of the path tracer (pt_effect.gd). Compiled at run time
## (shader_compile_spirv_from_source): no import step, no offline toolchain.
##
## A hybrid tracer. The raster draws the visible surface and, under the raster
## contract (pt_contract.gd), leaves its albedo + emission in the colour buffer.
## Per pixel the ray program finds that surface in the traced scene, traces a
## soft sun shadow, one light picked by its contribution, a diffuse path and, on
## glossy surfaces, one reflection ray, and accumulates over frames. The filter
## program smooths the result, and the composite program relights the raster
## colour with it.
##
## A game changes the look without editing this file: "defines" overrides the
## tuning macros, "hooks" replaces any pt_hook_* function, and frame.user[]
## carries its own values. See README.md.
##
## The tracing compute shader uses Godot 4.8 ray queries to test cutouts
## during traversal and resolve the committed triangle's material.
##
## Origin: Demiurges' ELPathTraceShaders. Apache-2.0.

## The frame block, shared by the ray and filter programs. FRAME_BYTES plus 16
## per user vec4 and one bit per lamp rounded to words.
const FRAME_BYTES := 400
const FRAME := """
layout(set = 0, binding = 0, std430) readonly buffer Frame {
	mat4 inv_projection;    // device clip (y down, reversed 0..1 depth) to view
	mat4 camera;            // view to world
	mat4 previous_view_projection;
	vec4 camera_position;
	vec4 previous_camera_position;
	vec4 sun_direction;     // towards the sun; w = tan of the sun's angular radius
	vec4 sun_color;         // linear colour times energy; w = 1 while the sun shines
	vec4 ambient;           // sky radiance (the raster's flat ambient, linear); w = residual share at the last bounce
	uvec4 info;             // sample number, width, height, flags (1 history reset, 2 light view, 4 match debug, 8 proxies in debug, 16 motion vectors, 32 something is cut away, 64 same view, 128 lamp colour, 256 lamp count changed)
	uvec4 counts;           // lights, longest history, (unused), diffuse bounces
	vec4 fog;               // linear fog colour times energy; w = density (0 = no fog)
	vec4 tuning;            // x = sky strength, y = extra offset for fallback pixels, z = light-view gain, w = the sun's light_specular
	vec4 sky_top;           // sky seen by reflection rays (linear): zenith rgb, w = reflection strength (0 = no reflection rays)
	vec4 sky_horizon;       // horizon rgb, w = light-sphere radius scale in mirrors
	vec4 limits;            // x = history cap of pixels lit from the raster's normal (skinned, moving; 0 = none), y = pixels a lighting sample covers each way (1 = full resolution), z = strength of the sky picture (0 = none), w reserved
	vec4 user[PT_USER_VEC4]; // the game's own values, read by its hooks
	vec4 previous_projection_origin; // previous projection's last column, without world translation
	uint recoloured[];       // one bit per lamp, valid on a colour cut (info.w bit 128)
} frame;

// The lighting may be traced at a fraction of the picture's resolution: one
// pixel of each SCALE x SCALE cell is lit a frame, a different one each time.
#ifndef PT_STABLE_CELLS
#define PT_STABLE_CELLS 0
#endif
int pt_scale() { return max(int(frame.limits.y), 1); }
ivec2 pt_trace_size() { return (ivec2(frame.info.yz) + pt_scale() - 1) / pt_scale(); }
"""

## The traced scene snapshot, read by the tracing compute shader.
const SCENE := """
layout(set = 0, binding = 1) uniform accelerationStructureEXT scene;
layout(set = 0, binding = 2, std430) readonly buffer Corners { float corners[]; };
layout(set = 0, binding = 3, std430) readonly buffer CornerUVs { vec2 corner_uvs[]; };
struct Slot {
	uvec4 geometry;   // first corner, albedo layer, flags (bits 24-31: roughness * 255), emission layer
	vec4 tint;        // linear RGB; alpha cutoff (a soft card: opacity; glass: refractive index)
	vec4 emission;    // linear RGB, energy
	vec4 uv;          // UV scale XY and offset ZW; world-UV slots: scale XY, metres per repeat Z
	uvec4 more;       // finish layer (G roughness, B metallic), normal map layer, two words of the game's own
};
layout(set = 0, binding = 4, std430) readonly buffer Slots { Slot slots[]; };
layout(set = 0, binding = 5) uniform sampler2DArray albedo;
// Lights, four vec4 each: place and soft radius; linear RGB and reach;
// spot direction (light to scene) and cos(cone) (-2 for omni lights);
// cone exponent, distance decay, shadow clearance (negative for the viewer's
// own lights), light_specular.
layout(set = 0, binding = 6, std430) readonly buffer Lights { vec4 lights[]; };
// Which lights reach where (see LAMP_CELLS): a box of cells, and for each a bit a light.
layout(set = 0, binding = 11, std430) readonly buffer LampCells {
	vec4 lamp_low;       // the box's corner
	vec4 lamp_scale;     // cells a metre
	uvec4 lamp_size;     // how many cells each way
	uint lamp_cells[];
};
// Triangles of glowing surfaces, by corner / 3: an alias table that picks one by its area (Vose).
layout(set = 0, binding = 9, std430) readonly buffer Glows { vec2 glows[]; };
layout(set = 0, binding = 7) uniform sampler2D sky_picture;   // all round, linear (see sky_at)
#if PT_SHEETS > 0
layout(set = 0, binding = 10) uniform sampler2DArray sheets;   // textures kept at their own size
#endif
#if PT_USER_TEXTURES > 0
layout(set = 0, binding = 8) uniform sampler2D user_textures[PT_USER_TEXTURES];   // the game's own, for its hooks
#endif

const uint SLOT_ALPHA = 1u;
const uint SLOT_EMISSION_MULTIPLY = 2u;   // emission texture times colour, rather than plus
// Glass: a pane, which does not bend what is behind it. Anything else: a soft
// card, which rays pass by chance as its tint's alpha says.
const uint SLOT_THIN = 4u;
const uint SLOT_GLASS = 16u;              // seen through: reflects and refracts, see follow()
const uint SLOT_EMISSION = 8u;
const uint SLOT_CLAMP_UV = 32u;
const uint SLOT_WORLD_UV = 64u;
const uint SLOT_PROXY = 128u;
// Emission sampled through area lights: diffuse bounces skip it.
const uint SLOT_LIGHT_EMITTER = 1024u;
// The game's own flags, for its hooks.
const uint SLOT_USER_A = 256u;
const uint SLOT_USER_B = 512u;
const uint SLOT_USER_C = 2048u;
const uint SLOT_STIRS = 1048576u;         // it moved or bent lately (pt_effect.gd sets it)
// Bits 12-19: F0 (sqrt(F0) with PT_PERCEPTUAL_F0); bits 21-23: metallic; bits 24-31: roughness.

// Instance masks: geometry the raster also draws, stand-in shapes (proxies), then the viewer's own
// proxies and geometry, which the viewer's own lights (a flashlight held inside the body) ignore.
const uint RAY_GEOMETRY = 1u;
const uint RAY_PROXY = 2u;
const uint RAY_OWN_PROXY = 4u;
const uint RAY_OWN_GEOMETRY = 8u;
// Geometry only some rays meet: glass (the camera's and those already inside some), geometry that
// throws no sun shadow, and glows that light their surroundings but block nothing.
const uint RAY_GLASS = 16u;
const uint RAY_NO_SUN = 32u;
const uint RAY_GLOW = 64u;
// Seen by every ray but those that look for a shadow.
const uint RAY_SHADELESS = 128u;
const uint RAY_SUN = 15u;      // what shadows the sun
const uint RAY_MATCH = 41u;    // what the raster draws: GEOMETRY, OWN_GEOMETRY, NO_SUN
const uint RAY_ALL = 47u;      // all that is solid: RAY_SUN and NO_SUN
const uint NO_SLOT = 0xffffffffu;
const uint NO_LIGHT = 0xffffffffu;
const uint NO_TEXTURE = 0xffffffffu;

// The last ray's hit.
struct Payload {
	vec3 normal;     // world space, facing the ray's origin
	float distance;
	vec2 uv;
	uint instance;
	uint found;
	bool shadow_ray;
	vec2 bary;
	uint primitive;
	vec3 ab, ac;     // world-space edges shared by geometric and mapped normals
};

uint hash(uint x) {
	x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
	return x;
}

uint instance_slot(uint index) { return index & 0xffffu; }
// The byte the game gave this instance.
uint instance_byte(uint index) { return index >> 16u; }

vec3 corner(uint index) {
	return vec3(corners[index * 3u], corners[index * 3u + 1u], corners[index * 3u + 2u]);
}

vec2 surface_uv(uint slot, uint primitive, vec2 bary) {
	uint first = slots[slot].geometry.x + primitive * 3u;
	vec2 uv = corner_uvs[first] * (1.0 - bary.x - bary.y) + corner_uvs[first + 1u] * bary.x + corner_uvs[first + 2u] * bary.y;
	return uv * slots[slot].uv.xy + slots[slot].uv.zw;
}

// World-space UVs: triplanar by the dominant normal axis.
vec2 world_uv(Slot look, vec3 p, vec3 n) {
	vec3 a = abs(n);
	vec2 uv;
	if (a.y > 0.6) uv = p.xz;
	else if (a.x > a.z) uv = vec2(p.z, -p.y);
	else uv = vec2(p.x, -p.y);
	return uv / max(look.uv.z, 1e-4) * look.uv.xy;
}

vec4 sample_layer(uint layer, vec2 uv, float lod, uint flags) {
#if PT_SHEETS > 0
	if ((layer & 0x80000000u) != 0u) {
		// On a sheet, in its corner: which (bits 0-7) and its size less one (8-19, 20-30).
		vec2 size = vec2(float((layer >> 8u) & 4095u), float((layer >> 20u) & 2047u)) + 1.0;
		uv = (flags & SLOT_CLAMP_UV) != 0u ? clamp(uv, 0.0, 1.0) : fract(uv);
		uv = clamp(uv * size, vec2(0.5), size - 0.5) / vec2(textureSize(sheets, 0).xy);
		return textureLod(sheets, vec3(uv, float(layer & 255u)), 0.0);
	}
#endif
	if ((flags & SLOT_CLAMP_UV) != 0u) {
		vec2 edge = 0.5 / vec2(textureSize(albedo, int(lod)).xy);
		uv = clamp(uv, edge, 1.0 - edge);
	}
	return textureLod(albedo, vec3(uv, float(layer)), lod);
}

vec4 surface_albedo(Slot look, vec2 uv, float lod) {
	return look.geometry.y == NO_TEXTURE ? vec4(1.0) : sample_layer(look.geometry.y, uv, lod, look.geometry.z);
}

vec3 bounce_colour(Slot look, vec2 uv, float lod) {
#ifdef PT_NEAREST_TEXELS
	// A nearest lookup on a coarse mip still averages adjacent pixels.
	return look.tint.rgb * surface_albedo(look, uv, 0.0).rgb;
#else
	// Match the coverage test. Coarser mips mix the RGB of rejected
	// texels into reflected and diffuse light. Hooks can still sample
	// filtered alpha with surface_albedo for soft foliage shadows.
	uint flags = look.geometry.z;
	bool masked = (flags & SLOT_ALPHA) != 0u || (flags & (SLOT_THIN | SLOT_GLASS)) == SLOT_THIN;
	return look.tint.rgb * surface_albedo(look, uv, masked ? 0.0 : lod).rgb;
#endif
}

// Evaluate traced emission at base level. Coarser colour mips average
// encoded bytes and mix light from holes into surviving cutout texels.
vec3 surface_emission(Slot look, vec2 uv, float lod) {
	if ((look.geometry.z & SLOT_EMISSION) == 0u) return vec3(0.0);
	vec3 tex = look.geometry.w == NO_TEXTURE ? vec3(0.0) : sample_layer(look.geometry.w, uv, lod, look.geometry.z).rgb;
	if ((look.geometry.z & SLOT_EMISSION_MULTIPLY) != 0u) return look.emission.rgb * tex * look.emission.w;
	return (look.emission.rgb + tex) * look.emission.w;
}
"""

## Expands a slot's indexed vertices and UVs into the unindexed triangle
## corners the acceleration structures read. One workgroup per job of up to
## 64 corners; a job is four words: first source vertex, first index, first
## corner, then the corner count (7 bits) and the slot. A game's "deform" bends
## the vertices on the way (wind, say).
const EXPAND := """
layout(local_size_x = 64) in;
layout(set = 0, binding = 0, std430) readonly buffer Source { float source[]; };
layout(set = 0, binding = 1, std430) readonly buffer Indices { uint indices[]; };
layout(set = 0, binding = 2, std430) writeonly buffer Corners { float corners[]; };
layout(set = 0, binding = 3, std430) readonly buffer SourceUVs { vec2 source_uvs[]; };
layout(set = 0, binding = 4, std430) writeonly buffer CornerUVs { vec2 corner_uvs[]; };
layout(set = 0, binding = 5, std430) readonly buffer Jobs { uvec4 jobs[]; };
layout(set = 0, binding = 6, std430) readonly buffer Deforms { vec4 deforms[]; };   // PT_DEFORM_VEC4 a slot
layout(push_constant, std430) uniform Push {
	uint base;
	uint pose_jobs;
	uint pad1;
	uint pad2;
} push;

//DEFORM

void main() {
	uint index = push.base + gl_WorkGroupID.x;
	uvec4 job = jobs[index];
	uint k = gl_LocalInvocationID.x;
	if (k >= (job.w & 127u)) return;
	uint v = job.x + indices[job.y + k];
	uint o = job.z + k;
	vec3 p = vec3(source[v * 3u], source[v * 3u + 1u], source[v * 3u + 2u]);
#ifdef PT_HOOK_DEFORM
	p = pt_hook_deform(p, source_uvs[v], job.w >> 7u);
#endif
	corners[o * 3u] = p.x;
	corners[o * 3u + 1u] = p.y;
	corners[o * 3u + 2u] = p.z;
	if (index >= push.pose_jobs) corner_uvs[o] = source_uvs[v];
}
"""

## Skins a slot's rest pose into its source vertices, four or eight weights a vertex.
## Matrices are three rows a bind, mesh space.
const SKIN := """
#version 450
layout(local_size_x = 64) in;
layout(set = 0, binding = 0, std430) readonly buffer Rest { float rest[]; };
layout(set = 0, binding = 1, std430) readonly buffer Bones { uvec4 bones[]; };
layout(set = 0, binding = 2, std430) readonly buffer Weights { vec4 weights[]; };
layout(set = 0, binding = 3, std430) readonly buffer Matrices { vec4 matrices[]; };
layout(set = 0, binding = 4, std430) writeonly buffer Source { float source[]; };
layout(push_constant, std430) uniform Push {
	uint first;
	uint count;
	uint binds;
	uint groups_per_vertex;
} push;

void main() {
	uint i = gl_GlobalInvocationID.x + gl_WorkGroupID.y * gl_NumWorkGroups.x * 64u;
	if (i >= push.count) return;
	vec4 p = vec4(rest[i * 3u], rest[i * 3u + 1u], rest[i * 3u + 2u], 1.0);
	vec3 skinned = vec3(0.0);
	float total = 0.0;
	for (uint group = 0u; group < push.groups_per_vertex; ++group) {
		uint at = i * push.groups_per_vertex + group;
		vec4 ws = weights[at];
		uvec4 bs = bones[at];
		for (uint k = 0u; k < 4u; k++) {
			float w = ws[k];
			uint b = bs[k];
			if (w <= 0.0 || b >= push.binds) continue;
			skinned += w * vec3(dot(matrices[b * 3u], p), dot(matrices[b * 3u + 1u], p), dot(matrices[b * 3u + 2u], p));
			total += w;
		}
	}
	skinned = total > 0.0 ? skinned / total : p.xyz;
	uint o = (push.first + i) * 3u;
	source[o] = skinned.x;
	source[o + 1u] = skinned.y;
	source[o + 2u] = skinned.z;
}
"""

const POSED_LIMIT := 1024 # ten bits per index in the packed CDF search range

## One workgroup per deforming light, after skinning and corner expansion.
## Keep the current bounds and area on the GPU, including the game deformation hook.
const POSED_GLOW := """#version 460
layout(local_size_x = 64) in;
layout(set = 0, binding = 0, std430) readonly buffer Corners { float xyz[]; };
layout(set = 0, binding = 1, std430) buffer Lights { vec4 lights[]; };
layout(set = 0, binding = 2, std430) writeonly buffer Glows { vec2 glows[]; };
layout(push_constant, std430) uniform Push {
	int first; // complemented if this pose already has an area table
	uint triangles;
	uint lamp;
	uint transform;
} push;
shared vec4 low[64];
shared vec4 high[64];
const uint LIMIT = %du;
shared float mass[LIMIT];
shared float offset[65];
shared uint starts[LIMIT + 1u];

// First triangle whose cumulative area exceeds the start of bucket i.
uint lower_triangle(uint i) {
	uint a = 0u, b = push.triangles - 1u;
	while (a < b) {
		uint mid = (a + b) >> 1u;
		if (mass[mid] <= float(i)) a = mid + 1u;
		else b = mid;
	}
	return a;
}

// Local area CDF in units of one bucket. Pack the two triangle indices
// bounding each bucket into its second word so rays search only that span.
void make_table(uint base, uint lane) {
	uint width = (push.triangles + 63u) / 64u;
	uint start = lane * width, end = min(start + width, push.triangles);
	float sum = 0.0;
	for (uint i = start; i < end; i++) {
		sum += mass[i];
		mass[i] = sum;
	}
	offset[lane + 1u] = sum;
	barrier();
	if (lane == 0u) {
		offset[0] = 0.0;
		for (uint i = 1u; i <= 64u; i++) offset[i] += offset[i - 1u];
	}
	barrier();
	for (uint i = start; i < end; i++) {
		float fraction = (offset[lane] + mass[i]) / offset[64];
		mass[i] = i + 1u == push.triangles ? float(push.triangles) : fraction * float(push.triangles);
	}
	barrier();
	for (uint i = lane; i < push.triangles; i += 64u)
		starts[i] = lower_triangle(i);
	if (lane == 0u) starts[push.triangles] = push.triangles;
	barrier();
	for (uint i = lane; i < push.triangles; i += 64u) {
		uint lo = starts[i], hi = starts[i + 1u];
		// The right boundary is exclusive. Equally sized triangles
		// then need just the initial lookup, with no search at all.
		if (hi > lo && mass[hi - 1u] >= float(i + 1u)) --hi;
		glows[base + i] = vec2(mass[i], float(lo | (hi << 10u)));
	}
}

vec3 point(uint i) {
	return vec3(xyz[i], xyz[i + 1u], xyz[i + 2u]);
}

void main() {
	uint lane = gl_LocalInvocationIndex;
	uint at = push.transform * 4u;
	vec4 x = lights[at], y = lights[at + 1u], z = lights[at + 2u];
	mat3 basis = transpose(mat3(x.xyz, y.xyz, z.xyz));
	vec3 lo = vec3(1e30), hi = -lo;
	float area = 0.0, local = 0.0;
	uint first = uint(push.first < 0 ? ~push.first : push.first);
	for (uint t = lane; t < push.triangles; t += 64u) {
		uint i = first * 3u + t * 9u;
		vec3 p = point(i), q = point(i + 3u), r = point(i + 6u);
		vec3 a = basis * p, b = basis * q, c = basis * r;
		lo = min(lo, min(a, min(b, c)));
		hi = max(hi, max(a, max(b, c)));
		area += 0.5 * length(cross(basis * (q - p), basis * (r - p)));
		if (push.triangles <= LIMIT) {
			float weight = 0.5 * length(cross(q - p, r - p));
			if (push.first >= 0) mass[t] = weight;
			local += weight;
		}
	}
	low[lane] = vec4(lo, area);
	high[lane] = vec4(hi, local);
	for (uint step = 32u; step != 0u; step >>= 1u) {
		barrier();
		if (lane < step) {
			low[lane].xyz = min(low[lane].xyz, low[lane + step].xyz);
			low[lane].w += low[lane + step].w;
			high[lane].xyz = max(high[lane].xyz, high[lane + step].xyz);
			high[lane].w += high[lane + step].w;
		}
	}
	if (lane == 0u) {
		uint base = push.lamp * 4u;
		float radius = length(high[0].xyz - low[0].xyz) * 0.5;
		lights[base] = vec4((high[0].xyz + low[0].xyz) * 0.5 + vec3(x.w, y.w, z.w), radius);
		lights[base + 1u].w = lights[base + 3u].z + radius;
		lights[base + 2u].z = low[0].w;
		lights[base + 3u].x = high[0].w;
	}
	barrier();
	if (push.first >= 0 && high[0].w > 0.0) {
		uvec2 table = uvec2(lights[at + 3u].xy);
		make_table(table.x | (table.y << 16u), lane);
	}
}
""" % POSED_LIMIT

## Up to so many lights need no cells: going through them all is as fast.
const FEW_LAMPS := 4
const DIRECT_LAMP_LIMIT := 16
const MAX_LAMP_CELLS := 8192
## Sorts the lights into the cells of a box round them, by where they reach:
## a ray then goes through the few that light its surroundings, rather than
## through them all. The cells on the rim go on for ever, so the box may leave
## out what lies far off.
const LAMP_CELLS := """
#version 450
layout(local_size_x = 64) in;
layout(set = 0, binding = 0, std430) readonly buffer Lights { vec4 lights[]; };
layout(set = 0, binding = 1, std430) writeonly buffer LampCells {
	vec4 lamp_low;
	vec4 lamp_scale;
	uvec4 lamp_size;
	uint lamp_cells[];
};
layout(push_constant, std430) uniform Push {
	uint count;
	uint pad0;
	uint pad1;
	uint pad2;
} push;

const uint MOST = 8192u;   // MAX_LAMP_CELLS

// Cache only the rows needed for binning. Larger budgets use the
// storage buffer directly, without a per-lamp branch in either program.
#define PT_GRID_CACHE 0
#if PT_GRID_CACHE > 0
shared vec4 cache[PT_GRID_CACHE];
#endif

vec4 record_at(uint i) {
	return vec4(lights[i * 4u].xyz, lights[i * 4u + 1u].w);
}

vec4 read_at(uint i) {
#if PT_GRID_CACHE > 0
	return cache[i];
#else
	return record_at(i);
#endif
}

uint lamp_bit(uint i, vec3 from, vec3 to) {
	vec4 item = read_at(i);
	vec3 place = item.xyz;
	float reach = max(item.w * 1.001 + 0.002, 0.0);
	vec3 delta = clamp(place, from, to) - place;
	return dot(delta, delta) < reach * reach ? 1u << (i & 31u) : 0u;
}

void main() {
#if PT_GRID_CACHE > 0
	for (uint i = gl_LocalInvocationID.x; i < push.count; i += 64u) cache[i] = record_at(i);
	barrier();
#endif
	float mean = 0.0;
	for (uint i = 0u; i < push.count; i++) mean += read_at(i).w / float(push.count);
	vec3 low = vec3(3.4e38), high = vec3(-3.4e38);
	for (uint i = 0u; i < push.count; i++) {
		vec4 item = read_at(i);
		vec3 place = item.xyz;
		float reach = max(min(item.w, mean), 0.5);
		low = min(low, place - reach);
		high = max(high, place + reach);
	}
	// At large coordinates place +/- 0.5 can round to the same float.
	vec3 extent = max(high - low, vec3(1.0));
	float side = pow(extent.x * extent.y * extent.z / (0.75 * float(MOST)), 1.0 / 3.0);
	uvec3 size = uvec3(1u);
	for (int i = 0; i < 64; i++) {
		vec3 wanted = clamp(floor(extent / side), vec3(1.0), vec3(1024.0));
		size = clamp(uvec3(wanted), uvec3(1u), uvec3(1024u));
		if (wanted.x * wanted.y * wanted.z <= float(MOST)) break;
		side *= 1.1;
	}
	// Extreme aspect ratios can exhaust the sizing loop. Never address a
	// cell beyond the allocation, even when two axes hit the 1024 cap.
	while (size.x * size.y * size.z > MOST) {
		if (size.x >= size.y && size.x >= size.z) size.x /= 2u;
		else if (size.y >= size.z) size.y /= 2u;
		else size.z /= 2u;
	}
	if (gl_GlobalInvocationID.x == 0u) {
		lamp_low = vec4(low, 0.0);
		lamp_scale = vec4(vec3(size) / extent, 0.0);
		lamp_size = uvec4(size, 0u);
	}
	uint index = gl_GlobalInvocationID.x;
	if (index >= size.x * size.y * size.z) return;
	uvec3 cell = uvec3(index % size.x, index / size.x % size.y, index / (size.x * size.y));
	vec3 from = low + extent * vec3(cell) / vec3(size), to = low + extent * vec3(cell + 1u) / vec3(size);
	// Position-to-cell and cell-to-position round differently. Allow
	// four binary32 epsilons at world scale before the exact ray test.
	vec3 pad = max(vec3(0.0), 4.76837158e-7 * max(extent, max(abs(low), abs(high))) - 0.002);
	from -= pad;
	to += pad;
	from = mix(from, vec3(-3.4e38), equal(cell, uvec3(0u)));
	to = mix(to, vec3(3.4e38), equal(cell + 1u, size));
	uint words = (push.count + 31u) / 32u;
	for (uint w = 0u; w < words; w++) {
		uint bits = 0u;
		uint i = w * 32u, end = min(i + 32u, push.count);
		for (; i + 8u <= end; i += 8u) {
			bits |= lamp_bit(i + 0u, from, to);
			bits |= lamp_bit(i + 1u, from, to);
			bits |= lamp_bit(i + 2u, from, to);
			bits |= lamp_bit(i + 3u, from, to);
			bits |= lamp_bit(i + 4u, from, to);
			bits |= lamp_bit(i + 5u, from, to);
			bits |= lamp_bit(i + 6u, from, to);
			bits |= lamp_bit(i + 7u, from, to);
		}
		for (; i < end; i++) bits |= lamp_bit(i, from, to);
		lamp_cells[index * words + w] = bits;
	}
}
"""

## The tracing program's functions: sampling, materials, lights, hits.
const LIBRARY := """
// Hooks see the picture coordinate, even when lighting work is grouped.
ivec2 pt_pixel;
#define PT_PIXEL pt_pixel
rayQueryEXT query;
Payload payload;   // the last ray's hit
layout(set = 1, binding = 0) uniform sampler2D depth_buffer;
layout(set = 1, binding = 1) uniform sampler2D normal_roughness;
// Lighting images, one texel a cell (see pt_scale).
layout(set = 1, binding = 2, rgba16f) uniform readonly image2D previous_light;
layout(set = 1, binding = 3, rgba16f) uniform readonly image2D previous_guide;
layout(set = 1, binding = 4, rgba16f) uniform writeonly image2D light_out;   // rgb lighting, a history length
layout(set = 1, binding = 5, rgba16f) uniform writeonly image2D guide_out;   // world normal, distance (w 0 = not traced)
// Picture images, one texel a pixel.
layout(set = 1, binding = 6, rgba16f) uniform writeonly image2D primary_out; // traced emission of the surface
layout(set = 1, binding = 12, rgba16f) uniform writeonly image2D surface_out; // as guide_out (where w is 0, x = distance)
// The sun's visibility over recent frames (r), how many (g), the lights'
// unshadowed level (b). Where it changes, the lighting history is cut short.
// g also holds how long a moving shadow counts, times 16. Negative g
// stores a resting lamp blocker alongside the sun sample (see below).
layout(set = 1, binding = 7, rgba16f) uniform readonly image2D previous_sun;
layout(set = 1, binding = 8, rgba16f) uniform writeonly image2D sun_out;
// The raster colour: albedo + emission while tracing (the specular share below).
layout(set = 1, binding = 9, rgba16f) uniform readonly image2D raster_color;
// Specular (reflections and highlights), kept apart from the diffuse light: short history, no a-trous,
// added on top of the relit colour by the composite. rgb, a = history length.
layout(set = 1, binding = 10, rgba16f) uniform readonly image2D previous_spec;
layout(set = 1, binding = 11, rgba16f) uniform writeonly image2D spec_out;
// The raster's motion vectors: where the surface was last frame, less where it is (screen UV).
layout(set = 1, binding = 13) uniform sampler2D motion;
#ifdef PT_MARK_IMAGES
layout(set = 1, binding = 14, r32ui) uniform readonly uimage2D previous_mark;
layout(set = 1, binding = 15, r32ui) uniform writeonly uimage2D mark_out;
layout(set = 1, binding = 17, r32ui) uniform writeonly uimage2D pixel_mark_out;
#endif
#if PT_GUIDES != 0
// For a denoiser that wants guides (setup "guides"), a texel a pixel: roughness, metal, f0
// and how far the reflection ray went (0: none was cast), as pt_hook_guides leaves them.
layout(set = 1, binding = 16, rgba16f) uniform writeonly image2D material_out;
#define PT_MATERIAL(at, value) imageStore(material_out, at, value)
#else
#define PT_MATERIAL(at, value)
#endif

#define BOUNCES int(frame.counts.w)
#ifndef BOUNCE_REACH
#define BOUNCE_REACH 80.0   // metres a bounce ray looks
#endif
#ifndef MATCH_NEAR
#define MATCH_NEAR(d) max(0.005, 0.0008 * (d))
#endif
#ifndef MATCH_FAR
#define MATCH_FAR(d) max(0.12, 0.004 * (d))
#endif
// How far above a visible surface its rays begin: what is narrower than that is in the dark.
#ifndef RAY_OFFSET
#define RAY_OFFSET(d) (0.02 + (d) * 0.001)
#endif
#ifndef PT_REQUIRE_TAG
#define PT_REQUIRE_TAG 0   // 1: only pixels the raster contract marked are traced
#endif
#ifndef PT_MATCH_OPEN
#define PT_MATCH_OPEN 0   // 1: the camera's rays ask pt_hook_open too (the raster cuts away the same)
#endif
#ifndef PT_MATTE
#define PT_MATTE 0   // 1: nothing mirrors, shines or is glass, so the code for that is left out
#endif
#ifndef PT_FINISH_MAPS
#define PT_FINISH_MAPS 1  // 0: no look has normal or roughness maps
#endif
#ifndef PT_GLASS
#define PT_GLASS 1        // 0: nothing is glass
#endif
#ifdef PT_AUTO_GLASS
layout(constant_id = 0) const bool pt_has_glass = true;
#else
const bool pt_has_glass = PT_GLASS != 0;
#endif
#ifndef PT_RECTS
#define PT_RECTS 1        // 0: no light is a rectangle
#endif
#ifndef PT_SPOTS
#define PT_SPOTS 1        // 0: no light is a spotlight
#endif
#ifndef PT_REUSE_FALLOFF
#define PT_REUSE_FALLOFF 0  // 1: the falloff hook is pure for each lamp lookup
#endif
#ifndef PT_WORLD_UV
#define PT_WORLD_UV 1     // 0: no look has "world_uv"
#endif
#ifndef PT_SOFT_CARDS
#define PT_SOFT_CARDS 1   // 0: no look is "soft"
#endif
#ifndef PT_SOLID_SHADOWS
#define PT_SOLID_SHADOWS 0   // 1: what is cut away throws the shadow of the whole (faster where much is)
#endif
#ifndef LAMP_JITTER
#define LAMP_JITTER(size) ((size) * 0.7)   // how far from a lamp's middle its shadow rays end
#endif
#ifndef LAMP_BOUNCE_SHADOWS
#define LAMP_BOUNCE_SHADOWS 1   // 0: lamps light bounces unshadowed (faster)
#endif
// Tuning: a game overrides any of these in its "defines".
#ifndef SUN_HISTORY
#define SUN_HISTORY 8.0
#endif
#ifndef SUN_CHANGE
#define SUN_CHANGE 0.7   // a change of the sun's visibility that cuts the lighting history
#endif
#ifndef SUN_CHANGE_HISTORY
#define SUN_CHANGE_HISTORY 1.0
#endif
#ifndef EFFECT_CHANGE
#define EFFECT_CHANGE 0.15   // a relative change of the lights' level that cuts it
#endif
#ifndef EFFECT_JUMP_HISTORY
#define EFFECT_JUMP_HISTORY 1.0   // what a change twice that leaves of it; 0: the new light at once, with its noise
#endif
#ifndef EFFECT_CHANGE_HISTORY
#define EFFECT_CHANGE_HISTORY 3.0
#endif
#ifndef EFFECT_FLOOR
#define EFFECT_FLOOR 0.05
#endif
#ifndef PT_SEPARATE_SURFACES
#define PT_SEPARATE_SURFACES 0   // 1: light is never smoothed from one object to another (flat cards that face alike)
#endif
#ifndef SPHERE_ROUGHNESS
#define SPHERE_ROUGHNESS 0.2   // below this a reflection ray sees lamps as glowing spheres; above it they come from light samples
#endif
#ifndef REFLECT_ROUGHNESS
#define REFLECT_ROUGHNESS 0.42   // above this no reflection ray is traced (light highlights only)
#endif
#ifndef SPEC_HISTORY
#define SPEC_HISTORY 12.0   // longest history of glossy reflections
#endif
#ifndef INDIRECT_CLAMP
#define INDIRECT_CLAMP 1.5   // firefly clamp of one bounce path
#endif
#ifndef PT_KEPT_LIGHT
#define PT_KEPT_LIGHT PT_PLAIN_LIGHT   // 1: bounces and reflections take the light of what they find from the last frame, where that shows it
#endif
#ifndef PT_STOP_BLACK
#define PT_STOP_BLACK 0   // skip lighting a hit that passes on no energy
#endif
#ifndef PT_LAMP_CELLS
#define PT_LAMP_CELLS PT_MANY_LIGHTS   // 0: every ray goes through all the lights
#endif
#ifndef METAL_DIFFUSE
#define METAL_DIFFUSE 0.0   // the diffuse light a bare metal still shows (none, in truth)
#endif
#ifndef MIRROR_HISTORY
#define MIRROR_HISTORY 4.0
#endif
#ifndef MOVING_HISTORY
#define MOVING_HISTORY 4.0   // longest history of the light on something moving
#endif
#ifndef STIR_HISTORY
#define STIR_HISTORY 3.0   // longest history of the light where something that moves throws a shadow ...
#endif
#ifndef STIR_FRAMES
#define STIR_FRAMES 8.0    // ... or did this many frames ago
#endif
#ifndef PT_STIRS
#define PT_STIRS 1   // 0: such shadows trail behind
#endif
#ifndef PT_LAST_BLOCKER
#define PT_LAST_BLOCKER PT_STIRS
#endif
#ifndef STREAK_HISTORY
#define STREAK_HISTORY 24.0
#endif
// What the camera sees at this pixel, as the hooks get it.
struct PtSurface {
	vec3 eye;
	vec3 view;              // towards the camera
	vec3 position;
	vec3 normal;            // the raster's (smoothed, normal mapped)
	vec3 geometric_normal;
	float distance;         // from the camera
	uint slot;              // its record in slots[] (NO_SLOT when fallback)
	uint instance_byte;     // what the game gave this instance
	vec2 uv;
	vec3 emission;          // its traced glow, which the composite leaves unlit
	float tag;              // the game's word to pt_hook_composite (as it comes: 1 traced, 0 fallback, 2 glass)
	bool fallback;          // not in the traced scene: lit from the raster's position and normal
	float roughness;        // of its reflections
	float f0;
	float metal;
	float sheen_roughness;  // of its light highlights
	float sheen_f0;
	float streak;           // 0 round reflections .. 1 stretched along streak_axis (unit, in the surface)
	vec3 streak_axis;
	float through;          // the share of the sun it lets through from its far side (a leaf, a feather)
	vec4 user;              // the game's, from pt_hook_surface to pt_hook_lighting
};

// Where a bounce or a reflection lands, as pt_hook_hit gets it.
struct PtHit {
	uint slot;
	uint instance_byte;
	vec3 position;
	vec3 normal;
	vec3 direction;         // of the ray
	vec2 uv;
	float distance;
	bool mirrored;          // a reflection's or a look through glass, else a bounce's
	vec3 albedo;
	vec3 emission;
};

// How far the bounce path being traced got at first (1e6: to the sky), for
// pt_hook_indirect and the hooks after it; negative before that. A short way
// means a corner, as ambient occlusion has it.
float pt_first_bounce = -1.0;
// Incoming diffuse weight for HIT and SKY, including survival compensation.
vec3 pt_path_weight = vec3(1.0);

// For pt_hook_shade to set: how much of the sun reaches the surface (below 0:
// it faces away) and how bright the lamps are there. Where these change, the
// light kept from earlier frames is given up, as on any other surface.
float pt_seen_sun = -1.0;
float pt_seen_lamps = 0.0;
float pt_recoloured = 0.0;

// How far the last reflection or refraction ray (follow()) went, 0 before one is cast.
float pt_reflect_distance = 0.0;

// The light a surface receives, by where it came from.
struct PtLight {
	vec3 sun;
	vec3 lamps;
	vec3 indirect;          // bounces and sky
	vec3 mirrored;          // what pt_hook_mirror returned
};

// Hooks: a game replaces one by defining its macro and the function in its
// "hooks" source (see DEFAULT_HOOKS for what each does when it does not).
// They may call anything in this file.
bool pt_hook_open(Slot look, vec3 p);
void pt_hook_surface(inout PtSurface s);
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light);
vec3 pt_hook_mirror(PtSurface s, vec3 origin, uint mask, inout uint state);
void pt_hook_hit(inout PtHit h);
vec3 pt_hook_sky(vec3 direction, bool mirrored);
float pt_hook_cosine(float n_dot_l);
vec3 pt_hook_sun(float n_dot_l, uint slot);
float pt_hook_falloff(uint light, float d);
float pt_hook_lamp_history(vec4 extra, float level);
vec3 pt_hook_lamps(vec3 received, float level);
vec3 pt_hook_indirect(vec3 light);
vec3 pt_hook_lighting(PtSurface s, PtLight light);
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state);
vec3 pt_hook_haze(vec3 eye, vec3 direction, float distance, inout uint state);
float pt_hook_history(PtSurface s, float history);
vec4 pt_hook_guides(PtSurface s, vec4 material);

// The sky's picture, laid out as Godot's environment_bake_panorama does.
vec3 sky_at(vec3 d, float lod) {
	return textureLod(sky_picture, vec2(atan(-d.x, -d.z) * 0.15915494, acos(clamp(d.y, -1.0, 1.0)) * 0.31830989), lod).rgb;
}

// What a bounce ray that escapes brings back: the sky's picture where there is
// one, else the raster's flat ambient as a sky, so that what an open, level
// floor receives from the whole hemisphere equals the raster's ambient.
vec3 sky(vec3 direction) {
	if (frame.limits.z > 0.0) return sky_at(direction, 3.0) * frame.limits.z * frame.tuning.x;
	return frame.ambient.rgb * frame.tuning.x * (direction.y > 0.0 ? 1.0 : 0.1);
}

// Godot's Schlick-GGX specular (specular_schlick_ggx, SPECULAR 0.5: f0 0.04,
// f90 1) for one light direction, times NdotL and the pi Godot folds into
// light energy, for the direct sun and light samples.
float specular_ggx(vec3 n, vec3 v, vec3 l, float roughness, float f0) {
	float nl = dot(n, l);
	if (nl <= 0.0) return 0.0;
	vec3 h = normalize(v + l);
	float nv = max(dot(n, v), 1e-4);
	// A rounded unit dot above one spikes the GGX peak and makes pow undefined.
	float nh = clamp(dot(n, h), 0.0, 1.0);
	float lh = clamp(dot(l, h), 0.0, 1.0);
	float alpha = max(roughness * roughness, 0.002);
	float a = nh * alpha;
	float k = alpha / (1.0 - nh * nh + a * a);
	float d = k * k / 3.14159265;
	float g = 0.5 / mix(2.0 * nl * nv, nl + nv, alpha);
	float f = f0 + (1.0 - f0) * pow(1.0 - lh, 5.0);
	return 3.14159265 * nl * d * g * f;
}

vec3 fresnel(vec3 f0, float vh) {
	return f0 + (1.0 - f0) * pow(1.0 - clamp(vh, 0.0, 1.0), 5.0);
}

// Smith G1 for GGX (the masking of one direction).
float smith_g1(float nx, float alpha) {
	float a2 = alpha * alpha;
	return 2.0 * nx / (nx + sqrt(a2 + (1.0 - a2) * nx * nx));
}

// GGX visible-normal sampling (Heitz 2018), tangent space (z = normal).
vec3 ggx_vndf(vec3 v, float alpha, float u1, float u2) {
	vec3 vh = normalize(vec3(alpha * v.x, alpha * v.y, v.z));
	float lensq = vh.x * vh.x + vh.y * vh.y;
	vec3 t1 = lensq > 0.0 ? vec3(-vh.y, vh.x, 0.0) * inversesqrt(lensq) : vec3(1.0, 0.0, 0.0);
	vec3 t2 = cross(vh, t1);
	float r = sqrt(u1), phi = 6.2831853 * u2;
	float a = r * cos(phi), b = r * sin(phi);
	float s = 0.5 * (1.0 + vh.z);
	b = (1.0 - s) * sqrt(max(0.0, 1.0 - a * a)) + s * b;
	vec3 nh = a * t1 + b * t2 + sqrt(max(0.0, 1.0 - a * a - b * b)) * vh;
	return normalize(vec3(alpha * nh.x, alpha * nh.y, max(nh.z, 1e-5)));
}

// Anisotropic GGX visible normals (tangent space, z = normal): ax along x, ay along y.
vec3 ggx_vndf_aniso(vec3 v, float ax, float ay, float u1, float u2) {
	vec3 vh = normalize(vec3(ax * v.x, ay * v.y, v.z));
	float lensq = vh.x * vh.x + vh.y * vh.y;
	vec3 t1 = lensq > 0.0 ? vec3(-vh.y, vh.x, 0.0) * inversesqrt(lensq) : vec3(1.0, 0.0, 0.0);
	vec3 t2 = cross(vh, t1);
	float r = sqrt(u1), phi = 6.2831853 * u2;
	float a = r * cos(phi), b = r * sin(phi);
	float s = 0.5 * (1.0 + vh.z);
	b = (1.0 - s) * sqrt(max(0.0, 1.0 - a * a)) + s * b;
	vec3 nh = a * t1 + b * t2 + sqrt(max(0.0, 1.0 - a * a - b * b)) * vh;
	return normalize(vec3(ax * nh.x, ay * nh.y, max(nh.z, 1e-5)));
}

// The sky as reflections see it (linear): horizon to zenith.
vec3 sky_radiance(vec3 d) {
	if (frame.limits.z > 0.0) return sky_at(d, 0.0) * frame.limits.z;
	if (d.y <= 0.0) return frame.sky_horizon.rgb * 0.3;
	return mix(frame.sky_horizon.rgb, frame.sky_top.rgb, sqrt(d.y));
}

// Godot's directional light: Lambert, its 1/pi already folded into the energy.
vec3 sunlight(float n_dot_l) {
	if (frame.sun_color.w < 0.5) return vec3(0.0);
	return frame.sun_color.rgb * pt_hook_cosine(n_dot_l);
}

void triangle(inout Payload hit, out vec3 a, out vec3 b, out vec3 c) {
	uint first = slots[instance_slot(hit.instance)].geometry.x + hit.primitive * 3u;
	a = corner(first); b = corner(first + 1u); c = corner(first + 2u);
}

void take_edges(inout Payload hit, mat4x3 place) {
	vec3 a, b, c;
	triangle(hit, a, b, c);
	hit.ab = mat3(place) * (b - a);
	hit.ac = mat3(place) * (c - a);
}

vec3 world_normal(inout Payload hit, vec3 direction) {
	vec3 n = cross(hit.ab, hit.ac);
	return length(n) > 0.0 ? normalize(n) : -direction;
}

// Texture coordinates, needed for every candidate (cutouts the ray passes
// through too). World-UV slots need the hit point and the triangle's normal.
void resolve_coverage(inout Payload hit, vec3 origin, vec3 direction) {
	uint slot = instance_slot(hit.instance);
	uint flags = slots[slot].geometry.z;
	if (hit.shadow_ray && (flags & (SLOT_ALPHA | SLOT_THIN)) == 0u) return;
	if (PT_WORLD_UV != 0 && (flags & SLOT_WORLD_UV) != 0u)
		hit.uv = world_uv(slots[slot], origin + direction * hit.distance, world_normal(hit, direction));
	else
		hit.uv = surface_uv(slot, hit.primitive, hit.bary);
}

// Completes the accepted hit: its normal facing the ray.
void resolve_hit(inout Payload hit, vec3 direction) {
	if (hit.shadow_ray) return;
	vec3 n = world_normal(hit, direction);
	hit.normal = dot(n, direction) > 0.0 ? -n : n;
}

uint pt_seed = 0u;

// Parallel rays need different draws even on one triangle. Repeated
// instances can share both the material slot and the primitive number,
// so use the TLAS instance index to decorrelate stacked cards.
bool soft_open(Slot look, vec3 direction) {
	if ((look.geometry.z & (SLOT_THIN | SLOT_GLASS)) != SLOT_THIN) return false;
	uint instance = rayQueryGetIntersectionInstanceIdEXT(query, false);
	uint seed = hash(pt_seed ^ frame.info.x ^ (instance * 0x9e3779b9u) ^ (payload.primitive * 0x85ebca6bu)
		^ floatBitsToUint(direction.x) ^ (floatBitsToUint(direction.z) * 31u));
	return float(seed >> 8) / 16777216.0 >= surface_albedo(look, payload.uv, 0.0).a * look.tint.a;
}

// Whether the ray goes on through the hit in the payload.
bool opened(vec3 origin, vec3 direction) {
	resolve_coverage(payload, origin, direction);
	Slot look = slots[instance_slot(payload.instance)];
	// (the game first: it may count what the ray passes, such as leaves that let some light through)
	return pt_hook_open(look, origin + direction * payload.distance)
		|| ((look.geometry.z & SLOT_ALPHA) != 0u && surface_albedo(look, payload.uv, 0.0).a < look.tint.a)
		|| (PT_SOFT_CARDS != 0 && soft_open(look, direction));
}

// Takes over into `payload` what the query is at: false what it passes, true where it ended.
// (One line: in a checkout with Windows line ends, GDScript would eat a backslash at a line's end.)
#define TAKE(ended) payload.distance = rayQueryGetIntersectionTEXT(query, ended); payload.instance = uint(rayQueryGetIntersectionInstanceCustomIndexEXT(query, ended)); payload.primitive = uint(rayQueryGetIntersectionPrimitiveIndexEXT(query, ended)); payload.bary = rayQueryGetIntersectionBarycentricsEXT(query, ended); if (ended || (PT_WORLD_UV != 0 && (slots[instance_slot(payload.instance)].geometry.z & SLOT_WORLD_UV) != 0u)) take_edges(payload, rayQueryGetIntersectionObjectToWorldEXT(query, ended));

// Traces one ray past what is cut away (pt_effect.gd makes only that other than opaque).
void pass_through(uint flags, uint mask, vec3 origin, vec3 direction, float max_distance) {
	rayQueryInitializeEXT(query, scene, flags, mask, origin, 0.0, direction, max_distance);
	while (rayQueryProceedEXT(query)) {
		TAKE(false)
		if (!opened(origin, direction)) rayQueryConfirmIntersectionEXT(query);
	}
	payload.found = rayQueryGetIntersectionTypeEXT(query, true) == gl_RayQueryCommittedIntersectionNoneEXT ? 0u : 1u;
}

// Traces one ray to the first surface, cut away there or not, and records it in `payload`.
void shoot(uint flags, uint mask, vec3 origin, float start, vec3 direction, float max_distance) {
	rayQueryInitializeEXT(query, scene, flags | gl_RayFlagsOpaqueEXT, mask, origin, start, direction, max_distance);
	while (rayQueryProceedEXT(query)) {}
	payload.found = rayQueryGetIntersectionTypeEXT(query, true) == gl_RayQueryCommittedIntersectionNoneEXT ? 0u : 1u;
	if (payload.found == 0u) return;
	TAKE(true)
}

Payload closest(vec3 origin, vec3 direction, float max_distance, uint mask, uint flags, bool shadow_ray) {
	payload.shadow_ray = shadow_ray;
	pass_through(flags, mask, origin, direction, max_distance);
	if (payload.found == 0u) return payload;
	TAKE(true)
	resolve_coverage(payload, origin, direction);
	resolve_hit(payload, direction);
	return payload;
}

// Whether something that moves shadows what the camera sees (rays from there: pt_at_first).
bool pt_stirred = false, pt_at_first = false;
uint pt_blocker = NO_SLOT;

bool occluded(vec3 origin, vec3 direction, float max_distance, uint mask) {
	// Where nothing in the scene is cut away, the first touch is the answer.
	bool solid = PT_SOLID_SHADOWS != 0 || (frame.info.w & 32u) == 0u;
	payload.shadow_ray = true;
	pass_through(solid ? gl_RayFlagsTerminateOnFirstHitEXT | gl_RayFlagsOpaqueEXT : gl_RayFlagsTerminateOnFirstHitEXT, mask, origin, direction, max_distance);
	if (payload.found == 0u) return false;
	if (PT_STIRS != 0 && pt_at_first) {
		pt_blocker = instance_slot(uint(rayQueryGetIntersectionInstanceCustomIndexEXT(query, true)));
		if ((slots[pt_blocker].geometry.z & SLOT_STIRS) != 0u) pt_stirred = true;
	}
	return true;
}

// Roberts' R2 points, with a pixel-specific start and a separate odd stride
// for each pair of draws. Reordering just the low bits of the sample index
// leaves successive bounce directions correlated over long histories.
uint pt_sample = 0u;

float random(inout uint state) {
	uint pair = state >> 1u;
	uint h = (pt_seed ^ (pair * 0x9e3779b9u)) * 0x846ca68bu;
	h ^= h >> 15;
	// Chosen for even coverage within and across pairs at short histories.
	// An odd multiplier visits every 32-bit sample index before repeating.
	uint turn = pt_sample * (26793u ^ ((pair * 13002u) & 65535u));
	uint x = (state & 1u) == 0u ? h * 0x2c1b3c6du + turn * 3242174889u : h * 0x7feb352du + turn * 2447445414u;
	state++;
	return float(x >> 8) / 16777216.0;
}

// Rounded to what the images' half floats hold, up or down by chance. They
// round down themselves, which over a long history darkens the average.
vec3 half_floats(vec3 x) {
	// Below 2^-14 all half-floats share a fixed 2^-24 spacing.
	// Keep finite highlights within range before writing the history.
	x = clamp(x, vec3(-65504.0), vec3(65504.0));
	// A half has ten fraction bits. Keep the binary32 exponent of the
	// clamped magnitude, then subtract ten to get one half-float step.
	uvec3 exponent = floatBitsToUint(max(abs(x), vec3(1.0 / 16384.0))) & 0x7f800000u;
	vec3 unit = uintBitsToFloat(exponent - (10u << 23u));
	return floor(x / unit + float(hash(pt_seed + pt_sample * 0x9e3779b9u) >> 8) / 16777216.0) * unit;
}

void basis(vec3 n, out vec3 t, out vec3 b) {
	float s = n.z >= 0.0 ? 1.0 : -1.0;
	float a = -1.0 / (s + n.z);
	float c = n.x * n.y * a;
	t = vec3(1.0 + s * n.x * n.x * a, s * c, -s * n.x);
	b = vec3(c, s + n.y * n.y * a, -n.y);
}

// Godot's omni/spot attenuation (get_omni_attenuation): a smooth window to the
// reach over distance^decay; closer than the light's own size it gives no more.
float light_falloff(float d, float reach, float decay, float radius) {
	float x = d / max(reach, 1e-4);
	x *= x;
	x = clamp(1.0 - x * x, 0.0, 1.0);
	return x * x * pow(max(d, max(radius, 0.05)), -decay);
}

// Godot's spot cone: 1 - rim^angle_attenuation past cos(angle). `away` is the
// direction from the light to the lit point.
float spot_cone(vec4 spot, vec4 extra, vec3 away) {
	if (PT_SPOTS == 0 || spot.w < -1.5) return 1.0;
	float scos = max(dot(away, spot.xyz), spot.w);
	float rim = max(0.0001, (1.0 - scos) / max(1.0 - spot.w, 1e-4));
	return max(1.0 - pow(rim, extra.x), 0.0);
}

// One-sided rectangles with half-axes spot.xyz and extra.xyz. rect_record
// (-3.25) includes the radius in the grid reach. Raw -3 records have no padding.
bool is_rect(vec4 spot) { return PT_RECTS != 0 && spot.w < -2.5 && spot.w > -3.5; }

// Glowing surfaces (spot.w -4 rigid, -4.5 posed): place is their middle and radius, colour their mean
// radiance, spot.xyz their slot, triangles and area; extra.y is the record, past the
// lights' count, that holds their transform.
bool is_glow(vec4 spot) { return PT_GLOWS != 0 && spot.w < -3.5; }

float reach_window(float d, float reach) {
	float x = d / max(reach, 1e-4);
	x *= x;
	x = clamp(1.0 - x * x, 0.0, 1.0);
	return x * x;
}

// Light from the lamps, muzzle flashes, torches and glowing signs at a point: one light chosen
// in proportion to what it would give here, a shadow ray to a random point of
// it, weighted back to the whole sum. `level` is what they give unshadowed.
// The viewer's own lights (a flashlight held inside the body) ignore the
// viewer's own proxies and geometry. `roughness` 0 skips the highlight; highlights below SPHERE_ROUGHNESS come
// from reflection rays instead, and rect lights are seen by reflection rays as the surface they are.
// A mask of 0 casts no shadow ray. `sun` is what the sun would give here, where it is to be
// one of them (so that both share a shadow ray), else none.
vec3 lit_by_one(vec3 p, vec3 n, uint mask, inout uint state, inout float level, vec3 v, float roughness, float f0, inout vec3 specular, vec3 sun) {
	level = 0.0;
	specular = vec3(0.0);
	uint count = frame.counts.x;
	float sun_weight = dot(sun, vec3(0.3, 0.6, 0.1));
	if (count == 0u && sun_weight <= 0.0) return vec3(0.0);
	float total = sun_weight, chosen_weight = sun_weight;
	float chosen_falloff = 0.0;
#ifdef PT_SECONDARY_LAMP_HISTORY
	float secondary = 0.0;
#endif
	uint chosen = NO_LIGHT;
	float pick = random(state);
#if PT_LAMP_CELLS
	uint words = (count + 31u) / 32u, cell = 0u;
	bool few = count <= PT_FEW_LAMPS;
	if (!few) {
		uvec3 at = uvec3(clamp((p - lamp_low.xyz) * lamp_scale.xyz, vec3(0.0), vec3(lamp_size.xyz) - 1.0));
		cell = (at.x + lamp_size.x * (at.y + lamp_size.y * at.z)) * words;
	}
	for (uint w = 0u; w < words; w++)
	for (uint bits = few ? (1u << count) - 1u : lamp_cells[cell + w]; bits != 0u; bits &= bits - 1u) {
		uint i = w * 32u + uint(findLSB(bits));
#else
	for (uint i = 0u; i < count; i++) {
#endif
		// Out of reach: read no more of it than that takes.
		vec4 place = lights[i * 4u], colour = lights[i * 4u + 1u];
		vec3 to = place.xyz - p;
		float d = dot(to, to);
		if (d >= colour.w * colour.w) continue;
		d = sqrt(d);
		// Nor of one behind the surface.
		vec3 l = to / max(d, 1e-4);
		float facing = dot(n, l);
		float turned = facing + place.w / max(d, place.w);
		if (turned <= 0.0 && (PT_RECTS == 0 || d >= place.w)) continue;
		vec4 spot = lights[i * 4u + 2u], extra = lights[i * 4u + 3u];
		float bright, falloff = 0.0;
		if (is_glow(spot)) {
			if (spot.z <= 0.0) continue;
			// About what it gives from its middle, spread over all sides.
			bright = dot(colour.rgb, vec3(0.3, 0.6, 0.1)) * spot.z * 0.5 * reach_window(d, colour.w)
				/ (3.14159265 * (d * d + place.w * place.w * 0.25));
		} else if (is_rect(spot)) {
			// Project both half-axes onto the receiver normal. Even a centre
			// directly behind the plane can have a visible end.
			float extent = abs(dot(n, spot.xyz)) + abs(dot(n, extra.xyz));
			turned = (dot(n, to) + extent) / max(max(d, place.w), 1e-4);
			if (turned <= 0.0) continue;
			// All points face the same way. The cross product includes area.
			float projected = dot(cross(spot.xyz, extra.xyz), -l);
			if (projected <= 0.0) continue;
			facing = max(facing, 0.25 * turned);
			bright = dot(colour.rgb, vec3(0.3, 0.6, 0.1)) * 4.0 * projected * reach_window(d, colour.w)
				/ (3.14159265 * max(d * d, place.w * place.w * 0.25 + 0.04));
		} else {
			falloff = pt_hook_falloff(i, d);
			bright = dot(colour.rgb, vec3(0.3, 0.6, 0.1)) * falloff * spot_cone(spot, extra, -l);
		}
		float weight = bright * turned;
		if (weight <= 0.0) continue;
		float tracked = pt_hook_lamp_history(extra, bright * max(facing, 0.0));
#ifdef PT_SECONDARY_LAMP_HISTORY
		secondary += min(tracked, 0.0);
		tracked = max(tracked, 0.0);
#endif
		level += tracked;
		if (pt_at_first && (frame.info.w & 128u) != 0u &&
			(frame.recoloured[i >> 5u] & (1u << (i & 31u))) != 0u) pt_recoloured += tracked;
		total += weight;
		// One number picks among them all: what is left of it after each choice is as random.
		float share = weight / total;
		if (pick < share) { chosen = i; chosen_weight = weight; chosen_falloff = falloff; pick /= share; }
		else pick = (pick - share) / max(1.0 - share, 1e-6);
	}
#ifdef PT_SECONDARY_LAMP_HISTORY
	// Use the sign of the existing history channel for a second group.
	// Keep the primary signal where it matters, so steady background
	// lighting cannot dilute a colour change in a small moving light.
	if (secondary < 0.0 && level <= EFFECT_FLOOR * EFFECT_CHANGE) level = secondary;
#endif
	if (total <= 0.0 || chosen_weight <= 0.0) return vec3(0.0);
	bool by_sun = chosen == NO_LIGHT;
	uint record = by_sun ? 0u : chosen * 4u;
	vec4 place = lights[record], colour = lights[record + 1u];
	vec4 spot = lights[record + 2u], extra = lights[record + 3u];
	// Towards a point of it, what arrives from there, and the shadow ray's
	// length and mask. (One shadow ray for every kind of light, below: each
	// place a shader traces from costs time, taken or not.)
	vec3 direction, received, shadow_direction = vec3(0.0);
	float n_dot_l, open;
	uint shadow_mask = mask;
	bool shines = false;
	if (by_sun) {
		direction = frame.sun_direction.xyz;
		n_dot_l = 1.0;
		open = 200.0;
		shadow_mask = RAY_SUN;
		received = sun * total / chosen_weight;
	} else if (is_glow(spot)) {
		// Oversized dynamic meshes have no table. Draw uniformly and
		// compensate by the sampled triangle's current world area.
		bool by_area = extra.x > 0.0, posed = spot.w == -4.5;
		uint first = slots[uint(spot.x)].geometry.x;
		uint at = uint(extra.y) * 4u;
		uint count = uint(spot.y);
		float u = random(state) * spot.y;
		uint k = min(uint(u), count - 1u);
		if (by_area) {
			uvec2 halves = uvec2(lights[at + 3u].xy);
			uint base = halves.x | (halves.y << 16u);
			vec2 table = glows[base + k];
			if (!posed) {
				if (u - float(k) >= table.x) k = uint(table.y);
			} else {
				uint lo = uint(table.y) & 1023u, hi = uint(table.y) >> 10u;
				while (lo < hi) {
					uint mid = (lo + hi) >> 1u;
					if (glows[base + mid].x <= u) lo = mid + 1u;
					else hi = mid;
				}
				k = lo;
			}
		}
		float a = random(state), b = random(state);
		if (a + b > 1.0) { a = 1.0 - a; b = 1.0 - b; }
		uint c = first + k * 3u;
		vec3 pa = corner(c), ab = corner(c + 1u) - pa, ac = corner(c + 2u) - pa;
		float local_area = length(cross(ab, ac));
		vec4 row0 = lights[at], row1 = lights[at + 1u], row2 = lights[at + 2u];
		mat3 turned = transpose(mat3(row0.xyz, row1.xyz, row2.xyz));
		vec3 facing = cross(turned * ab, turned * ac);
		float world_area = length(facing);
		if (local_area <= 0.0 || world_area <= 0.0) return vec3(0.0);
		vec3 target = turned * (pa + ab * a + ac * b) + vec3(row0.w, row1.w, row2.w);
		vec3 to = target - p;
		float d = length(to);
		direction = to / max(d, 1e-4);
		n_dot_l = dot(n, direction);
		float out_cos = abs(dot(facing, direction)) / world_area;
		if (n_dot_l <= 0.0 || out_cos <= 1e-4) return vec3(0.0);
		open = max(d * 0.999 - 0.005, 0.005);
		Slot look = slots[uint(spot.x)];
		vec2 uv = vec2(0.0);
		bool cutout = (look.geometry.z & SLOT_ALPHA) != 0u;
		if (cutout || look.geometry.w != NO_TEXTURE) {
			uv = PT_WORLD_UV != 0 && (look.geometry.z & SLOT_WORLD_UV) != 0u
				? world_uv(look, target, facing / world_area)
				: surface_uv(uint(spot.x), k, vec2(a, b));
			// The area distribution covers the entire triangle. A sample in
			// a hole contributes zero, without drawing a replacement.
			if (cutout && surface_albedo(look, uv, 0.0).a < look.tint.a) return vec3(0.0);
		}
		vec3 radiance = surface_emission(look, uv, 0.0);
		// Divide the sampled triangle's world area by its selection probability.
		float area = by_area ? extra.x * world_area / local_area : 0.5 * world_area * spot.y;
		// The grid covers the whole emitter. Measure reach from the sampled point.
		received = radiance * area * out_cos * reach_window(d, colour.w - place.w) / (3.14159265 * max(d * d, 0.01));
	} else if (is_rect(spot)) {
		vec3 target = place.xyz + spot.xyz * (random(state) * 2.0 - 1.0) + extra.xyz * (random(state) * 2.0 - 1.0);
		vec3 to = target - p;
		float d = length(to);
		direction = to / max(d, 1e-4);
		n_dot_l = dot(n, direction);
		float projected = dot(cross(spot.xyz, extra.xyz), -direction);
		if (n_dot_l <= 0.0 || projected <= 0.0) return vec3(0.0);
		open = max(d - 0.08, 0.01);
		float reach = spot.w == -3.25 ? colour.w - place.w : colour.w;
		received = colour.rgb * 4.0 * projected * reach_window(d, reach) / (3.14159265 * max(d * d, 0.04));
	} else {
		vec3 jitter = vec3(random(state), random(state), random(state)) * 2.0 - 1.0;
		vec3 centre = place.xyz - p;
		vec3 offset = jitter * LAMP_JITTER(place.w);
		vec3 to = centre + offset;
		float distance_to_sample = length(to);
		shadow_direction = to / max(distance_to_sample, 1e-4);
		// Stop at the near side of the fixture's clearance sphere. Subtracting
		// its radius from the sampled distance skips walls in front of it.
		// Project the small offset to keep precision for distant lamps.
		if (extra.z < 0.0) shadow_mask &= ~(RAY_OWN_PROXY | RAY_OWN_GEOMETRY);
		float clearance = max(place.w, abs(extra.z));
		float along = dot(offset, shadow_direction);
		vec3 across = offset - along * shadow_direction;
		float chord2 = clearance * clearance - dot(across, across);
		float trim = chord2 >= 0.0 ? max(along + sqrt(max(chord2, 0.0)), 0.0) : 0.0;
		open = max(distance_to_sample - trim, 0.01);
		// Match selection and history at the range boundary. Omni highlights
		// still sample the extent, while a narrow spot keeps its axis.
		float d = length(centre);
		direction = PT_SPOTS != 0 && spot.w >= -1.5 ? centre / max(d, 1e-4) : shadow_direction;
		n_dot_l = dot(n, direction);
		if (n_dot_l <= 0.0) return vec3(0.0);
		// Selection and shading use the same distance. Preserve a second
		// call by default for game hooks that update or read shared state.
		float attenuation = PT_REUSE_FALLOFF != 0 ? chosen_falloff : pt_hook_falloff(chosen, d);
		received = colour.rgb * attenuation * spot_cone(spot, extra, -direction);
		shines = true;
	}
	if (shadow_mask != 0u && occluded(p, shines ? shadow_direction : direction, open, shadow_mask)) return vec3(0.0);
	if (by_sun) return received;
	received = pt_hook_lamps(received * total / chosen_weight, total - sun_weight);
	// The viewer's own omni lights light the hero but draw no highlight.
	bool own_fill = extra.z < 0.0 && spot.w < -1.5;
	// Mirrors (below SPHERE_ROUGHNESS) show the light's sphere through reflection rays and keep a softer
	// highlight here, so a mirror and the rough surface around it agree.
	if (shines && roughness > 0.0 && !own_fill) specular = received * specular_ggx(n, v, direction, max(roughness, SPHERE_ROUGHNESS), f0) * max(extra.w, 0.0);
	return received * pt_hook_cosine(n_dot_l);
}

vec3 point_light(vec3 p, vec3 n, uint mask, inout uint state, inout float level, vec3 v, float roughness, float f0, inout vec3 specular) {
	return lit_by_one(p, n, mask, state, level, v, roughness, f0, specular, vec3(0.0));
}

// Omni lights crossed by a reflection ray before t_max, as soft glowing spheres (their raster halo
// in the mirror). Radiance keeps the light's power: about intensity / r^2, peaked at the centre.
vec3 light_spheres(vec3 o, vec3 d, float t_max) {
	vec3 sum = vec3(0.0);
	if (frame.sky_horizon.w <= 0.0) return sum;
	uint count = frame.counts.x;
	for (uint i = 0u; i < count; i++) {
		vec4 spot = lights[i * 4u + 2u], extra = lights[i * 4u + 3u];
		// spot lights face the ground; negative light_specular marks lights whose fixture is geometry
		if (spot.w > -1.5 || spot.w < -2.5 || extra.w <= 0.0 || extra.z < 0.0) continue;
		vec4 place = lights[i * 4u], colour = lights[i * 4u + 1u];
		float r = clamp(place.w * 0.5, 0.05, 0.16) * frame.sky_horizon.w;
		vec3 oc = place.xyz - o;
		float tc = dot(oc, d);
		if (tc <= 0.0 || tc > t_max) continue;
		// Avoid subtracting two nearly equal squared distances for distant lamps.
		vec3 offset = oc - tc * d;
		float d2 = dot(offset, offset);
		if (d2 >= r * r) continue;
		float edge = 1.0 - d2 / (r * r);
		sum += colour.rgb * (extra.w * 3.0 * edge * edge / (r * r));
	}
	return sum;
}

// A hit's normal, bent by its normal map where it has one.
// A texel as its file holds it: the layers decode sRGB.
vec3 undecoded(vec3 c) {
	return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, greaterThan(c, vec3(0.0031308)));
}

vec3 mapped_normal(inout Payload hit, Slot look) {
	if (PT_FINISH_MAPS == 0 || look.more.y == NO_TEXTURE) return hit.normal;
	vec3 ab = hit.ab, ac = hit.ac;
	uint first = look.geometry.x + hit.primitive * 3u;
	vec2 ua = corner_uvs[first], ub = corner_uvs[first + 1u] - ua, uc = corner_uvs[first + 2u] - ua;
	float turn = ub.x * uc.y - uc.x * ub.y;
	if (abs(turn) < 1e-9) return hit.normal;
	vec3 t = normalize((ab * uc.y - ac * ub.y) / turn);
	vec3 bt = normalize((ac * ub.x - ab * uc.x) / turn);
	// The layers decode sRGB and a normal map is not: encode it back. Godot's have green up, against V.
	uint layer = look.more.y & 65535u;
	float strength = 1.0 + float(int(look.more.y) >> 16) / 1024.0;
	vec3 m = undecoded(sample_layer(layer, hit.uv, 1.0, look.geometry.z).rgb) * 2.0 - 1.0;
	// Compressed normal maps hold no blue.
	m.z = sqrt(max(1.0 - dot(m.xy, m.xy), 0.0));
	vec3 mapped = normalize(mix(hit.normal, hit.normal * m.z + t * m.x - bt * m.y, strength));
	return dot(mapped, mapped) > 0.5 ? mapped : hit.normal;
}

// Project a displacement from the previous eye. The first three columns
// still include rotation and projection, without the large world offset.
vec4 previous_clip(vec3 relative) {
	return frame.previous_view_projection * vec4(relative, 0.0) + frame.previous_projection_origin;
}

// Match the previous guide's distance convention. With an orthographic
// projection w is constant and reversed depth falls linearly from 1 at
// the near plane. Its world-space gradient has length 1 / (far - near).
float previous_distance(vec3 relative, vec4 clip) {
	mat4 vp = frame.previous_view_projection;
	if (all(equal(vec3(vp[0].w, vp[1].w, vp[2].w), vec3(0.0)))) {
		vec3 gradient = vec3(vp[0].z, vp[1].z, vp[2].z);
		return (1.0 - clip.z) / length(gradient);
	}
	return length(relative);
}

// All 24 bits of the custom instance index, reserving zero for fallback.
uint pt_surface_mark(uint slot, uint value) { return (slot | (value << 16u)) + 1u; }

// The light a place received in the last frame, where that showed it: of every
// kind and many frames gathered, for no rays at all.
bool kept_light(vec3 p, vec3 n, uint slot, uint value, out vec3 light) {
	light = vec3(0.0);
	if (PT_KEPT_LIGHT == 0 || (frame.info.w & 1u) != 0u) return false;
	// (metals show little of the light they receive, so little of it is there)
	if (((slots[slot].geometry.z >> 21u) & 7u) != 0u) return false;
	vec3 relative = p - frame.previous_camera_position.xyz;
	vec4 clip = previous_clip(relative);
	if (clip.w <= 0.0 || any(greaterThanEqual(abs(clip.xy), vec2(clip.w)))) return false;
	// A point just inside the right or bottom edge can round up to size.
	ivec2 q = min(ivec2((clip.xy / clip.w * 0.5 + 0.5) * vec2(frame.info.yz)), ivec2(frame.info.yz) - 1) / pt_scale();
#if PT_SEPARATE_SURFACES
	if (imageLoad(previous_mark, q).r != pt_surface_mark(slot, value)) return false;
#endif
	vec4 guide = imageLoad(previous_guide, q);
	float expected = previous_distance(relative, clip);
	if (guide.w == 0.0 || abs(guide.w - expected) > 0.01 * expected + 0.03 || dot(guide.xyz, n) < 0.8) return false;
	light = imageLoad(previous_light, q).rgb;
	return dot(light, vec3(1.0)) > 1e-4;   // (none: glass, which may lie just before it)
}

// The light leaving a hit towards the ray that found it: its emission, and its
// albedo times the sun, one lamp and the sky's flat light (open: the share of it that gets there).
vec3 hit_light(inout Payload hit, vec3 o, vec3 d, float open, bool mirrored, inout uint state, out vec3 bounce_albedo) {
	Slot look = slots[instance_slot(hit.instance)];
	PtHit h;
	h.slot = instance_slot(hit.instance);
	h.instance_byte = instance_byte(hit.instance);
	h.position = o + d * hit.distance;
	h.normal = mapped_normal(hit, look);
	h.direction = d;
	h.uv = hit.uv;
	h.distance = hit.distance;
	h.mirrored = mirrored;
	h.albedo = bounce_colour(look, hit.uv, 1.0);
	// A diffuse bounce already samples these emitters as lamps.
	h.emission = mirrored || (look.geometry.z & SLOT_LIGHT_EMITTER) == 0u ? surface_emission(look, hit.uv, 0.0) : vec3(0.0);
	pt_hook_hit(h);
	bounce_albedo = vec3(0.0);
	if (PT_STOP_BLACK != 0 && all(equal(h.albedo, vec3(0.0)))) return h.emission;
	vec3 q = h.position + hit.normal * 0.03;
#if PT_KEPT_LIGHT
	vec3 kept;
	if (kept_light(h.position, h.normal, h.slot, h.instance_byte, kept)) return h.emission + h.albedo * kept;
#endif
	// Kept lighting already includes indirect light. Only a fresh hit
	// needs the extra diffuse ray behind glass, with the game's albedo.
	bounce_albedo = h.albedo;
	vec3 incoming = frame.ambient.rgb * frame.tuning.x * open;
	float nl = dot(h.normal, frame.sun_direction.xyz);
	float level;
	vec3 unused_specular;
	vec3 sampled = lit_by_one(q, h.normal, RAY_ALL, state, level, -d, 0.0, 0.04, unused_specular, nl > 0.0 && frame.sun_color.w > 0.5 ? pt_hook_sun(nl, h.slot) : vec3(0.0));
#ifdef PT_REFLECTED_DIFFUSE_LIMIT
	// A trim surface close to a large emitter can return rare, very
	// bright one-light samples. Bound that estimate before accumulation,
	// leaving the reflected sky, visible emission and glass transmission alone.
	if (mirrored) {
		vec3 diffuse = h.albedo * sampled;
		float peak = max(diffuse.r, max(diffuse.g, diffuse.b));
		sampled *= min(1.0, PT_REFLECTED_DIFFUSE_LIMIT / max(peak, 1e-6));
	}
#endif
	incoming += sampled;
	return h.emission + h.albedo * incoming;
}

// Where a sharp ray is on its way (follow()).
const int MIRRORED = 0;       // off a surface
const int INSIDE = 1;         // within glass
const int BEHIND = 2;         // out of it on the other side
const int LIT_BY = 3;         // what lights the surface it found there

// What a sharp ray from o along d brings back: lamps it passes, then the light
// of the surface it hits, or the sky. For a visible surface of glass or water
// (slot; p and n its place and its normal towards the viewer, d the view ray)
// it is both what that mirrors and what is behind it, bent and coloured; the
// slot's tint is the share of light left after a metre of it or, for a pane,
// after passing it. What stands behind has to look as it does beside the
// glass, so one more ray finds what lights it.
// One loop, so that all of it shares the same few trace calls: code that can
// trace costs time even where it never runs. Proxies are left out: ellipsoids
// would read as blobs in a mirror.
vec3 follow(vec3 o, vec3 d, uint slot, vec3 p, vec3 n, float roughness, float f0, bool spheres, inout uint state) {
	if (!pt_has_glass) {
		// With no glass, only a single mirror ray can be needed.
		Payload hit = closest(o, d, 60.0, RAY_SHADELESS | RAY_MATCH | RAY_GLOW, gl_RayFlagsNoneEXT, false);
		pt_reflect_distance = hit.found != 0u ? hit.distance : 60.0;
		vec3 sum = spheres ? light_spheres(o, d, pt_reflect_distance) : vec3(0.0);
		vec3 unused;
		return sum + (hit.found != 0u ? hit_light(hit, o, d, 0.6, true, state, unused) : pt_hook_sky(d, true));
	}
	vec3 sum = vec3(0.0), weight = vec3(1.0);
	int stage = MIRRORED;
	bool mirror_next = false;
	vec3 mirror_d = d, mirror_weight = vec3(0.0), tint = vec3(1.0);
	float index = 1.0;
	if (slot != NO_SLOT) {
		Slot look = slots[slot];
		if (roughness > 0.05) {
			vec3 t, b;
			basis(n, t, b);
			vec3 v = -d;
			vec3 hn = ggx_vndf(vec3(dot(v, t), dot(v, b), max(dot(v, n), 1e-4)), roughness * roughness, random(state), random(state));
			n = normalize(t * hn.x + b * hn.y + n * hn.z);
		}
		index = max(look.tint.a, 1.0);
		tint = max(look.tint.rgb, vec3(1e-4));
		float share = fresnel(vec3(f0), dot(-d, n)).r;
		mirror_next = true;
		mirror_d = reflect(d, n);
		mirror_weight = vec3(share);
		weight = vec3(1.0 - share);
		o = p - n * 0.005;
		if ((look.geometry.z & SLOT_THIN) != 0u) {
			stage = BEHIND;
			weight *= look.tint.rgb;
		} else {
			stage = INSIDE;
			d = refract(d, n, 1.0 / index);
		}
	}
	for (int i = 0; i < 8; i++) {
		uint mask = RAY_SHADELESS | (stage == INSIDE ? RAY_MATCH | RAY_GLASS : (stage == LIT_BY ? RAY_ALL : RAY_MATCH | RAY_GLOW));
		Payload hit = closest(o, d, stage == LIT_BY ? BOUNCE_REACH : 60.0, mask, gl_RayFlagsNoneEXT, false);
		bool found = hit.found != 0u;
		if (i == 0) pt_reflect_distance = found ? hit.distance : 60.0;
		if (stage == INSIDE && found) {
			weight *= pow(tint, vec3(hit.distance));
			if ((slots[instance_slot(hit.instance)].geometry.z & SLOT_GLASS) != 0u) {
				vec3 q = o + d * hit.distance;
				vec3 leaving = refract(d, hit.normal, index);
				if (dot(leaving, leaving) > 0.0) {
					stage = BEHIND;
					d = leaving;
					o = q - hit.normal * 0.005;
				} else {
					d = reflect(d, hit.normal);
					o = q + hit.normal * 0.005;
				}
				continue;
			}
			stage = BEHIND;
		}
		if (spheres && (stage == MIRRORED || stage == BEHIND)) sum += weight * light_spheres(o, d, found ? hit.distance : 60.0);
		if (found) {
			vec3 q = o + d * hit.distance + hit.normal * 0.03, hit_normal = hit.normal;
			vec3 albedo;
			vec3 light = hit_light(hit, o, d, stage == BEHIND ? 0.0 : (stage == LIT_BY ? frame.ambient.w : 0.6), stage != LIT_BY, state, albedo);
			if (stage == LIT_BY) {
				float peak = dot(light, vec3(0.3, 0.6, 0.1));
				if (peak > INDIRECT_CLAMP) light *= INDIRECT_CLAMP / peak;
			}
			sum += weight * light;
			if (stage == BEHIND && any(notEqual(albedo, vec3(0.0)))) {
				stage = LIT_BY;
				weight *= albedo;
				vec3 t, b;
				basis(hit_normal, t, b);
				float r = sqrt(random(state)), phi = 6.2831853 * random(state);
				d = normalize(t * r * cos(phi) + b * r * sin(phi) + hit_normal * sqrt(max(0.0, 1.0 - r * r)));
				o = q;
				continue;
			}
		} else sum += weight * pt_hook_sky(d, stage != LIT_BY);
		if (!mirror_next) break;
		mirror_next = false;
		stage = MIRRORED;
		weight = mirror_weight;
		o = p + n * 0.005;
		d = mirror_d;
	}
	return sum;
}

vec3 decode_normal(vec4 encoded) {
	return normalize(encoded.xyz * 2.0 - 1.0);
}

void untraced(ivec2 pixel, ivec2 cell, bool lit, float distance_to_eye) {
	if (pt_scale() > 1) imageStore(surface_out, pixel, vec4(distance_to_eye, 0.0, 0.0, 0.0));
	imageStore(primary_out, pixel, vec4(0.0));
	PT_MATERIAL(pixel, vec4(0.0));
	if (!lit) return;
	if (PT_SPECULAR_HISTORY != 0) imageStore(spec_out, cell, vec4(0.0));
	imageStore(light_out, cell, vec4(0.0));
	// At full resolution the guide also carries the distance for raster fog.
	imageStore(guide_out, cell, vec4(distance_to_eye, 0.0, 0.0, 0.0));
	imageStore(sun_out, cell, vec4(0.0));
#if PT_SEPARATE_SURFACES
	imageStore(mark_out, cell, uvec4(0u));
#endif
}

"""

const DEFAULT_HOOKS := """
// Whether a ray passes through this hit, whatever its coverage (a wall the
// raster cuts open, say). payload.uv and payload.shadow_ray tell more.
#ifndef PT_HOOK_OPEN
bool pt_hook_open(Slot look, vec3 p) { return false; }
#endif
// Changes the visible surface before it is lit (wet ground, snow). Traced
// surfaces only.
#ifndef PT_HOOK_SURFACE
void pt_hook_surface(inout PtSurface s) {}
#endif
// Lights the surface in the tracer's place: true when it did (painted
// scenery, say).
#ifndef PT_HOOK_SHADE
bool pt_hook_shade(PtSurface s, vec3 origin, uint mask, inout uint state, out vec3 light) { return false; }
#endif
// Changes what a bounce or a reflection landed on.
// A shine of the game's own, which pt_hook_lighting gets as light.mirrored:
// rays cost least here, before the rest of the light is gathered.
#ifndef PT_HOOK_MIRROR
vec3 pt_hook_mirror(PtSurface s, vec3 origin, uint mask, inout uint state) { return vec3(0.0); }
#endif
#ifndef PT_HOOK_HIT
void pt_hook_hit(inout PtHit h) {}
#endif
// What a ray that escapes sees. mirrored: a reflection's, so sharp.
#ifndef PT_HOOK_SKY
vec3 pt_hook_sky(vec3 direction, bool mirrored) { return mirrored ? sky_radiance(direction) : sky(direction); }
#endif
// How light falls off with its angle to a surface (toon shading, say).
#ifndef PT_HOOK_COSINE
float pt_hook_cosine(float n_dot_l) { return max(n_dot_l, 0.0); }
#endif
// The sun on an unshadowed surface. slot: NO_SLOT for a fallback pixel.
#ifndef PT_HOOK_SUN
vec3 pt_hook_sun(float n_dot_l, uint slot) { return sunlight(n_dot_l); }
#endif
// A lamp's brightness at a distance; its record is lights[light * 4 + 0..3].
#ifndef PT_HOOK_FALLOFF
float pt_hook_falloff(uint light, float d) { return light_falloff(d, lights[light * 4u + 1u].w, lights[light * 4u + 3u].y, lights[light * 4u].w); }
#endif
// The unshadowed signal used to shorten history, before choosing a lamp.
#ifndef PT_HOOK_LAMP_HISTORY
float pt_hook_lamp_history(vec4 extra, float level) { return level; }
#endif
// Grades the light of the lamps at a point; level: about their sum, unshadowed.
#ifndef PT_HOOK_LAMPS
vec3 pt_hook_lamps(vec3 received, float level) { return received; }
#endif
// Grades the light of one bounce path (pt_first_bounce: how far it got at first).
#ifndef PT_HOOK_INDIRECT
vec3 pt_hook_indirect(vec3 light) { return light; }
#endif
// The diffuse light the surface receives, before the history.
#ifndef PT_HOOK_LIGHTING
vec3 pt_hook_lighting(PtSurface s, PtLight light) { return light.sun + light.lamps + light.indirect; }
#endif
// Light added on top of the surface, whatever its albedo (rim light, stepped highlights).
#ifndef PT_HOOK_SHINE
vec3 pt_hook_shine(PtSurface s, vec3 origin, uint mask, inout uint state) { return vec3(0.0); }
#endif
// Light scattered towards the camera on the way to the surface.
#ifndef PT_HOOK_HAZE
vec3 pt_hook_haze(vec3 eye, vec3 direction, float distance, inout uint state) { return vec3(0.0); }
#endif
// How many frames of light a pixel may keep, of those it has (0 starts again).
#ifndef PT_HOOK_HISTORY
float pt_hook_history(PtSurface s, float history) { return history; }
#endif

// What a denoiser that wants guides is told of a surface (setup "guides"): its roughness,
// metal, f0 and how far its reflection ray went, as the tracer has them. A game whose
// hooks shade otherwise tells its own.
#ifndef PT_HOOK_GUIDES
vec4 pt_hook_guides(PtSurface s, vec4 material) { return material; }
#endif
"""

## Per pixel: matches the raster surface to the traced scene (or, for pixels
## the scene does not hold, uses the raster's own position and normal), lights
## it and accumulates the result over frames.
const TRACE := """
// Whether anything is ever seen on top of the diffuse light.
#if PT_MATTE != 0 && !defined(PT_HOOK_SHINE) && !defined(PT_HOOK_HAZE)
#define SHINES 0
#else
#define SHINES 1
#endif
#if SHINES && !PT_SPECULAR_HISTORY
#error Disabling specular history requires matte shading without shine or haze hooks
#endif
void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = ivec2(frame.info.yz);
	if (any(greaterThanEqual(pixel, size))) return;   // (a compute shader's groups stick out over the edges)
	int scale = pt_scale();
#ifndef PT_GROUP_CELLS
#define PT_GROUP_CELLS 1
#endif
#if PT_GROUP_CELLS
	// Within each tile of 8x8 cells, give a whole 8x8 group the same
	// position in each cell. Only one group has to run the lighting path.
	// Leave incomplete tiles alone on each axis.
	if (scale > 1) {
		int span = 8 * scale;
		ivec2 base = pixel / span * span;
		ivec2 local = pixel - base;
		ivec2 grouped = base + (local % 8) * scale + local / 8;
		pixel = mix(pixel, grouped, lessThanEqual(base + span, size));
	}
#endif
	pt_pixel = pixel;
	ivec2 cell = pixel / scale;
	ivec2 first = cell * scale;
#if PT_STABLE_CELLS
	// A rotating guide can alternate between unrelated surfaces at a
	// silhouette, repeatedly invalidating the history of the entire cell.
	// Keep the primary ray fixed. Secondary rays still vary each frame.
	ivec2 offset = min(size - first, ivec2(scale)) / 2;
#else
	// The cell's pixel lit this frame: steps of 3, 5 or 7 visit all 4, 9 or 16.
	int turn = int(frame.info.x * uint(scale * 2 - 1) % uint(scale * scale));
	ivec2 offset = ivec2(turn % scale, turn / scale);
	// Clamping would repeatedly light the final row or column. Five is
	// coprime to every partial cell area at scales 2, 3 and 4.
	if (any(greaterThan(first + scale, size))) {
		ivec2 extent = min(size - first, ivec2(scale));
		turn = int(frame.info.x * 5u % uint(extent.x * extent.y));
		offset = ivec2(turn % extent.x, turn / extent.x);
	}
#endif
	bool lit = scale == 1 || pixel == first + offset;
	vec2 uv = (vec2(pixel) + 0.5) / vec2(size);
	float depth = texelFetch(depth_buffer, pixel, 0).r;
	if (depth <= 0.0) {
		untraced(pixel, cell, lit, 0.0);
		return;
	}
	vec4 view = frame.inv_projection * vec4(uv * 2.0 - 1.0, depth, 1.0);
	view.xyz /= view.w;
	// Form the ray before adding the camera translation. Subtracting
	// two large world positions can collapse neighbouring pixel rays.
	vec3 delta = mat3(frame.camera) * view.xyz;
	vec3 eye = frame.camera_position.xyz;
	vec3 world = eye + delta;
	vec4 raster_normal = texelFetch(normal_roughness, pixel, 0);
	vec3 normal = normalize(mat3(frame.camera) * decode_normal(raster_normal));
	// Materials under the raster contract write roughness 0: stored as 0 (static)
	// or 1 (dynamic). Those pixels' raster colour is their albedo and emission.
	bool tagged = min(raster_normal.a, 1.0 - raster_normal.a) < 0.06;
	// Vulkan leaves undefined what a ray with an infinite or missing part does,
	// and some cards hang: whatever the raster left here, rays begin sound.
	if (!(dot(normal, normal) > 0.5)) normal = vec3(0.0, 1.0, 0.0);
	if (!(dot(world, world) < 1e12)) {
		untraced(pixel, cell, lit, 0.0);
		return;
	}
	float distance_to_eye;
	vec3 view_direction;
	if (frame.inv_projection[2][3] == 0.0) {
		// Parallel rays, including on the near plane where distance is zero.
		vec4 near = frame.inv_projection * vec4(uv * 2.0 - 1.0, 1.0, 1.0);
		eye = (frame.camera * vec4(near.xyz / near.w, 1.0)).xyz;
		distance_to_eye = max(near.z / near.w - view.z, 0.0);
		view_direction = -frame.camera[2].xyz;
	} else {
		distance_to_eye = length(delta);
		view_direction = delta / max(distance_to_eye, 1e-4);
	}
	// Rasterization chose the visible surface. Find it in the traced scene
	// around that depth (a wider second look catches small mismatches).
	uint primary_mask = ((frame.info.w & 8u) != 0u ? RAY_ALL : RAY_MATCH) | RAY_GLASS | RAY_SHADELESS;
	float tolerance = MATCH_NEAR(distance_to_eye);
	float window = max(distance_to_eye - tolerance, 0.0);
	bool wide = false, cut = false, settle = false;
	payload.shadow_ray = false;
	// (one loop and no copy of a hit: what is kept while a ray is on its way costs time)
	for (int i = 0; i < 20; i++) {
		shoot(gl_RayFlagsCullBackFacingTrianglesEXT, primary_mask, eye, window, view_direction, distance_to_eye + tolerance);
		if (payload.found != 0u) {
			resolve_coverage(payload, eye, view_direction);
			if (settle) break;
			Slot seen = slots[instance_slot(payload.instance)];
			if (((seen.geometry.z & SLOT_ALPHA) == 0u || surface_albedo(seen, payload.uv, 0.0).a >= seen.tint.a)
				&& (PT_MATCH_OPEN == 0 || !pt_hook_open(seen, eye + view_direction * payload.distance))) break;
			cut = true;
			window = payload.distance + 0.0001;
			if (i % 10 != 8 && window < distance_to_eye + tolerance) continue;
		}
		if (cut && !settle) {
			// All cut away at this texel's detail: the raster's filtered
			// coverage kept it, so the first candidate stands.
			settle = true;
		} else {
			if (wide) break;
			wide = true;
			tolerance = MATCH_FAR(distance_to_eye);
		}
		window = max(distance_to_eye - tolerance, 0.0);
	}
	if (payload.found != 0u) resolve_hit(payload, view_direction);
	Payload primary = payload;
	bool fallback = primary.found == 0u;
	if ((frame.info.w & 4u) != 0u) {
		// Match debug: green traced match, orange raster-normal fallback, red untraced.
		vec3 code = !fallback ? vec3(0.1, 0.9, 0.2) : (tagged ? vec3(1.0, 0.55, 0.05) : vec3(0.9, 0.05, 0.05));
		if (PT_REQUIRE_TAG != 0 && !tagged) code = vec3(0.9, 0.05, 0.05);
		else if (!fallback && (slots[instance_slot(primary.instance)].geometry.z & SLOT_PROXY) != 0u) code = vec3(0.2, 0.4, 1.0);
		imageStore(primary_out, pixel, vec4(code, 1.0));
		imageStore(surface_out, pixel, vec4(normal, distance_to_eye));
		PT_MATERIAL(pixel, vec4(0.0));
		if (lit) {
			imageStore(light_out, cell, vec4(0.0));
			if (scale > 1) imageStore(guide_out, cell, vec4(0.0));
			imageStore(sun_out, cell, vec4(0.0));
			if (PT_SPECULAR_HISTORY != 0) imageStore(spec_out, cell, vec4(0.0));
		}
		return;
	}
	if ((fallback || PT_REQUIRE_TAG != 0) && !tagged) {
		untraced(pixel, cell, lit, distance_to_eye);
		return;
	}
	pt_seed = hash(uint(cell.x) * 1973u + uint(cell.y) * 9277u);
	pt_sample = frame.info.x;
	uint state = 0u;
	PtSurface surface;
	surface.fallback = fallback;
	surface.eye = eye;
	surface.view = -view_direction;
	surface.slot = NO_SLOT;
	surface.instance_byte = 0u;
	surface.uv = vec2(0.0);
	surface.emission = vec3(0.0);
	surface.tag = 0.0;
	surface.roughness = 0.85;
	surface.f0 = 0.04;
	surface.metal = 0.0;
	surface.sheen_roughness = 0.85;
	surface.sheen_f0 = 0.04;
	surface.streak = 0.0;
	surface.streak_axis = vec3(0.0);
	surface.user = vec4(0.0);
	surface.through = 0.0;
	vec3 origin;
	uint mask;
	if (fallback) {
		// A surface the traced scene does not hold (a skinned character, drawn
		// with its proxies hidden from it): lit from the raster's own position
		// and normal, its rays ignoring every proxy so it does not shadow itself.
		if (dot(normal, view_direction) > 0.0) normal = -normal;
		surface.geometric_normal = normal;
		surface.normal = normal;
		surface.position = world;
		surface.distance = distance_to_eye;
		origin = world + normal * (RAY_OFFSET(distance_to_eye) + frame.tuning.y);
		mask = RAY_MATCH;
	} else {
		surface.slot = instance_slot(primary.instance);
		Slot look = slots[surface.slot];
		surface.instance_byte = instance_byte(primary.instance);
		surface.uv = primary.uv;
		surface.emission = surface_emission(look, primary.uv, 0.0);
		surface.tag = (look.geometry.z & SLOT_GLASS) != 0u ? 2.0 : 1.0;
		surface.roughness = float(look.geometry.z >> 24u) / 255.0;
		surface.f0 = float((look.geometry.z >> 12u) & 255u) / 255.0;
#ifdef PT_PERCEPTUAL_F0
		surface.f0 *= surface.f0;
#endif
		surface.metal = float((look.geometry.z >> 21u) & 7u) / 7.0;
		if (PT_FINISH_MAPS != 0 && look.more.x != NO_TEXTURE) {
			// The layers decode sRGB and these are no colours: encode them back.
			vec2 finish = undecoded(sample_layer(look.more.x, primary.uv, 0.0, look.geometry.z).rgb).gb;
			surface.roughness = clamp(surface.roughness * finish.x, 0.02, 1.0);
			surface.metal *= finish.y;
		}
		surface.sheen_roughness = surface.roughness;
		// A bare metal's highlights are as strong as its mirror (its colour comes after).
		surface.sheen_f0 = mix(surface.f0, 1.0, surface.metal * (1.0 - METAL_DIFFUSE));
		surface.geometric_normal = primary.normal;
		// Extreme scales amplify raster tangent errors and can move a query
		// hit behind its triangle. Anchor the first rays to the visible depth.
		mat3 axes = mat3(rayQueryGetIntersectionObjectToWorldEXT(query, true));
		vec3 lengths2 = vec3(dot(axes[0], axes[0]), dot(axes[1], axes[1]), dot(axes[2], axes[2]));
		if (min(min(lengths2.x, lengths2.y), lengths2.z) * (512.0 * 512.0) < max(max(lengths2.x, lengths2.y), lengths2.z)) {
			primary.distance = distance_to_eye;
			if (PT_FINISH_MAPS != 0 && look.more.y != NO_TEXTURE) normal = mapped_normal(primary, look);
		}
		// A smoothed vertex normal can face away from the camera near a
		// silhouette: mirror it to the side the surface faces.
		float facing = dot(normal, primary.normal);
		if (facing < 0.0) normal = normalize(normal - 2.0 * facing * primary.normal);
		surface.normal = normal;
		surface.distance = primary.distance;
		surface.position = eye + view_direction * primary.distance;
		origin = eye + view_direction * primary.distance + primary.normal * (RAY_OFFSET(distance_to_eye));
		mask = RAY_ALL;
		pt_hook_surface(surface);
		normal = surface.normal;
	}
	imageStore(primary_out, pixel, vec4(surface.emission, surface.tag));
	// At reduced resolution, the other pixels in this cell can belong
	// to different objects. Keep their marks for the reconstruction.
#if PT_SEPARATE_SURFACES
	uint own_mark = fallback ? 0u : pt_surface_mark(surface.slot, surface.instance_byte);
	if (scale > 1) imageStore(pixel_mark_out, pixel, uvec4(own_mark));
#endif
	if (scale > 1) imageStore(surface_out, pixel, vec4(normal, distance_to_eye));
	if (PT_GUIDES != 0 && !lit) PT_MATERIAL(pixel, pt_hook_guides(surface, vec4(PT_MATTE != 0 ? 1.0 : surface.roughness, surface.metal, surface.f0, 0.0)));
	if (!lit) return;
	float roughness = PT_MATTE != 0 ? 0.0 : surface.roughness;
	float f0 = surface.f0;
	float metal = surface.metal;
	float sheen_roughness = PT_MATTE != 0 ? 0.0 : surface.sheen_roughness;
	float sheen_f0 = surface.sheen_f0;

	PtLight gathered = PtLight(vec3(0.0), vec3(0.0), vec3(0.0), vec3(0.0));
	vec3 lighting = vec3(0.0);
	vec3 specular = vec3(0.0);
	vec3 reflected = vec3(0.0);
	vec3 v = -view_direction;
	// The raster colour is albedo (+ emission): metals tint their reflections with it.
	vec3 albedo_seen = PT_MATTE != 0 ? vec3(1.0) : max(imageLoad(raster_color, pixel).rgb - surface.emission, vec3(0.0));
	bool seen_through = PT_MATTE == 0 && pt_has_glass && !fallback && (slots[surface.slot].geometry.z & SLOT_GLASS) != 0u;
	bool reflects = PT_MATTE == 0 && REFLECT_ROUGHNESS > 0.0 && !fallback && !seen_through && roughness < REFLECT_ROUGHNESS && frame.sky_top.w > 0.0;
	vec3 tf, bf;
	basis(normal, tf, bf);
	vec3 v_tangent = vec3(dot(v, tf), dot(v, bf), max(dot(v, normal), 1e-4));
	// Streaked reflections: an anisotropic lobe, long along streak_axis and thin across it.
	float streak = reflects ? surface.streak : 0.0;
	if (reflects && dot(surface.streak_axis, surface.streak_axis) > 0.5) {
		tf = surface.streak_axis;
		bf = cross(normal, tf);
		v_tangent = vec3(dot(v, tf), dot(v, bf), max(dot(v, normal), 1e-4));
	}
	float sun_now = -1.0;
	float effect_now = 0.0;
	// (rays cost least before the rest is gathered: see pt_hook_mirror)
	pt_sample = frame.info.x;
	state = 2048u;
	vec3 haze = pt_hook_haze(eye, view_direction, surface.distance, state);
	state = 0u;
	vec3 sun = frame.sun_direction.xyz;
	vec3 painted;
	pt_at_first = true;
	if (!seen_through && pt_hook_shade(surface, origin, mask, state, painted)) {
		lighting = painted;
		sun_now = pt_seen_sun;
		effect_now = pt_seen_lamps;
	} else do {
		// (One sample: more come from more passes, see pt_effect.gd. A loop here kept far more
		// through every ray, and one sample with it cost up to a third more than without.)
		state = 1024u;   // (past the numbers of the path below)
		if (!seen_through) gathered.mirrored += pt_hook_mirror(surface, origin, mask, state);
		state = 0u;
		// Sun: soft shadow through a cone of its angular size.
		float n_dot_l = dot(normal, sun), share_of_sun = 1.0;
		vec3 from = origin;
		if (n_dot_l < 0.0 && surface.through > 0.0) {
			// What lights a thin thing from its far side shows through.
			n_dot_l = -n_dot_l;
			share_of_sun = surface.through;
			from = surface.position - surface.geometric_normal * RAY_OFFSET(distance_to_eye);
		}
		if (!seen_through && n_dot_l > 0.0 && frame.sun_color.w > 0.5) {
			vec3 t, b;
			basis(sun, t, b);
			float r = sqrt(random(state)) * frame.sun_direction.w, phi = 6.2831853 * random(state);
			vec3 towards = normalize(sun + (t * cos(phi) + b * sin(phi)) * r);
			float seen = occluded(from, towards, 200.0, mask & RAY_SUN) ? 0.0 : 1.0;
			sun_now = seen;
			gathered.sun += pt_hook_sun(n_dot_l, surface.slot) * seen * share_of_sun;
			if (roughness > 0.0) specular += frame.sun_color.rgb * specular_ggx(normal, v, towards, max(sheen_roughness, SPHERE_ROUGHNESS), sheen_f0) * frame.tuning.w * seen;
		}
		float level;
		vec3 sample_specular;
		// The sun already tracks its own visibility. Keep the lamp's hit.
		pt_blocker = NO_SLOT;
		if (!seen_through) {
			gathered.lamps += point_light(origin, normal, mask, state, level, v, fallback ? 0.0 : sheen_roughness, sheen_f0, sample_specular);
			specular += sample_specular;
			effect_now = level;
		}
		pt_at_first = false;

		// Glossy surfaces: one GGX reflection ray (visible normals), weighted by Fresnel and masking.
		bool follows = seen_through;
		vec3 ray = view_direction, share = vec3(1.0);
		float lobe = roughness;
		if (reflects) {
			float alpha = max(roughness * roughness, 0.0004);
			// a streak's lobe is long along tf (towards the viewer) and thin across it
			float alpha_t = alpha * (1.0 + 4.0 * streak), alpha_b = alpha * (1.0 - 0.8 * streak);
			if (streak > 0.0) lobe = sqrt(alpha_b);
			vec3 hn = ggx_vndf_aniso(v_tangent, alpha_t, alpha_b, random(state), random(state));
			vec3 h = normalize(tf * hn.x + bf * hn.y + normal * hn.z);
			ray = reflect(-v, h);
			float nl = dot(normal, ray);
			follows = nl > 0.0 && dot(surface.geometric_normal, ray) > 0.0;
			share = fresnel(mix(vec3(f0), albedo_seen, metal), dot(v, h)) * smith_g1(nl, sqrt(alpha_t * alpha_b));
		}
		if (follows) {
			// (lamp spheres for true mirrors only: a streak ray finds them too rarely to pay the loop)
			vec3 seen = follow(origin, ray, seen_through ? surface.slot : NO_SLOT, surface.position, normal, roughness, f0,
				seen_through || roughness < SPHERE_ROUGHNESS, state);
			if (seen_through) specular += seen;
			else {
				// Glossy rays find small bright emitters (lamp heads) only now and then: clamp those
				// sparkles, harder the rougher the surface (light samples give its highlights).
				// (streaks: a low cap and a long history smooth them into smears rather than sparkles)
				float limit = streak > 0.0 ? 3.0 : mix(40.0, 0.4, smoothstep(0.05, 0.35, lobe));
				float peak = max(seen.r, max(seen.g, seen.b));
				if (peak > limit) seen *= limit / peak;
				reflected += share * seen;
			}
		}
		if (seen_through) break;   // (glass is black in the raster: all its light comes by its own rays)

		// A cosine-weighted diffuse path. Each hit passes on its albedo's
		// colour, adds its emission, the sun and a light reaching it; an
		// escaping ray sees the sky.
		vec3 throughput = vec3(1.0);
		vec3 indirect = vec3(0.0);
		vec3 p = origin, n = normal;
		uint path_mask = mask;
		pt_first_bounce = -1.0;
		for (int i = 0; i < BOUNCES; i++) {
			pt_path_weight = throughput;
			state = 16u + 16u * uint(i);
			vec3 t, b;
			basis(n, t, b);
			float r = sqrt(random(state)), phi = 6.2831853 * random(state);
			vec3 direction = normalize(t * r * cos(phi) + b * r * sin(phi) + n * sqrt(max(0.0, 1.0 - r * r)));
			Payload bounce = closest(p, direction, BOUNCE_REACH, path_mask | RAY_GLOW | RAY_SHADELESS, gl_RayFlagsNoneEXT, false);
			if (i == 0) pt_first_bounce = bounce.found == 0u ? 1e6 : bounce.distance;
			if (bounce.found == 0u) {
				indirect += throughput * pt_hook_sky(direction, false);
				break;
			}
			Slot hit_look = slots[instance_slot(bounce.instance)];
			PtHit h;
			h.slot = instance_slot(bounce.instance);
			h.instance_byte = instance_byte(bounce.instance);
			h.position = p + direction * bounce.distance;
			h.normal = bounce.normal;
			h.direction = direction;
			h.uv = bounce.uv;
			h.distance = bounce.distance;
			h.mirrored = false;
			h.albedo = bounce_colour(hit_look, bounce.uv, 2.0);
			// Emission the lights already stand for is not counted twice.
			h.emission = (hit_look.geometry.z & SLOT_LIGHT_EMITTER) == 0u ? surface_emission(hit_look, bounce.uv, 0.0) : vec3(0.0);
			pt_hook_hit(h);
			indirect += throughput * h.emission;
			throughput *= h.albedo;
			// A hook can turn an unlit surface into pure emission. Keep
			// that emission, then skip the lamp search and shadow ray.
			if (PT_STOP_BLACK != 0 && all(equal(throughput, vec3(0.0)))) break;
			vec3 hit_normal = bounce.normal;
			p = p + direction * bounce.distance + hit_normal * 0.03;
			n = hit_normal;
			path_mask = RAY_ALL;
			vec3 incoming = vec3(0.0);
			if (PT_KEPT_LIGHT != 0 && kept_light(h.position, h.normal, h.slot, h.instance_byte, incoming)) {
				indirect += throughput * incoming;
				break;
			}
			float hit_n_dot_l = dot(n, sun);
			float bounce_level;
			vec3 unused_specular;
			incoming += lit_by_one(p, n, LAMP_BOUNCE_SHADOWS != 0 ? RAY_ALL : 0u, state, bounce_level, v, 0.0, 0.04, unused_specular, hit_n_dot_l > 0.0 && frame.sun_color.w > 0.5 ? pt_hook_sun(hit_n_dot_l, h.slot) : vec3(0.0));
			// Past the last hit, a share of the sky stands in for the rest.
			if (i == BOUNCES - 1) incoming += frame.ambient.rgb * frame.ambient.w * frame.tuning.x;
			indirect += throughput * incoming;
			// The darker what it has met, the sooner a path ends; those that go on stand for those that do not.
			if (i == BOUNCES - 1) break;
			float worth = max(throughput.r, max(throughput.g, throughput.b));
			if (random(state) >= worth) break;
			throughput /= min(worth, 1.0);
		}
		// Firefly clamp: a bounce landing right beside a lamp (its head, a wall under a sconce) would
		// otherwise leave single bright pixels the history cannot average away.
		float indirect_peak = dot(indirect, vec3(0.3, 0.6, 0.1));
		if (indirect_peak > INDIRECT_CLAMP) indirect *= INDIRECT_CLAMP / indirect_peak;
		gathered.indirect += pt_hook_indirect(indirect);
	} while (false);
	pt_at_first = true;
	if (!seen_through) lighting += pt_hook_lighting(surface, gathered);
	pt_at_first = false;
	// A metal too rough for a reflection ray mirrors about what falls on it: that light, in its colour.
	if (reflects) lighting *= mix(1.0, METAL_DIFFUSE, metal);
	// Specular does not take the albedo: it has its own image, added after the relight.
	vec3 spec_now = specular * mix(vec3(1.0), albedo_seen, metal) + reflected * frame.sky_top.w;
	spec_now += pt_hook_shine(surface, origin, mask, state);
	spec_now += haze;
	if (PT_GUIDES != 0) PT_MATERIAL(pixel, pt_hook_guides(surface, vec4(PT_MATTE != 0 ? 1.0 : roughness, metal, f0, pt_reflect_distance)));

	// One bad ray must not stay in the history for good.
	if (any(isnan(lighting)) || any(isinf(lighting))) lighting = vec3(0.0);
	if (any(isnan(spec_now)) || any(isinf(spec_now))) spec_now = vec3(0.0);

	// Temporal accumulation, reprojected through the previous camera and
	// rejected where the surface there differs (moved, uncovered).
	// Bypass reprojection roundoff when the camera and projection match.
	// The raster may still report independent object motion below.
	bool stationary = (frame.info.w & 64u) != 0u;
	vec3 relative = delta + (frame.camera_position.xyz - frame.previous_camera_position.xyz);
	vec4 clip = stationary ? vec4(0, 0, 0, 1) : previous_clip(relative);
	vec2 before = stationary ? uv : clip.xy / clip.w * 0.5 + 0.5;
	// A surface that moved by itself, or bent, was where the raster's motion vector says.
	bool moving = false;
	if (PT_MOTION != 0 && (frame.info.w & 16u) != 0u) {
		vec2 moved = texelFetch(motion, pixel, 0).xy;
		if (all(greaterThan(abs(moved + 1.0), vec2(1e-6)))) {
			moving = length((uv + moved - before) * vec2(size)) > 0.5;
			before = uv + moved;
		}
	}
	float history = 0.0;
	vec3 previous = vec3(0.0);
	vec4 sun_sum = vec4(0.0);
	float stirred = 0.0;   // frames that the shadow of something that moves still counts
	vec4 spec_sum = vec4(0.0);
	float spec_weight = 0.0;
	float lobe_width = max(0.025, roughness * roughness);
	if (clip.w > 0.0 && (frame.info.w & 1u) == 0u) {
		vec2 at = before * vec2(size) / float(scale) - 0.5;
		// The sampled pixel rotates within its cell. Reproject the cell
		// centre by the motion so a still surface keeps its own history.
		if (scale > 1) at = vec2(cell) + (before - uv) * vec2(size) / float(scale);
		bool same_cell = stationary && all(equal(before, uv));
		if (same_cell) at = vec2(cell);
		ivec2 base = ivec2(floor(at));
		vec2 f = at - vec2(base);
		float expected = stationary ? distance_to_eye : previous_distance(relative, clip);
		float total = 0.0;
		vec4 sum = vec4(0.0);
		for (int i = 0; i < (same_cell ? 1 : 4); i++) {
			ivec2 q = base + ivec2(i & 1, i >> 1);
			if (any(lessThan(q, ivec2(0))) || any(greaterThanEqual(q, pt_trace_size()))) continue;
			// (under a still camera, the pixel itself is all there is to read)
			float w = ((i & 1) == 1 ? f.x : 1.0 - f.x) * ((i >> 1) == 1 ? f.y : 1.0 - f.y);
			if (w < 0.01) continue;
			vec4 guide = imageLoad(previous_guide, q);
			if (guide.w == 0.0) continue;
#if PT_SEPARATE_SURFACES
			if (imageLoad(previous_mark, q).r != own_mark) continue;
#endif
			if (abs(guide.w - expected) > 0.03 * expected + 0.05 || dot(guide.xyz, normal) < 0.85) continue;
			sum += imageLoad(previous_light, q) * w;
			vec4 kept = imageLoad(previous_sun, q);
#if PT_LAST_BLOCKER
			// A blocker that starts moving after a long rest can leave the
			// ray completely. Its old slot still tells us that it moved.
			if (kept.g < 0.0) {
				uint tag = uint(-kept.g) - 1u;
				uint old = uint(kept.r) | ((tag & 31u) << 11u);
				if (old != pt_blocker && (slots[old].geometry.z & SLOT_STIRS) != 0u) pt_stirred = true;
				kept.rg = vec2(float(tag >> 9u), float((tag >> 5u) & 15u));
			}
#endif
			if (PT_STIRS != 0) {
				// (kept above the sun's frames, see below)
				float frames_left = floor(kept.g / 16.0);
				kept.g -= frames_left * 16.0;
				stirred = max(stirred, frames_left);
			}
			sun_sum += kept * w;
			total += w;
			if (SHINES != 0) {
				// Turning a mirror rotates its reflected ray by twice the
				// normal angle, even with a stationary camera. Reject each
				// incompatible tap without losing its diffuse contribution.
				vec3 turn = guide.xyz - normal;
				if ((reflects || seen_through) && 4.0 * dot(turn, turn) > lobe_width * lobe_width) continue;
				spec_sum += imageLoad(previous_spec, q) * w;
				spec_weight += w;
			}
		}
		if (total > 0.05) {
			sum /= total;
			previous = sum.rgb;
			history = sum.a;
			sun_sum /= total;
		}
		spec_sum = spec_weight > 0.05 ? spec_sum / spec_weight : vec4(0.0);
	}
	// A shadow arrived or left: the old light no longer holds here.
	float sun_seen_before = sun_sum.r, sun_frames = sun_sum.g;
	if (sun_now >= 0.0 && sun_frames >= 1.0 && abs(sun_now - sun_seen_before) > SUN_CHANGE) {
		history = min(history, SUN_CHANGE_HISTORY);
		sun_frames = min(sun_frames, 1.0);
	}
	// A light moved on, flashed or went out (a muzzle flash, the flashlight).
	float effect_before = sun_sum.b;
	float effect_delta = abs(effect_now - effect_before);
	float effect_peak = max(abs(effect_now), abs(effect_before));
	float effect_change = effect_delta / max(effect_peak, EFFECT_FLOOR);
	// At zero or a change of tracked group the signal switches immediately.
	// No later comparison can detect a lingering sample. Compare before
	// division since a reciprocal may round a unit ratio down.
	// Where a second lamp stays on, require a large local jump as well as
	// a changed lamp count. Distant pixels keep their full history.
	bool lamp_jump = (frame.info.w & 256u) != 0u && effect_change > 2.0 * EFFECT_CHANGE;
	if (effect_peak > EFFECT_FLOOR && (effect_delta >= effect_peak || lamp_jump)) history = 0.0;
	if (pt_recoloured > EFFECT_CHANGE * max(effect_now, EFFECT_FLOOR)) history = 0.0;
	if (history > 0.0 && effect_change > EFFECT_CHANGE) history = min(history, effect_change > 2.0 * EFFECT_CHANGE ? EFFECT_JUMP_HISTORY : EFFECT_CHANGE_HISTORY);
	// Something that moves shadows this, or did: not only the sun's rays tell, and a lamp's own light stays the same.
	stirred = pt_stirred ? STIR_FRAMES : max(stirred - 1.0, 0.0);
	if (PT_STIRS != 0 && stirred > 0.0) history = min(history, STIR_HISTORY - 1.0);
	float moment = sun_sum.a;   // of the light's brightness, squared: for the smoothing
	vec4 sun_kept = vec4(0.0, 0.0, effect_now, 0.0);
	if (sun_now >= 0.0) {
		sun_frames = min(sun_frames + 1.0, SUN_HISTORY);
		sun_kept.rg = vec2(mix(sun_seen_before, sun_now, 1.0 / sun_frames), sun_frames);
	}
	// Skinned characters (fallback pixels) move under their light: a short history, so their lighting
	// keeps up with them instead of trailing.
	if (fallback && frame.limits.x > 0.0) history = min(history, frame.limits.x - 1.0);
	// So does a surface on the move: the light it passes through changes.
	if (moving) history = min(history, MOVING_HISTORY - 1.0);
	history = max(1.0, min(pt_hook_history(surface, history) + 1.0, float(frame.counts.y)));
	// Track the brightness represented by the accumulated light. A fade
	// can move far from that level in steps smaller than EFFECT_CHANGE.
	// Zero and sign changes switch the tracked group, so start it fresh.
	if (effect_before * effect_now > 0.0)
		sun_kept.b = mix(effect_before, effect_now, 1.0 / history);
#if PT_SPECULAR_HISTORY
	// Reflections move with the view (parallax), so their history is short; it is cut with the light's.
	// What is seen through glass moves otherwise than the glass does.
	bool steady = !moving && length((before - uv) * vec2(size)) < 0.25;
	// A still puddle can integrate as long as glass. Restore the short
	// cap immediately on motion, before the angular rejection below.
	float spec_limit = (seen_through || (reflects && roughness < 0.1))
		? (steady ? SPEC_HISTORY : MIRROR_HISTORY)
		: (streak > 0.0 ? STREAK_HISTORY : SPEC_HISTORY);
	// Reprojection follows a point on the mirror, not what it reflects.
	// Fade its history across one GGX lobe, with a small angular floor
	// for sharp mirrors. A sideways orthographic pan keeps the same ray.
	if (!stationary && (reflects || seen_through)) {
		mat4 vp = frame.previous_view_projection;
		bool ortho = all(equal(vec3(vp[0].w, vp[1].w, vp[2].w), vec3(0.0)));
		vec3 prior = ortho ? -vec3(vp[0].z, vp[1].z, vp[2].z) : relative;
		vec3 delta = view_direction - prior * inversesqrt(max(dot(prior, prior), 1e-20));
		float change = smoothstep(0.25 * lobe_width * lobe_width, lobe_width * lobe_width, dot(delta, delta));
		spec_limit = mix(spec_limit, 1.0, change);
	}
	float spec_history = min(min(spec_sum.a + 1.0, history), spec_limit);
	imageStore(spec_out, cell, vec4(half_floats(mix(spec_sum.rgb, spec_now, 1.0 / spec_history)), spec_history));
#endif
	vec3 result = mix(previous, lighting, 1.0 / history);
	imageStore(light_out, cell, vec4(half_floats(result), history));
	float bright = dot(lighting, vec3(0.299, 0.587, 0.114));
	// (kept within what the image holds: an infinity would stay for good)
	sun_kept.a = half_floats(vec3(mix(moment, min(bright * bright, 6e4), 1.0 / history))).x;
	if (PT_STIRS != 0) sun_kept.g += stirred * 16.0;
#if PT_LAST_BLOCKER
	// With the sun fully visible or fully hidden, its visibility needs
	// one bit. Two exact half-float integers then hold the 16-bit slot,
	// visibility and frame count. Leave penumbra samples untouched.
	if (pt_blocker != NO_SLOT && stirred == 0.0 && (sun_kept.r == 0.0 || sun_kept.r == 1.0) && sun_kept.g <= 15.0) {
		uint tag = (pt_blocker >> 11u) | (uint(round(sun_kept.g)) << 5u) | (uint(sun_kept.r) << 9u);
		sun_kept.rg = vec2(float(pt_blocker & 2047u), -float(tag + 1u));
	}
#endif
	imageStore(sun_out, cell, sun_kept);
#if PT_SEPARATE_SURFACES
	imageStore(mark_out, cell, uvec4(own_mark));
#endif
	imageStore(guide_out, cell, vec4(normal, distance_to_eye));
}
"""

## Smooths the lighting, one step of an edge-aware a-trous blur a pass. How
## far it blurs brightness differences follows the noise left in them: the
## first pass works that out from the history (or, where that is short, from
## the pixels around) and each pass hands what it leaves to the next, in alpha.
## (After SVGF, Schied et al. 2017.)
const FILTER := """
layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 1, binding = 0, rgba16f) uniform readonly image2D source;
layout(set = 1, binding = 1, rgba16f) uniform readonly image2D guide;
layout(set = 1, binding = 2, rgba16f) uniform writeonly image2D target;
layout(set = 1, binding = 3, rgba16f) uniform readonly image2D sun;   // a: the brightness squared, averaged
#ifdef PT_MARK_IMAGES
layout(set = 1, binding = 4, r32ui) uniform readonly uimage2D mark;
#endif
layout(push_constant, std430) uniform Push {
	int step;
	int first;
	int pad1;
	int pad2;
} push;

#ifndef PT_SEPARATE_SURFACES
#define PT_SEPARATE_SURFACES 0   // 1: light is never smoothed from one object to another (flat cards that face alike)
#endif
#ifndef FILTER_STRENGTH
#define FILTER_STRENGTH 3.0   // how many times the noise left a difference may be and still be blurred
#endif

const float KERNEL[3] = float[](3.0 / 8.0, 1.0 / 4.0, 1.0 / 16.0);
const vec3 LUMINANCE = vec3(0.299, 0.587, 0.114);

// Whether two pixels show the same object.
bool together(ivec2 a, ivec2 b) {
#if PT_SEPARATE_SURFACES
	return imageLoad(mark, a).r == imageLoad(mark, b).r;
#else
	return true;
#endif
}

// How alike two normals are: their cosine, to the 32nd.
float facing32(vec3 a, vec3 b) {
	float facing = max(dot(a, b), 0.0);
	facing *= facing; facing *= facing; facing *= facing; facing *= facing;
	return facing * facing;
}

float alike(vec4 a, vec4 b, float reach) {
	return facing32(a.xyz, b.xyz) * exp(-abs(a.w - b.w) / (0.01 * b.w * reach + 0.02));
}

// Stage an 8x8 workgroup and a border two pixels wide. Clamp border
// reads for the variance cross. Set out-of-image depth to zero so the
// spatial variance estimate and the 13-tap diamond skip those pixels.
// The two full-precision moments and two RGBA16F values cost 24 bytes
// per entry (3456 bytes for this tile, plus 576 with surface marks).
const int TILE_WIDTH = 12;
const int TILE_PIXELS = TILE_WIDTH * TILE_WIDTH;
shared vec2 tile_moments[TILE_PIXELS];
#if PT_SEPARATE_SURFACES
shared uint tile_marks[TILE_PIXELS];
#endif
// Sources and guides already arrive as RGBA16F.
shared uvec2 tile_guides[TILE_PIXELS];
shared uvec2 tile_colours[TILE_PIXELS];
vec4 tile_guide(int i) { return vec4(unpackHalf2x16(tile_guides[i].x), unpackHalf2x16(tile_guides[i].y)); }
vec4 tile_colour(int i) { return vec4(unpackHalf2x16(tile_colours[i].x), unpackHalf2x16(tile_colours[i].y)); }
void save_tile(int i, vec4 g, vec4 c) {
	tile_guides[i] = uvec2(packHalf2x16(g.xy), packHalf2x16(g.zw));
	tile_colours[i] = uvec2(packHalf2x16(c.xy), packHalf2x16(c.zw));
}

void stage_pixel(ivec2 base, ivec2 size, int i) {
	ivec2 at = base + ivec2(i % TILE_WIDTH, i / TILE_WIDTH);
	ivec2 q = clamp(at, ivec2(0), size - 1);
	vec4 g = imageLoad(guide, q), c = imageLoad(source, q);
	vec2 m = vec2(dot(c.rgb, LUMINANCE), imageLoad(sun, q).a);
#if PT_SEPARATE_SURFACES
	tile_marks[i] = imageLoad(mark, q).r;
#endif
	if (at != q) g.w = 0.0;
	save_tile(i, g, c);
	tile_moments[i] = m;
}

bool same_tile_mark(int a, int b) {
#if PT_SEPARATE_SURFACES
	return tile_marks[a] == tile_marks[b];
#else
	return true;
#endif
}

void near_moments(int i, int j, vec4 g, inout float m1, inout float m2, inout float total) {
	vec4 gq = tile_guide(j);
	vec2 v = tile_moments[j];
	float w = alike(gq, g, 2.0);
	if (gq.w == 0.0 || !same_tile_mark(i, j)) w = 0.0;
	m1 += v.x * w;
	m2 += v.y * w;
	total += w;
}

float noise_around(int i, vec4 g, vec4 center) {
	float m1 = tile_moments[i].x, m2 = tile_moments[i].y, total = 1.0;
	for (int y = -2; y <= 2; y++) {
		int row = i + y * TILE_WIDTH;
#define PT_NEAR(dx) near_moments(i, row + (dx), g, m1, m2, total)
		PT_NEAR(-2); PT_NEAR(-1); if (y != 0) PT_NEAR(0); PT_NEAR(1); PT_NEAR(2);
#undef PT_NEAR
	}
	m1 /= total;
	return max(m2 / total - m1 * m1, 0.0) / max(center.a, 1.0);
}

float tile_noise(int i, float history) {
	vec2 v = tile_moments[i];
	return max(v.y - v.x * v.x, 0.0) / max(history, 1.0);
}

void first_tap(int x, int y, int i, vec4 g, float l, float per_depth, float per_light, float own,
		inout vec3 sum, inout float spread, inout float total) {
	int j = i + (TILE_WIDTH * y + x);
	vec4 gq = tile_guide(j);
	vec4 c = tile_colour(j);
	float w = KERNEL[abs(x)] * KERNEL[abs(y)] * facing32(gq.xyz, g.xyz)
		* exp(-abs(gq.w - g.w) * per_depth - abs(tile_moments[j].x - l) * per_light);
	if (gq.w == 0.0 || !same_tile_mark(i, j)) w = 0.0;
	sum += c.rgb * w;
	spread += w * w * own;
	total += w;
}

void first_pass() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = pt_trace_size();
	ivec2 base = ivec2(gl_WorkGroupID.xy) * 8 - 2;
	int lane = int(gl_LocalInvocationIndex);
	// The edge workgroups need all 64 lanes to fill the tile, including
	// lanes whose output pixels fall outside the image.
	stage_pixel(base, size, lane);
	stage_pixel(base, size, lane + 64);
	if (lane < 16) stage_pixel(base, size, lane + 128);
	barrier();
	if (pixel.x >= size.x || pixel.y >= size.y) return;
	int i = (int(gl_LocalInvocationID.y) + 2) * TILE_WIDTH + int(gl_LocalInvocationID.x) + 2;
	vec4 g = tile_guide(i), center = tile_colour(i);
	if (g.w == 0.0) {
		imageStore(target, pixel, vec4(center.rgb, -1.0));
		return;
	}
	float l = tile_moments[i].x;
	float wavering, own;
	if (center.a < 6.0) {
		own = noise_around(i, g, center);
		wavering = own;
	} else {
		float n = tile_colour(i - TILE_WIDTH).a, w = tile_colour(i - 1).a;
		float e = tile_colour(i + 1).a, s = tile_colour(i + TILE_WIDTH).a;
		float up = tile_noise(i - TILE_WIDTH, n), left = tile_noise(i - 1, w);
		float right = tile_noise(i + 1, e), down = tile_noise(i + TILE_WIDTH, s);
		own = tile_noise(i, center.a);
		wavering = (n >= 1.0 ? up : 0.0) + (w >= 1.0 ? left : 0.0) + 2.0 * own
			+ (e >= 1.0 ? right : 0.0) + (s >= 1.0 ? down : 0.0);
		wavering /= 2.0 + float(n >= 1.0) + float(w >= 1.0) + float(e >= 1.0) + float(s >= 1.0);
	}
	float sigma = FILTER_STRENGTH * sqrt(wavering) + 0.01 * (l + 0.02);
	float per_light = 1.0 / sigma, per_depth = 1.0 / (0.01 * g.w + 0.02);
	vec3 sum = vec3(0.0);
	float total = 0.0, spread = 0.0;
#define PT_FIRST(x,y) first_tap(x,y, i, g, l, per_depth, per_light, own, sum, spread, total)
	PT_FIRST(0,-2);
	PT_FIRST(-1,-1); PT_FIRST(0,-1); PT_FIRST(1,-1);
	PT_FIRST(-2,0); PT_FIRST(-1,0); PT_FIRST(0,0); PT_FIRST(1,0); PT_FIRST(2,0);
	PT_FIRST(-1,1); PT_FIRST(0,1); PT_FIRST(1,1);
	PT_FIRST(0,2);
#undef PT_FIRST
	imageStore(target, pixel, total > 1e-4 ? vec4(sum / total, spread / (total * total)) : vec4(center.rgb, own));
}

// Keep all lanes fetching together. Clamp addresses for safe image loads,
// then exclude out-of-bounds samples from both the sum and normalization.
void filter_tap(ivec2 d, ivec2 pixel, ivec2 size, vec4 g, vec4 center, float l, float per_depth, float per_light,
		inout vec3 sum, inout float spread, inout float total) {
	ivec2 q = pixel + d * push.step;
	bool inside = all(lessThan(uvec2(q), uvec2(size)));
	q = clamp(q, ivec2(0), size - 1);
	vec4 gq = d == ivec2(0) ? g : imageLoad(guide, q);
	vec4 c = d == ivec2(0) ? center : imageLoad(source, q);
	float w = KERNEL[abs(d.x)] * KERNEL[abs(d.y)] * facing32(gq.xyz, g.xyz)
		* exp(-abs(gq.w - g.w) * per_depth - abs(dot(c.rgb, LUMINANCE) - l) * per_light);
	if (!inside || gq.w == 0.0 || !together(pixel, q)) w = 0.0;
	sum += c.rgb * w;
	spread += w * w * c.a;
	total += w;
}

void later_pass() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = pt_trace_size();
	if (pixel.x >= size.x || pixel.y >= size.y) return;
	vec4 g = imageLoad(guide, pixel);
	vec4 center = imageLoad(source, pixel);
	if (g.w == 0.0) {
		imageStore(target, pixel, vec4(center.rgb, -1.0));
		return;
	}
	float l = dot(center.rgb, LUMINANCE);
	// Later passes carry variance in alpha. The cross always samples
	// adjacent pixels, with duplicate edge taps and negative holes.
	float up = imageLoad(source, ivec2(pixel.x, max(pixel.y - 1, 0))).a;
	float left = imageLoad(source, ivec2(max(pixel.x - 1, 0), pixel.y)).a;
	float right = imageLoad(source, ivec2(min(pixel.x + 1, size.x - 1), pixel.y)).a;
	float down = imageLoad(source, ivec2(pixel.x, min(pixel.y + 1, size.y - 1))).a;
	float own = center.a;
	float wavering = max(up, 0.0) + max(left, 0.0) + 2.0 * own + max(right, 0.0) + max(down, 0.0);
	float around = 2.0 + float(up >= 0.0) + float(left >= 0.0) + float(right >= 0.0) + float(down >= 0.0);
	wavering /= around;
	float sigma = FILTER_STRENGTH * sqrt(wavering) + 0.01 * (l + 0.02);
	float per_light = 1.0 / sigma, per_depth = 1.0 / (0.01 * g.w * float(push.step) + 0.02);
	vec3 sum = vec3(0.0);
	float total = 0.0, spread = 0.0;
	// Only the inner 3x3 square is needed on later passes.
	// Fixed offsets let the compiler issue independent loads together.
#define PT_TAP(x,y) filter_tap(ivec2(x,y), pixel, size, g, center, l, per_depth, per_light, sum, spread, total)
	PT_TAP(-1,-1); PT_TAP(0,-1); PT_TAP(1,-1);
	PT_TAP(-1,0); PT_TAP(0,0); PT_TAP(1,0);
	PT_TAP(-1,1); PT_TAP(0,1); PT_TAP(1,1);
#undef PT_TAP
	imageStore(target, pixel, total > 1e-4 ? vec4(sum / total, spread / (total * total)) : vec4(center.rgb, own));
}

void main() {
	// Uniform push constant: every invocation reaches the staging barrier.
	if (push.first != 0) first_pass();
	else later_pass();
}
"""

## Relights the raster colour at the picture's own resolution: albedo * traced
## + emission + specular, then the fog the raster left out under the contract.
const COMPOSITE := """
layout(local_size_x = 8, local_size_y = 8) in;
layout(set = 1, binding = 0, rgba16f) uniform readonly image2D light;
layout(set = 1, binding = 1, rgba16f) uniform readonly image2D guide;
layout(set = 1, binding = 2, rgba16f) uniform readonly image2D surface;
layout(set = 1, binding = 3, rgba16f) uniform image2D color;
layout(set = 1, binding = 4, rgba16f) uniform readonly image2D primary_surface;
layout(set = 1, binding = 5, rgba16f) uniform readonly image2D specular;
#ifdef PT_MARK_IMAGES
layout(set = 1, binding = 6, r32ui) uniform readonly uimage2D cell_mark;
layout(set = 1, binding = 7, r32ui) uniform readonly uimage2D pixel_mark;
#endif

bool same_surface(ivec2 pixel, ivec2 cell) {
#if PT_SEPARATE_SURFACES
	return imageLoad(pixel_mark, pixel).r == imageLoad(cell_mark, cell).r;
#else
	return true;
#endif
}

#ifndef SPEC_BLUR_X
#define SPEC_BLUR_X 1
#endif
#ifndef SPEC_BLUR_Y
#define SPEC_BLUR_Y 1
#endif
#ifndef SPEC_ROLLOFF
#define SPEC_ROLLOFF 0.0   // above 0, highlights roll off instead of burning out
#endif

// Godot's exponential depth fog (scene_forward_clustered: fog_process).
vec3 fogged(vec3 c, float d) {
	if (frame.fog.w <= 0.0 || d <= 0.0) return c;
	float amount = 1.0 - exp(min(0.0, -d * frame.fog.w));
	return mix(c, frame.fog.rgb, amount);
}

// A traced pixel, for pt_hook_composite.
struct PtPixel {
	ivec2 at;
	vec3 raster;      // what the raster drew
	vec3 emission;    // the surface's traced glow (PtSurface.emission)
	float tag;        // PtSurface.tag
	vec3 light;       // the diffuse light it receives
	vec3 shine;       // reflections and highlights, to add
	vec3 normal;
	float distance;
};

// Hooks: "composite_hooks" in the setup, as the ray program's.
vec3 pt_hook_fog(vec3 c, float distance);
vec3 pt_hook_composite(PtPixel p);

// Limit isolated HDR impulses before spatial reconstruction. Keep the two
// largest luminances from compatible taps. A second bright texel supports
// a thin line or lamp; a lone hit is limited in proportion to its neighbours.
// Work on the filtered copy only: the temporal integrator remains unbiased.
#ifndef PT_SPEC_OUTLIERS
#define PT_SPEC_OUTLIERS 1
#endif
struct ShineFilter {
	vec3 sum;
	float weight;
	vec3 peak_rgb;
	float peak;
	float next_peak;
};
ShineFilter empty_shine() {
	return ShineFilter(vec3(0.0), 0.0, vec3(0.0), 0.0, 0.0);
}
void add_shine(inout ShineFilter f, vec3 rgb, float w) {
#if PT_STABLE_CELLS
	// Filter HDR glints in a bounded domain. A bright tap must approach
	// zero continuously as it leaves the footprint. Undo this mapping
	// before the game's highlight rolloff or glass composite.
	if (pt_scale() > 1) rgb /= 1.0 + dot(rgb, vec3(0.3, 0.6, 0.1));
#endif
	f.sum += rgb * w;
	f.weight += w;
#if PT_SPEC_OUTLIERS
	float l = dot(rgb, vec3(0.3, 0.6, 0.1));
	// Stable cells limit the source texels before reconstruction below.
	if ((PT_STABLE_CELLS == 0 || pt_scale() == 1) && w > 0.035) {
		f.next_peak = max(f.next_peak, min(l, f.peak));
		if (l > f.peak) {
			f.peak = l;
			f.peak_rgb = rgb * w;
		}
	}
#endif
}
vec3 resolve_shine(ShineFilter f) {
#if PT_SPEC_OUTLIERS
	float limit = 2.5 * f.next_peak + 0.018;
	if (f.peak > limit) {
		// Insufficient support at a silhouette: leave the single sample alone.
		float support = smoothstep(1.0, 2.2, f.weight);
		f.sum -= f.peak_rgb * ((1.0 - limit / f.peak) * support);
	}
#endif
	vec3 rgb = f.weight > 0.0 ? max(f.sum, vec3(0.0)) / f.weight : vec3(0.0);
#if PT_STABLE_CELLS
	if (pt_scale() > 1) rgb /= max(1.0 - dot(rgb, vec3(0.3, 0.6, 0.1)), 1e-4);
#endif
	return rgb;
}

// Match the centre of reconstruction to the primary ray. Even-sized
// cells use the pixel just to the right/below their geometric centre.
vec2 lighting_at(ivec2 pixel, int scale) {
#if PT_STABLE_CELLS
	return (vec2(pixel) - float(scale / 2)) / float(scale);
#else
	return (vec2(pixel) + 0.5) / float(scale) - 0.5;
#endif
}

// The default reflection blur visits the same nine cells as the diffuse
// upsampler. Share their guide reads and normal weights at reduced resolution.
bool shared_blur() {
	return PT_SPECULAR_HISTORY != 0 && SPEC_BLUR_X == 1 && SPEC_BLUR_Y == 1;
}

#if PT_STABLE_CELLS && PT_SPEC_OUTLIERS && PT_SPECULAR_HISTORY && SPEC_BLUR_X == 1 && SPEC_BLUR_Y == 1
#define PT_FILTER_STABLE_SHINE
// A workgroup covers at most 4x4 lighting cells at reduced resolution.
// One ring for reconstruction and one for detecting outliers fit in 8x8.
shared vec4 shine_guide[64];
shared float shine_luma[64];
shared vec3 shine_rgb[64];
#if PT_SEPARATE_SURFACES
shared uint shine_mark[64];
#endif

ivec2 shine_origin() { return ivec2(gl_WorkGroupID.xy) * 8 / pt_scale() - 2; }

// Limit each cell against its own neighbours, independent of the output
// pixel. A diagonal highlight has the same support all the way to the
// edge of its footprint, even where only one bright tap contributes.
void prepare_shine() {
	ivec2 pos = ivec2(gl_LocalInvocationID.xy);
	int i = int(gl_LocalInvocationIndex);
	ivec2 q = shine_origin() + pos;
	bool inside = all(lessThan(uvec2(q), uvec2(pt_trace_size())));
	shine_guide[i] = inside ? imageLoad(guide, q) : vec4(0.0);
#if PT_SEPARATE_SURFACES
	shine_mark[i] = inside ? imageLoad(cell_mark, q).r : 0u;
#endif
	vec3 rgb = inside ? imageLoad(specular, q).rgb : vec3(0.0);
	float l = dot(rgb, vec3(0.3, 0.6, 0.1));
	rgb /= 1.0 + l;
	l /= 1.0 + l;
	shine_luma[i] = l;
	barrier();
	vec4 g = shine_guide[i];
	if (l > 0.01 && g.w > 0.0 && all(greaterThan(pos, ivec2(0))) && all(lessThan(pos, ivec2(7)))) {
		float neighbour = 0.0, weight = 0.0;
		for (int y = -1; y <= 1; y++) {
			for (int x = -1; x <= 1; x++) {
				int j = i + y * 8 + x;
				vec4 other = shine_guide[j];
				if (i == j || other.w == 0.0) continue;
#if PT_SEPARATE_SURFACES
				if (shine_mark[i] != shine_mark[j]) continue;
#endif
				// Quadratic kernel at the cell centre, excluding its own 9/16.
				float depth = abs(other.w - g.w) / (0.01 * g.w + 0.02);
				float w = pow(max(dot(other.xyz, g.xyz), 0.0), 16.0) * exp(-depth);
				w *= x == 0 || y == 0 ? 6.0 / 64.0 : 1.0 / 64.0;
				weight += w;
				neighbour = max(neighbour, shine_luma[j] * smoothstep(0.0, 0.008, w));
			}
		}
		// Fade the correction away where the surface itself is narrow.
		float limit = 2.5 * neighbour + 0.01;
		rgb *= 1.0 - max(1.0 - limit / l, 0.0) * smoothstep(0.04, 0.34, weight);
	}
	shine_rgb[i] = rgb;
	barrier();
}
#endif

// The lighting of a pixel whose cell lit another one: from the cells around
// it, by how near they are and how like its surface theirs is.
vec3 upsampled(ivec2 pixel, vec4 g, inout vec3 spec) {
	ShineFilter shine = empty_shine();
	int scale = pt_scale();
	ivec2 size = pt_trace_size();
	vec2 at = lighting_at(pixel, scale);
	ivec2 base = pixel / scale;
	vec3 sum = vec3(0.0), nearest = frame.ambient.rgb;   // (where no cell around saw a surface)
	float total = 0.0, best = 1e9;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			ivec2 q = base + ivec2(x, y);
			if (any(lessThan(q, ivec2(0))) || any(greaterThanEqual(q, size))) continue;
			vec4 gq = imageLoad(guide, q);
			if (gq.w == 0.0 || !same_surface(pixel, q)) continue;
			vec3 c = imageLoad(light, q).rgb;
			vec2 away = abs(vec2(q) - at);
			float depth = abs(gq.w - g.w) / (0.01 * g.w + 0.02);
			float cosine = dot(gq.xyz, g.xyz);
			float alignment = pow(max(cosine, 0.0), 16.0);
			if (shared_blur() && (frame.info.w & 2u) == 0u) {
#if PT_STABLE_CELLS
				// Quadratic B-spline. Both value and slope vanish where a
				// tap leaves the 3x3 neighbourhood, including at even scales.
				vec2 outer = max(vec2(1.5) - away, vec2(0.0));
				vec2 inner = max(vec2(0.5) - away, vec2(0.0));
				vec2 kernel = 0.5 * outer * outer - 1.5 * inner * inner;
				float sw = kernel.x * kernel.y * alignment * exp(-depth);
#else
				float sw = exp(-dot(away, away)) * (alignment * exp(-depth));
#endif
#ifdef PT_FILTER_STABLE_SHINE
				ivec2 local = q - shine_origin();
				shine.sum += shine_rgb[local.y * 8 + local.x] * sw;
				shine.weight += sw;
#else
				add_shine(shine, imageLoad(specular, q).rgb, sw);
#endif
			}
			float unlike = depth + 4.0 * (1.0 - cosine);
			float w = max(1.2 - away.x, 0.0) * max(1.2 - away.y, 0.0) * exp(-unlike) * alignment;
			sum += c * w;
			total += w;
			if (unlike < best) { best = unlike; nearest = c; }
		}
	}
	spec = resolve_shine(shine);
	return total > 1e-3 ? sum / total : nearest;
}

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = ivec2(frame.info.yz);
#ifdef PT_FILTER_STABLE_SHINE
	// All lanes, including off-screen lanes of partial groups, must meet
	// the barriers before any pixel can take an early exit.
	if (pt_scale() > 1 && (frame.info.w & 6u) == 0u) prepare_shine();
#endif
	if (pixel.x >= size.x || pixel.y >= size.y) return;
	vec4 g = imageLoad(surface, pixel);
	vec4 c = imageLoad(color, pixel);
	if (g.w == 0.0) {
		if ((frame.info.w & 2u) != 0u) imageStore(color, pixel, vec4(0.02, 0.02, 0.03, 1.0));  // untraced
		else if (g.x > 0.0) imageStore(color, pixel, vec4(pt_hook_fog(c.rgb, g.x), c.a));
		return;
	}
	if ((frame.info.w & 4u) != 0u) {
		imageStore(color, pixel, vec4(imageLoad(primary_surface, pixel).rgb, c.a));
		return;
	}
	int scale = pt_scale();
	vec3 spec = vec3(0.0);
	vec3 filtered = scale == 1 ? imageLoad(light, pixel).rgb : upsampled(pixel, g, spec);
	if ((frame.info.w & 2u) != 0u) c.rgb = filtered * frame.tuning.z;  // lighting view
	else {
		// Reflections: a small edge-aware blur over their short history.
#if PT_SPECULAR_HISTORY
		if (scale == 1 || !shared_blur()) {
			ShineFilter shine = empty_shine();
			ivec2 cell = pixel / scale;
			vec2 at = lighting_at(pixel, scale);
			for (int y = -SPEC_BLUR_Y; y <= SPEC_BLUR_Y; y++) {
				for (int x = -SPEC_BLUR_X; x <= SPEC_BLUR_X; x++) {
					ivec2 q = cell + ivec2(x, y);
					if (any(lessThan(q, ivec2(0))) || any(greaterThanEqual(q, pt_trace_size()))) continue;
					vec4 gq = imageLoad(guide, q);
					if (gq.w == 0.0 || !same_surface(pixel, q)) continue;
					vec2 away = vec2(q) - at;
					// A tapered kernel avoids repeating an isolated glint as a box.
					vec2 radius = max(vec2(SPEC_BLUR_X, SPEC_BLUR_Y), vec2(1.0));
					vec2 z = away / sqrt(radius);
					float w = exp(-dot(z, z) * (scale == 1 ? 0.72 : 1.0));
					w *= pow(max(dot(gq.xyz, g.xyz), 0.0), 16.0) * exp(-abs(gq.w - g.w) / (0.01 * g.w + 0.02));
					add_shine(shine, imageLoad(specular, q).rgb, w);
				}
			}
			spec = resolve_shine(shine);
		}
#endif
		vec4 primary = imageLoad(primary_surface, pixel);
		if (primary.a != 2.0) spec /= 1.0 + dot(spec, vec3(0.3, 0.6, 0.1)) * SPEC_ROLLOFF;
		c.rgb = pt_hook_composite(PtPixel(pixel, c.rgb, primary.rgb, primary.a, filtered, spec, g.xyz, g.w));
	}
	imageStore(color, pixel, c);
}
"""

const DEFAULT_COMPOSITE_HOOKS := """
// The fog in front of a pixel, traced or not.
#ifndef PT_HOOK_FOG
vec3 pt_hook_fog(vec3 c, float distance) { return fogged(c, distance); }
#endif
// The picture of a traced pixel. The raster drew albedo (decals included) plus
// emission: split the emission off by the traced surface's own, relight the rest.
#ifndef PT_HOOK_COMPOSITE
vec3 pt_hook_composite(PtPixel p) {
	vec3 emission = min(p.emission, p.raster);
	return pt_hook_fog((p.raster - emission) * p.light + emission + p.shine, p.distance);
}
#endif
"""

static func mark_images(setup: Dictionary) -> bool:
	return "PT_SEPARATE_SURFACES" in String(setup.get("defines", ""))

static func auto_glass(setup: Dictionary) -> bool:
	var defines := String(setup.get("defines", ""))
	return bool(setup.get("specular", true)) and not "PT_GLASS" in defines and not "PT_MATTE" in defines

## Compute shader sources for one game's setup (see pt_effect.gd):
## "defines", "hooks", "composite_hooks" and "deform" are GLSL, "user_vec4" the
## size of frame.user[], "user_textures" how many textures the game brings.
static func sources(setup: Dictionary) -> Dictionary:
	var head := "#version 460\n"
	# Hooks may make more or less of the light a surface shows than it passes on.
	var hooks := String(setup.get("hooks", ""))
	var plain := not ("PT_HOOK_LIGHTING" in hooks or "PT_HOOK_SHADE" in hooks or "PT_HOOK_HIT" in hooks)
	var budget := int(setup.get("lights", 160))
	var many := budget > DIRECT_LAMP_LIMIT
	# One vec4 per lamp, at most 8 KiB of workgroup memory. Large
	# configurations keep the same layout and read storage directly.
	var lamps := LAMP_CELLS
	if budget > 0 and budget <= 512:
		lamps = lamps.replace("#define PT_GRID_CACHE 0", "#define PT_GRID_CACHE %d" % budget)
	var defines := "#define PT_MANY_LIGHTS %d\n#define PT_PLAIN_LIGHT %d\n#define PT_FEW_LAMPS %du\n#define PT_SHEETS %d\n#define PT_GLOWS %d\n#define PT_MOTION %d\n#define PT_USER_VEC4 %d\n#define PT_USER_TEXTURES %d\n#define PT_DEFORM_VEC4 %d\n#define PT_GUIDES %d\n%s\n" % [
		int(many), int(plain), FEW_LAMPS, int(setup.get("sheets", 0)), int(bool(setup.get("glows", false))), int(bool(setup.get("motion", true))), maxi(int(setup.get("user_vec4", 0)), 1), int(setup.get("user_textures", 0)), maxi(int(setup.get("deform_vec4", 0)), 1), int(bool(setup.get("guides", false))), setup.get("defines", "")]
	if mark_images(setup): defines += "#define PT_MARK_IMAGES\n"
	if bool(setup.get("nearest", false)): defines += "#define PT_NEAREST_TEXELS\n"
	if bool(setup.get("perceptual_f0", false)): defines += "#define PT_PERCEPTUAL_F0\n"
	if bool(setup.get("specular", true)):
		defines += "#define PT_SPECULAR_HISTORY 1\n"
	else:
		defines += "#define PT_SPECULAR_HISTORY 0\n#ifndef PT_MATTE\n#define PT_MATTE 1\n#endif\n"
	var extension := "#extension GL_EXT_ray_query : require\nlayout(local_size_x = 8, local_size_y = 8) in;\n"
	var ray_head := head + extension + defines + ("#define PT_AUTO_GLASS\n" if auto_glass(setup) else "") + FRAME + SCENE
	var screen_head := head + defines + FRAME
	return {"expand": head + defines + FRAME.replace("set = 0, binding = 0", "set = 1, binding = 0") + EXPAND.replace("//DEFORM", String(setup.get("deform", ""))),
		"skin": SKIN, "lamps": lamps, "filter": screen_head + FILTER,
		"composite": screen_head + COMPOSITE + String(setup.get("composite_hooks", "")) + "\n" + DEFAULT_COMPOSITE_HOOKS,
		"trace": ray_head + LIBRARY + hooks + "\n" + DEFAULT_HOOKS + TRACE}
