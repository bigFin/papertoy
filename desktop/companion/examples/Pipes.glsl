// Pipes — original PaperToy wallpaper. SPDX-License-Identifier: GPL-3.0-only
// Rounded routes are drawn as projected capsules, with the nearest surface
// winning at crossings. No history buffer, textures, or audio are required.
const vec3 RIGHT = vec3(0.707107, 0.0, -0.707107);
const vec3 UP = vec3(-0.408248, 0.816497, -0.408248);
const vec3 VIEW = vec3(0.577350, 0.577350, 0.577350);

const vec3 copper[8] = vec3[8](
    vec3(-4,-1,2), vec3(-4,2,2), vec3(-4,2,-1), vec3(1,2,-1),
    vec3(1,0,-1), vec3(1,0,3), vec3(4,0,3), vec3(4,2,3)
);
const vec3 enamel[8] = vec3[8](
    vec3(-4,-2,-2), vec3(-1,-2,-2), vec3(-1,-2,2), vec3(-1,1,2),
    vec3(2,1,2), vec3(2,1,-3), vec3(2,-1,-3), vec3(4,-1,-3)
);
const vec3 violet[8] = vec3[8](
    vec3(-3,0,-3), vec3(-3,0,0), vec3(-3,-2,0), vec3(0,-2,0),
    vec3(0,-2,4), vec3(0,1,4), vec3(3,1,4), vec3(3,1,1)
);

vec2 project(vec3 p) {
    return vec2(dot(p, RIGHT), dot(p, UP));
}

void tube(vec2 p, vec3 a, vec3 b, float radius, vec3 paint,
          float aa, inout float depth, inout vec4 hit, inout float halo) {
    vec2 pa = project(a);
    vec2 pb = project(b);
    vec2 margin = vec2(radius + 0.16);
    if (any(lessThan(p, min(pa, pb) - margin)) ||
        any(greaterThan(p, max(pa, pb) + margin))) return;
    vec2 v = pb - pa;
    float h = clamp(dot(p - pa, v) / max(dot(v, v), 0.00001), 0.0, 1.0);
    vec2 delta = p - pa - v * h;
    float r = length(delta);
    if (r > radius + 0.16) return;
    halo = max(halo, 1.0 - smoothstep(radius, radius + 0.16, r));
    float cover = 1.0 - smoothstep(radius - aa, radius + aa, r);
    if (cover <= 0.0) return;
    float dome = sqrt(max(radius * radius - r * r, 0.0));
    float z = dot(mix(a, b, h), VIEW) + dome;
    if (z < depth) return;
    depth = z;
    vec3 n = normalize(vec3(delta, max(dome, 0.0001)));
    vec3 light = normalize(vec3(-0.45, 0.73, 0.66));
    float diffuse = max(dot(n, light), 0.0);
    float spec = pow(max(dot(n, normalize(light + vec3(0, 0, 1))), 0.0), 24.0);
    float rim = pow(1.0 - n.z, 2.0);
    vec3 lit = paint * (0.20 + 0.75 * diffuse) + vec3(0.91, 0.95, 1.0) * spec * 0.70;
    lit += vec3(0.06, 0.12, 0.20) * rim;
    hit = vec4(lit, cover);
}

void route(vec2 p, vec3 points[8], vec3 paint, float phase, float aa,
           inout float depth, inout vec4 hit, inout float halo) {
    const float bend = 0.48;
    const float radius = 0.16;
    for (int i = 0; i < 7; ++i) {
        vec3 axis = normalize(points[i + 1] - points[i]);
        vec3 a = points[i] + (i == 0 ? 0.0 : bend) * axis;
        vec3 b = points[i + 1] - (i == 6 ? 0.0 : bend) * axis;
        float run = clamp(phase - float(i), 0.0, 1.0);
        if (run <= 0.0) break;
        b = mix(a, b, min(run * 1.32, 1.0));
        tube(p, a, b, radius, paint, aa, depth, hit, halo);
        if (run > 0.40) {
            // Narrow polished collars break up the longer straight runs.
            vec3 joint = mix(a, b, 0.47);
            tube(p, joint - axis * 0.030, joint + axis * 0.030, radius + 0.034,
                 mix(paint, vec3(0.52, 0.59, 0.66), 0.55), aa, depth, hit, halo);
        }
        if (i == 6 || run <= 0.76) continue;
        vec3 corner = points[i + 1];
        vec3 c = corner + bend * normalize(points[i + 2] - corner);
        // The curve stays inside the projected control triangle. Skip all
        // six elbow pieces for pixels outside its padded bounding box.
        vec2 elbow = project(corner);
        vec2 end0 = project(b);
        vec2 end1 = project(c);
        vec2 margin = vec2(radius + 0.16);
        if (any(lessThan(p, min(elbow, min(end0, end1)) - margin)) ||
            any(greaterThan(p, max(elbow, max(end0, end1)) + margin))) continue;
        vec3 prev = b;
        for (int j = 1; j <= 6; ++j) {
            float t = float(j) / 6.0 * clamp((run - 0.76) / 0.24, 0.0, 1.0);
            vec3 next = mix(mix(b, corner, t), mix(corner, c, t), t);
            tube(p, prev, next, radius, paint, aa, depth, hit, halo);
            prev = next;
        }
    }
}

void mainImage(out vec4 color, in vec2 pixel) {
    float span = max(8.6, 11.8 * iResolution.y / iResolution.x);
    vec2 p = (pixel - 0.5 * iResolution.xy) * span / iResolution.y + vec2(0, 0.15);
    float aa = span / iResolution.y * 0.8;
    float vignette = exp(-0.035 * dot(p, p));
    vec2 grid = abs(fract(p * 0.5 + 0.5) - 0.5);
    float dotGrid = 1.0 - smoothstep(0.012, 0.032, length(grid));
    vec3 bg = vec3(0.019, 0.025, 0.040) + vignette * vec3(0.037, 0.051, 0.068)
        + dotGrid * 0.035 * vignette;
    // Offset the heads so the routes don't all move in lockstep. Start with
    // a mostly formed knot, then finish it slowly and fade at the loop seam.
    float cycle = mod(iTime + 19.0, 38.0);
    float run = 2.1 + 0.25 * cycle;
    float fade = smoothstep(0.0, 2.0, cycle) * (1.0 - smoothstep(35.0, 38.0, cycle));
    float depth = -100.0;
    vec4 hit = vec4(0.0);
    float halo = 0.0;
    route(p, copper, vec3(0.90, 0.34, 0.12), run, aa, depth, hit, halo);
    route(p, enamel, vec3(0.11, 0.75, 0.67), run + 0.50, aa, depth, hit, halo);
    route(p, violet, vec3(0.45, 0.35, 0.85), run - 0.55, aa, depth, hit, halo);
    float sweep = p.x + 0.45 * p.y - 5.5 * sin(iTime * 0.17);
    hit.rgb *= 0.96 + 0.08 * exp(-0.7 * sweep * sweep);
    color = vec4(mix(bg * (1.0 - 0.34 * halo * fade), hit.rgb, hit.a * fade), 1.0);
}
