"use strict";
// The map as a landscape, drawn with WebGL 2. The flat map is the ground, with
// the same cells and colours; each method is a block that rises while it runs.
// Units are cells: x and z are the map's x and y, and y is up.
// This file shares the page's state and only adds the drawing and the camera.
const View3D = (() => {
  const FOV = 50 * Math.PI / 180, TAN = Math.tan(FOV / 2), SEG = 28;
  const IDLE = 0.25, RAN = 0.7;        // heights of methods that have not run, and that have
  const PITCH = [-0.6, 1.55];
  const still = matchMedia("(prefers-reduced-motion: reduce)").matches;

  // ---- shaders
  const HEAD = `#version 300 es
precision highp float; precision highp int; precision highp isampler2D;
uniform mat4 uVP; uniform vec3 uEye; uniform float uPx, uTime, uFog; uniform vec2 uGrid;
uniform sampler2D uCells, uLight; uniform isampler2D uOwner;
const vec3 HORIZON = vec3(.052, .066, .092);
vec3 fog(vec3 c, vec3 p) { float d = distance(p, uEye) / uFog; return mix(HORIZON, c, exp(-d * d)); }
`;
  const LINES = HEAD + `// Lines between modules, at least a pixel wide and fainter once cells are smaller than that.
float border(vec2 p) {
  ivec2 c = ivec2(floor(p)), lim = ivec2(uGrid) - 1; vec2 f = fract(p);
  if (any(lessThan(c, ivec2(0))) || any(greaterThan(c, lim))) return 0.;
  int o = texelFetch(uOwner, c, 0).r; float d = 1.;
  if (c.x > 0 && texelFetch(uOwner, c - ivec2(1, 0), 0).r != o) d = min(d, f.x);
  if (c.y > 0 && texelFetch(uOwner, c - ivec2(0, 1), 0).r != o) d = min(d, f.y);
  if (c.x < lim.x && texelFetch(uOwner, c + ivec2(1, 0), 0).r != o) d = min(d, 1. - f.x);
  if (c.y < lim.y && texelFetch(uOwner, c + ivec2(0, 1), 0).r != o) d = min(d, 1. - f.y);
  float fw = max(fwidth(p.x), fwidth(p.y)), w = max(.09, fw * .8);
  return (1. - smoothstep(w * .6, w, d)) * min(1., 1.2 / max(fw, 1.));
}
`;
  const FULL = `#version 300 es
out vec2 uv; void main() { uv = vec2(gl_VertexID == 1 ? 2 : 0, gl_VertexID == 2 ? 2 : 0); gl_Position = vec4(uv * 2. - 1., 0, 1); }`;
  const SRC = {
    sky: [FULL, `#version 300 es
precision highp float; in vec2 uv; out vec4 o; uniform vec3 uF, uR, uU;
float hash(vec3 p) { p = fract(p * .3183099 + .1); p *= 17.; return fract(p.x * p.y * p.z * (p.x + p.y + p.z)); }
void main() {
  vec2 q = uv * 2. - 1.; vec3 r = normalize(uF + uR * q.x + uU * q.y);
  vec3 c = mix(vec3(.052, .066, .092), vec3(.012, .015, .024), smoothstep(0., .5, r.y));
  vec3 s = r * 140., i = floor(s); float h = hash(i);
  c += step(.9965, h) * smoothstep(.45, .0, length(fract(s) - .5)) * smoothstep(.03, .3, r.y) * vec3(.5, .56, .7);
  o = vec4(c, 1);
}`],
    ground: [HEAD + `out vec3 p;
void main() { vec2 q = vec2(gl_VertexID & 1, gl_VertexID >> 1); vec2 m = vec2(uFog) * 3.;
  p = vec3(mix(-m, uGrid + m, q), 0).xzy; gl_Position = uVP * vec4(p, 1); }`, LINES + `in vec3 p; out vec4 o;
void main() {
  vec2 uv = p.xz / uGrid; vec3 c = HORIZON * .55;
  vec3 cell = texture(uCells, uv).rgb;
  if (all(greaterThan(uv, vec2(0))) && all(lessThan(uv, vec2(1)))) {
    c = cell * .6 + texture(uLight, uv).rgb * .5;
    c += vec3(.3, .34, .42) * border(p.xz);
  }
  o = vec4(fog(c, p), 1);
}`],
    box: [HEAD + `layout(location=0) in vec3 aP; layout(location=1) in vec3 aN;
layout(location=2) in vec3 iP; layout(location=3) in vec4 iC;  // cell x, cell y, height; heat colour and strength
out vec3 p, n, c; out float e, t;
void main() {
  float px = uPx * distance(vec3(iP.x + .5, 0, iP.y + .5), uEye);
  float w = mix(.84, 1., smoothstep(.08, .4, px));       // close the gaps where they would only shimmer
  if (iC.a > 0.) w = max(w + .03, 3. * px);              // a hot method never gets too thin to see
  p = vec3(iP.x + .5 + (aP.x - .5) * w, aP.y * iP.z, iP.y + .5 + (aP.z - .5) * w);
  n = aN; e = iC.a; t = aP.y;
  c = e > 0. ? iC.rgb : texelFetch(uCells, ivec2(iP.xy), 0).rgb;
  gl_Position = uVP * vec4(p, 1);
}`, LINES + `in vec3 p, n, c; in float e, t; out vec4 o;
void main() {
  float shade = n.y > .5 ? 1. : .5 + .16 * n.x + .1 * n.z;
  vec3 light = texture(uLight, p.xz / uGrid).rgb * exp(-p.y * .12);
  vec3 q = c * shade * mix(.55, 1.15, n.y > .5 ? 1. : t) + light * (.25 + c) * (n.y > .5 ? .55 : .8);
  if (n.y > .5 && e == 0.) q += vec3(.3, .34, .42) * border(p.xz);
  if (e > 0.) q = c * (n.y > .5 ? 1.5 : mix(.35, 1.25, t * t)) * (.6 + .8 * e) * (.85 + .15 * shade);
  o = vec4(fog(q, p), 1);
}`],
    // A ribbon that faces the camera. Style 0 is a call, 1 a dashed link, 2 an upright beam.
    ribbon: [HEAD + `layout(location=0) in vec2 aP;
layout(location=2) in vec3 iA; layout(location=3) in vec3 iB; layout(location=4) in vec4 iC; layout(location=5) in vec2 iW;
out vec4 c; out vec2 q; out float len; flat out float style;
vec3 arc(float t) {
  vec3 d = iB - iA, r = iA + d * t; if (iW.y > 1.5) return r;
  float l = length(d.xz), k = 4. * t * (1. - t);
  r.y += k * (.28 * l + 1.); r.xz += vec2(-d.z, d.x) * k * .07;
  return r;
}
void main() {
  vec3 p = arc(aP.x), d = arc(aP.x + .01) - arc(aP.x - .01); float px = uPx * distance(p, uEye);
  float w = iW.x * px * (iW.y > .5 ? 1. : 1.15 - .85 * aP.x);
  p += normalize(cross(d, uEye - p) + vec3(1e-6)) * aP.y * w;
  c = iC; q = aP; len = distance(iA, iB); style = iW.y;
  gl_Position = uVP * vec4(p, 1);
}`, HEAD + `in vec4 c; in vec2 q; in float len; flat in float style; out vec4 o;
void main() {
  float a = c.a * (1. - q.y * q.y);
  if (style > 1.5) a *= (1. - q.x) * (1. - q.x);
  else if (style > .5) a *= smoothstep(.4, .5, abs(fract(q.x * max(4., len * .35) - uTime * .6) - .5) + .2);
  else {
    float n = max(1., floor(len / (uGrid.x * .12))), f = fract(q.x * n - uTime * .7);
    a *= .3 + .5 * q.x + 1.8 * pow(f, 9.);
  }
  o = vec4(c.rgb * a, 0);
}`],
    // Flat discs: rings around compiled methods, and the light that hot methods throw on the ground.
    disc: [HEAD + `layout(location=0) in vec2 aP; layout(location=2) in vec4 iP; layout(location=3) in vec4 iC;
out vec2 q; out vec4 c;
void main() { float r = max(iP.w, 7. * uPx * distance(iP.xyz, uEye)); q = aP; c = iC;
  gl_Position = uVP * vec4(iP.xyz + vec3(aP.x, 0, aP.y) * r, 1); }`, HEAD + `in vec2 q; in vec4 c; out vec4 o; uniform int uRing;
void main() { float r = length(q); if (r > 1.) discard;
  float a = uRing == 1 ? smoothstep(.72, .9, r) * (1. - smoothstep(.93, 1., r)) + .12 * r : pow(1. - r, 2.);
  o = vec4(c.rgb * c.a * a, 0); }`],
    down: [FULL, `#version 300 es
precision highp float; in vec2 uv; out vec4 o; uniform sampler2D uT; uniform vec2 uS; uniform float uCut;
void main() { vec3 c = (texture(uT, uv + uS * vec2(1, 1)).rgb + texture(uT, uv + uS * vec2(-1, 1)).rgb
    + texture(uT, uv + uS * vec2(1, -1)).rgb + texture(uT, uv + uS * vec2(-1, -1)).rgb) * .25;
  o = vec4(max(c - uCut, 0.), 1); }`],
    up: [FULL, `#version 300 es
precision highp float; in vec2 uv; out vec4 o; uniform sampler2D uT; uniform vec2 uS;
void main() { vec3 c = texture(uT, uv).rgb * 4.;
  for (int i = -1; i < 2; i += 2) { float s = float(i); c += 2. * (texture(uT, uv + uS * vec2(s, 0)).rgb + texture(uT, uv + uS * vec2(0, s)).rgb);
    c += texture(uT, uv + uS * vec2(s, s)).rgb + texture(uT, uv + uS * vec2(s, -s)).rgb; }
  o = vec4(c / 16., 1); }`],
    final: [FULL, `#version 300 es
precision highp float; in vec2 uv; out vec4 o; uniform sampler2D uT, uB;
void main() { vec3 c = texture(uT, uv).rgb + texture(uB, uv).rgb * .55;
  c += max(0., max(c.r, max(c.g, c.b)) - 1.) * .3;       // what is brighter than the screen turns white
  vec2 q = uv - .5; o = vec4(c * (1. - .45 * dot(q, q)), 1); }`],
  };

  // ---- GL objects
  let gl = null, lost = false, P, mesh, tex, light, target = null, format, samples;
  function program([vs, fs]) {
    const p = gl.createProgram();
    for (const [type, src] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) {
      const s = gl.createShader(type); gl.shaderSource(s, src); gl.compileShader(s); gl.attachShader(p, s);
      if (!gl.getShaderParameter(s, gl.COMPILE_STATUS) && !gl.isContextLost()) throw new Error(gl.getShaderInfoLog(s));
    }
    gl.linkProgram(p);
    if (!gl.getProgramParameter(p, gl.LINK_STATUS) && !gl.isContextLost()) throw new Error(gl.getProgramInfoLog(p));
    const u = {};
    for (let i = gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS) - 1; i >= 0; i--) { const n = gl.getActiveUniform(p, i).name; u[n] = gl.getUniformLocation(p, n); }
    return { p, u };
  }
  // A mesh drawn many times; `inst` lists the sizes of the per-copy attributes, from location 2.
  function instanced(verts, layout, inst) {
    const vao = gl.createVertexArray(), buf = gl.createBuffer(); gl.bindVertexArray(vao);
    const attributes = (sizes, first, div) => {
      const stride = sizes.reduce((a, b) => a + b) * 4; let off = 0;
      sizes.forEach((n, i) => { gl.enableVertexAttribArray(first + i); gl.vertexAttribPointer(first + i, n, gl.FLOAT, false, stride, off);
        gl.vertexAttribDivisor(first + i, div); off += 4 * n; });
      return stride / 4;
    };
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(verts), gl.STATIC_DRAW);
    const count = verts.length / attributes(layout, 0, 0);
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    return { vao, buf, count, size: attributes(inst, 2, 1), n: 0 };
  }
  function fill(m, data) { gl.bindBuffer(gl.ARRAY_BUFFER, m.buf); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(data), gl.DYNAMIC_DRAW); m.n = data.length / m.size; }
  function drawMesh(m, mode = gl.TRIANGLES) { if (m.n) { gl.bindVertexArray(m.vao); gl.drawArraysInstanced(mode, 0, m.count, m.n); } }
  function texture(min, mag) {
    const t = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, min); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, mag);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return t;
  }
  function surface(w, h) {
    const t = texture(gl.LINEAR, gl.LINEAR), f = gl.createFramebuffer(); gl.texStorage2D(gl.TEXTURE_2D, 1, format, w, h);
    gl.bindFramebuffer(gl.FRAMEBUFFER, f); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, t, 0);
    return { t, f, w, h };
  }
  function dropSurface(s) { gl.deleteTexture(s.t); gl.deleteFramebuffer(s.f); }
  function sizeTargets(W, H) {
    if (target && target.W === W && target.H === H) return;
    if (target) { [target.scene, ...target.mips].forEach(dropSurface); gl.deleteFramebuffer(target.ms); target.rb.forEach(r => gl.deleteRenderbuffer(r)); }
    const ms = gl.createFramebuffer(), rb = [gl.createRenderbuffer(), gl.createRenderbuffer()];
    gl.bindFramebuffer(gl.FRAMEBUFFER, ms);
    [[format, gl.COLOR_ATTACHMENT0], [gl.DEPTH_COMPONENT24, gl.DEPTH_ATTACHMENT]].forEach(([f, at], i) => {
      gl.bindRenderbuffer(gl.RENDERBUFFER, rb[i]); gl.renderbufferStorageMultisample(gl.RENDERBUFFER, samples, f, W, H);
      gl.framebufferRenderbuffer(gl.FRAMEBUFFER, at, gl.RENDERBUFFER, rb[i]);
    });
    const mips = []; for (let i = 1; i <= 6; i++) mips.push(surface(Math.max(1, W >> i), Math.max(1, H >> i)));
    target = { W, H, ms, rb, scene: surface(W, H), mips };
  }
  function setup() {
    target = null; light = null; groundFor = null; cellsDirty = true;
    // Float targets keep bright towers brighter than the screen, for the glow.
    format = gl.getExtension("EXT_color_buffer_float") || gl.getExtension("EXT_color_buffer_half_float") ? gl.RGBA16F : gl.RGBA8;
    const n = gl.getInternalformatParameter(gl.RENDERBUFFER, format, gl.SAMPLES); samples = Math.min(4, n && n.length ? n[0] : 0);
    P = {}; for (const k in SRC) P[k] = program(SRC[k]);
    const box = [];
    for (const [n, u, v, o] of [[[0, 1, 0], [1, 0, 0], [0, 0, 1], [0, 1, 0]], [[1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 0, 0]], [[-1, 0, 0], [0, 1, 0], [0, 0, 1], [0, 0, 0]],
      [[0, 0, 1], [1, 0, 0], [0, 1, 0], [0, 0, 1]], [[0, 0, -1], [1, 0, 0], [0, 1, 0], [0, 0, 0]]])
      for (const [a, b] of [[0, 0], [1, 0], [1, 1], [0, 0], [1, 1], [0, 1]]) box.push(...o.map((x, i) => x + a * u[i] + b * v[i]), ...n);
    const strip = []; for (let i = 0; i <= SEG; i++) strip.push(i / SEG, -1, i / SEG, 1);
    const quad = [-1, -1, 1, -1, -1, 1, 1, 1];
    mesh = { city: instanced(box, [3, 3], [3, 4]), hot: instanced(box, [3, 3], [3, 4]), ribbon: instanced(strip, [2], [3, 3, 4, 2]),
      ring: instanced(quad, [2], [4, 4]), light: instanced(quad, [2], [4, 4]), none: { vao: gl.createVertexArray() } };
    tex = { cells: texture(gl.LINEAR_MIPMAP_LINEAR, gl.NEAREST), owner: texture(gl.NEAREST, gl.NEAREST) };
  }
  function start() {
    if (!gl) {
      gl = glC.getContext("webgl2", { antialias: false, alpha: false });
      if (!gl) return false;
      glC.addEventListener("webglcontextlost", (e) => { e.preventDefault(); lost = true; });
      glC.addEventListener("webglcontextrestored", () => { lost = false; setup(); });
      setup();
    }
    // Begin looking straight down, as the flat map does, then tilt.
    home(); cam = { ...goal, pitch: PITCH[1] };
    return true;
  }

  // ---- camera: looks at a point on the ground from a direction and distance
  let goal = { x: 0, z: 0, yaw: 0, pitch: 0.85, dist: 100 }, cam = { ...goal }, eye = [0, 0, 0], F, R, U, near = 0.1;
  let touched = false, grid = [0, 0], auto = false, autoAt = null, autoSince = 0, moving = false;
  const held = new Set();
  // Frame the part of the grid that modules have taken. This repeats as code loads, until the camera is moved by hand.
  function home() {
    let x0 = gridW, x1 = 0, z0 = gridH, z1 = 0;
    if (curve) for (const r of regions.values()) for (const ch of r.chunks) for (let s = ch.start; s < ch.start + ch.len; s++) {
      const x = curve[2 * s], z = curve[2 * s + 1];
      x0 = Math.min(x0, x); x1 = Math.max(x1, x + 1); z0 = Math.min(z0, z); z1 = Math.max(z1, z + 1);
    }
    const a = glC.height ? glC.width / glC.height : 1.5, pitch = 0.8, w = Math.max(1, x1 - x0) / 2, h = Math.max(1, z1 - z0) / 2;
    goal = { x: (x0 + x1) / 2, z: (z0 + z1) / 2, yaw: 0, pitch,
      dist: Math.max(w / (TAN * a * 0.97), h * Math.sin(pitch) / (TAN * 0.9)) + h * Math.cos(pitch) };
    follow(false); touched = false;
  }
  function follow(on) { auto = on; autoAt = null; $("follow").classList.toggle("on", on); if (on) { touched = true; comeClose(0.6); } }
  // From ground level or straight above, a tower is hard to make out.
  function comeClose(far) { goal.pitch = Math.min(0.6, Math.max(0.35, goal.pitch)); goal.dist = Math.min(goal.dist, gridH * far); }
  function flyTo(n) {
    if (!n || !n.placed) return;
    follow(false); touched = true;
    goal.x = n.cx + 0.5; goal.z = n.cy + 0.5; comeClose(0.3);
  }
  function orbit(dx, dy, pan) {
    touched = true;
    if (!pan) { goal.yaw += dx * 0.003; goal.pitch += dy * 0.003; return; }
    follow(false);
    const k = goal.dist * 2 * TAN / glC.height;
    move(-dx * k, dy * k / Math.max(0.35, Math.sin(Math.abs(goal.pitch))));
  }
  function move(right, ahead) {
    goal.x += Math.cos(goal.yaw) * right + Math.sin(goal.yaw) * ahead;
    goal.z += Math.sin(goal.yaw) * right - Math.cos(goal.yaw) * ahead;
  }
  function zoom(k, mx, my) {
    touched = true;
    const before = goal.dist; goal.dist *= k; clampGoal();
    const g = onGround(ray(mx, my), 0);
    if (g && !auto) { const f = 1 - goal.dist / before; goal.x += (g[0] - goal.x) * f; goal.z += (g[2] - goal.z) * f; }
  }
  const KEYS = new Set(["KeyW", "KeyA", "KeyS", "KeyD", "KeyQ", "KeyE", "KeyR", "KeyF", "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight"]);
  function key(code, down) { if (!KEYS.has(code)) return false; if (down) held.add(code); else held.delete(code); return true; }
  const axis = (plus, minus) => (plus.some(k => held.has(k)) ? 1 : 0) - (minus.some(k => held.has(k)) ? 1 : 0);
  function clampGoal() {
    const size = Math.max(gridW, gridH);
    goal.pitch = Math.min(PITCH[1], Math.max(PITCH[0], goal.pitch));
    goal.dist = Math.min(2.5 * size, Math.max(5, goal.dist));
    goal.x = Math.min(gridW, Math.max(0, goal.x)); goal.z = Math.min(gridH, Math.max(0, goal.z));
  }
  function moveCamera(hot, dt) {
    if (grid[0] !== gridW || grid[1] !== gridH) {   // laid out again at another size: keep looking at the same part
      if (grid[0]) { const k = gridW / grid[0]; for (const c of [goal, cam]) { c.x *= k; c.z *= gridH / grid[1]; c.dist *= k; } }
      grid = [gridW, gridH];
    }
    if (held.size) {
      touched = true;
      const right = axis(["KeyD", "ArrowRight"], ["KeyA", "ArrowLeft"]), ahead = axis(["KeyW", "ArrowUp"], ["KeyS", "ArrowDown"]);
      if (right || ahead) { follow(false); move(right * goal.dist * dt, ahead * goal.dist * dt); }
      goal.yaw += 1.4 * dt * axis(["KeyE"], ["KeyQ"]);
      goal.dist *= Math.exp(1.2 * dt * axis(["KeyR"], ["KeyF"]));
    }
    let ease = 9;
    if (auto) {
      // Stay with a method for a few seconds, so the camera doesn't chase every change.
      autoSince += dt;
      if (!autoAt || autoSince > 4) { let b = null; for (const n of hot) if (!b || n.v > b.v) b = n; if (b) { autoAt = b; autoSince = 0; } }
      const at = pinned || autoAt;
      if (at && at.placed) { goal.x = at.cx + 0.5; goal.z = at.cy + 0.5; }
      if (!still) goal.yaw += 0.07 * dt;
      ease = 1.6;
    }
    clampGoal();
    const k = 1 - Math.exp(-dt * ease), kv = 1 - Math.exp(-dt * (cam.pitch > goal.pitch + 0.3 ? 2.5 : 9));
    const was = cam; cam = { ...cam };
    for (const a of ["x", "z"]) cam[a] += (goal[a] - cam[a]) * k;
    for (const a of ["yaw", "pitch", "dist"]) cam[a] += (goal[a] - cam[a]) * kv;
    moving = ["x", "z", "yaw", "pitch", "dist"].some(a => Math.abs(cam[a] - was[a]) > 1e-4 * (a === "yaw" || a === "pitch" ? 1 : cam.dist));
    const cy = Math.cos(cam.yaw), sy = Math.sin(cam.yaw), cp = Math.cos(cam.pitch), sp = Math.sin(cam.pitch);
    F = [sy * cp, -sp, -cy * cp]; R = [cy, 0, sy]; U = [sy * sp, cp, -cy * sp];
    // Looking up from below would put the eye underground, so it stops at street level.
    eye = [cam.x - F[0] * cam.dist, Math.max(1.6, -F[1] * cam.dist), cam.z - F[2] * cam.dist];
    near = Math.max(0.1, Math.min(1, cam.dist * 0.02));
  }
  function matrix(W, H) {
    const far = 12 * Math.max(gridW, gridH) + cam.dist, f = 1 / TAN, a = W / H;
    const dot = (v) => -(v[0] * eye[0] + v[1] * eye[1] + v[2] * eye[2]), zz = (far + near) / (far - near);
    const out = new Float32Array(16);
    for (let i = 0; i < 3; i++) { out[4 * i] = R[i] * f / a; out[4 * i + 1] = U[i] * f; out[4 * i + 2] = F[i] * zz; out[4 * i + 3] = F[i]; }
    out[12] = dot(R) * f / a; out[13] = dot(U) * f; out[14] = dot(F) * zz - 2 * far * near / (far - near); out[15] = dot(F);
    return out;
  }
  // Screen position of a point and the size of a cell there, or null when out of view.
  function project(x, y, z) {
    const W = glC.width, H = glC.height, d = [x - eye[0], y - eye[1], z - eye[2]], dot = (v) => v[0] * d[0] + v[1] * d[1] + v[2] * d[2];
    const w = dot(F); if (w < near) return null;
    const c = H / (2 * TAN * w), sx = W / 2 + dot(R) * c, sy = H / 2 - dot(U) * c;
    return sx < -50 || sy < -50 || sx > W + 50 || sy > H + 50 ? null : [sx, sy, c];
  }
  function ray(mx, my) {
    const W = glC.width, H = glC.height, a = (2 * mx - W) / H * TAN, b = (1 - 2 * my / H) * TAN;
    return F.map((f, i) => f + R[i] * a + U[i] * b);
  }
  function onGround(d, y) { if (d[1] > -1e-4) return null; const t = (y - eye[1]) / d[1]; return [eye[0] + d[0] * t, t, eye[2] + d[2] * t]; }
  function pick(mx, my) {
    if (!F || !curve) return null;
    const d = ray(mx, my), px = 2 * TAN / glC.height;
    let best = null, bestT = Infinity;
    for (const [n, r] of raised) {   // towers first: they can hide what is behind them
      const x = n.cx + 0.5, z = n.cy + 0.5, far = Math.hypot(x - eye[0], eye[1], z - eye[2]), w = Math.max(0.45, 2.5 * px * far);
      let lo = 0, hi = Infinity;
      [[x - w, x + w], [0, height(n, r)], [z - w, z + w]].forEach(([a, b], i) => {
        const inv = 1 / (d[i] || 1e-9), p = (a - eye[i]) * inv, q = (b - eye[i]) * inv;
        lo = Math.max(lo, Math.min(p, q)); hi = Math.min(hi, Math.max(p, q));
      });
      if (lo <= hi && lo < bestT) { best = n; bestT = lo; }
    }
    const g = onGround(d, IDLE);
    if (g && g[1] < bestT) {
      const x = Math.floor(g[0]), y = Math.floor(g[2]);
      best = x < 0 || y < 0 || x >= gridW || y >= gridH ? null : nodes.get(cellNode[y * gridW + x]) || null;
    }
    return best;
  }

  // ---- scene
  let raised = new Map();          // node -> {v, rgb}: methods standing above their resting height
  let groundFor = null, lastGround = 0, time = 0;
  const rest = (n) => n.seen && opts.trail && n.kind !== 1 ? RAN : IDLE;
  const height = (n, r = raised.get(n)) => rest(n) + (r ? r.v * 0.3 * Math.min(gridW, gridH) : 0);
  const unit = (rgb) => rgb.map(v => v / 255);

  function updateGround() {
    const now = performance.now();
    if (!cellsDirty || (groundFor === curve && now - lastGround < 100)) return;
    cellsDirty = false; lastGround = now;
    gl.bindTexture(gl.TEXTURE_2D, tex.cells);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE, gridC); gl.generateMipmap(gl.TEXTURE_2D);
    gl.bindTexture(gl.TEXTURE_2D, tex.owner);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R32I, gridW, gridH, 0, gl.RED_INTEGER, gl.INT, regionOf);
    const data = []; for (const n of nodes.values()) if (n.placed) data.push(n.cx, n.cy, rest(n), 0, 0, 0, 0);
    fill(mesh.city, data);
    if (groundFor !== curve) {
      if (light) dropSurface(light);
      const k = 512 / Math.max(gridW, gridH); light = surface(Math.ceil(gridW * k), Math.ceil(gridH * k));
    }
    groundFor = curve;
    if (!touched) home();
  }
  function updateHeat(hot, mode, dt) {
    const k = 1 - Math.exp(-dt * 12);
    for (const r of raised.values()) r.to = 0;
    for (const n of hot) {
      let r = raised.get(n); if (!r) raised.set(n, r = { v: 0 });
      r.to = n.v; r.rgb = unit(heatColor(n, mode, n.v));
    }
    const boxes = [], lights = [];
    for (const [n, r] of raised) {
      r.v += (r.to - r.v) * k;
      if (!nodes.has(n.id) || (r.to === 0 && r.v < 0.004)) { raised.delete(n); continue; }
      boxes.push(n.cx, n.cy, height(n, r), ...r.rgb, Math.max(r.v, 0.01));
      lights.push(n.cx + 0.5, 0, n.cy + 0.5, (0.02 + 0.07 * r.v) * gridH, ...r.rgb, 0.9 * r.v);
    }
    fill(mesh.hot, boxes); fill(mesh.light, lights);
  }
  function updateLines() {
    const lines = [], ringData = [], top = (n) => [n.cx + 0.5, height(n), n.cy + 0.5], d = DPR();
    const line = (a, b, rgb, alpha, w, style) => lines.push(...a, ...b, ...unit(rgb), alpha, w * d, style);
    for (const { na, nb, rgb, a, w } of visibleCalls()) line(top(na), top(nb), rgb, a, w * 0.8, 0);
    for (const [a, b] of triggerLinks()) line(top(a), top(b), [230, 215, 255], 0.9, 1.3, 1);
    if (opts.comp) for (const [id, r] of rings) {
      const n = nodes.get(id), age = (clock - r.t) / RINGLIFE; if (!n || !n.placed || age >= 1) continue;
      const size = Math.log1p(r.inf + r.cg), rgb = r.cg > r.inf ? CATS[2].rgb : CATS[1].rgb, [x, y, z] = top(n);
      ringData.push(x, y + 0.3 + age * 2, z, (0.8 + 0.011 * gridH * size) * (0.35 + 0.65 * Math.sqrt(age)), ...unit(rgb), 1.1 * (1 - age));
      line([x, y, z], [x + 0.01, y + (0.02 + 0.035 * size) * gridH, z], rgb, 0.9 * (1 - age), 1.5 + 0.5 * size, 2);
    }
    fill(mesh.ribbon, lines); fill(mesh.ring, ringData);
  }

  const INTS = new Set(["uRing", "uCells", "uLight", "uOwner", "uT", "uB"]);
  function use(p, set) {
    gl.useProgram(p.p);
    for (const k in set) {
      const at = p.u[k], v = set[k]; if (at === undefined) continue;
      if (typeof v === "number") { if (INTS.has(k)) gl.uniform1i(at, v); else gl.uniform1f(at, v); }
      else gl[v.length === 16 ? "uniformMatrix4fv" : `uniform${v.length}fv`](at, ...(v.length === 16 ? [false, v] : [v]));
    }
  }
  function bind(unitNo, t) { gl.activeTexture(gl.TEXTURE0 + unitNo); gl.bindTexture(gl.TEXTURE_2D, t); }
  function full(p, set, to) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, to ? to.f : null); gl.viewport(0, 0, to ? to.w : glC.width, to ? to.h : glC.height);
    use(p, set); gl.bindVertexArray(mesh.none.vao); gl.drawArrays(gl.TRIANGLES, 0, 3);
  }

  function draw(hot, mode, dt) {
    if (lost) return;
    const W = glC.width, H = glC.height;
    if (!curve || !W || !H) { gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.clearColor(0.043, 0.051, 0.063, 1); gl.clear(gl.COLOR_BUFFER_BIT); raised.clear(); return; }
    if (!opts.pause && !still) time = (time + dt) % 1000;
    moveCamera(hot, dt);
    gl.activeTexture(gl.TEXTURE0);
    updateGround(); updateHeat(hot, mode, dt); updateLines(); sizeTargets(W, H);

    const common = { uVP: matrix(W, H), uEye: eye, uPx: 2 * TAN / H, uTime: time, uFog: 2.2 * Math.max(gridW, gridH), uGrid: [gridW, gridH],
      uCells: 0, uLight: 1, uOwner: 2, uRing: 1 };
    gl.disable(gl.DEPTH_TEST); gl.disable(gl.CULL_FACE); gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE); gl.clearColor(0, 0, 0, 1);
    bind(0, tex.cells); bind(1, null); bind(2, tex.owner);
    gl.bindFramebuffer(gl.FRAMEBUFFER, light.f); gl.viewport(0, 0, light.w, light.h); gl.clear(gl.COLOR_BUFFER_BIT);
    const plan = new Float32Array(16); plan[0] = 2 / gridW; plan[9] = 2 / gridH; plan[12] = plan[13] = -1; plan[15] = 1;
    use(P.disc, { ...common, uVP: plan, uPx: 0, uRing: 0 }); drawMesh(mesh.light, gl.TRIANGLE_STRIP);
    bind(1, light.t);

    gl.bindFramebuffer(gl.FRAMEBUFFER, target.ms); gl.viewport(0, 0, W, H);
    gl.disable(gl.BLEND); gl.depthMask(true); gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    use(P.sky, { uF: F, uR: R.map(v => v * TAN * W / H), uU: U.map(v => v * TAN) }); gl.bindVertexArray(mesh.none.vao); gl.drawArrays(gl.TRIANGLES, 0, 3);
    gl.enable(gl.DEPTH_TEST);
    use(P.ground, common); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    use(P.box, common); drawMesh(mesh.city); drawMesh(mesh.hot);
    gl.enable(gl.BLEND); gl.depthMask(false);
    use(P.disc, common); drawMesh(mesh.ring, gl.TRIANGLE_STRIP);
    use(P.ribbon, common); drawMesh(mesh.ribbon, gl.TRIANGLE_STRIP);
    gl.bindFramebuffer(gl.READ_FRAMEBUFFER, target.ms); gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, target.scene.f);
    gl.blitFramebuffer(0, 0, W, H, 0, 0, W, H, gl.COLOR_BUFFER_BIT, gl.NEAREST);

    // Glow: shrink the bright parts step by step, then add each size back into the next larger one.
    gl.disable(gl.DEPTH_TEST); gl.disable(gl.BLEND); gl.activeTexture(gl.TEXTURE0);
    let from = target.scene;
    for (const m of target.mips) { bind(0, from.t); full(P.down, { uT: 0, uS: [0.5 / m.w, 0.5 / m.h], uCut: from === target.scene ? 0.5 : 0 }, m); from = m; }
    gl.enable(gl.BLEND);
    for (let i = target.mips.length - 1; i > 0; i--) { const m = target.mips[i]; bind(0, m.t); full(P.up, { uT: 0, uS: [1 / m.w, 1 / m.h] }, target.mips[i - 1]); }
    gl.disable(gl.BLEND);
    bind(0, target.scene.t); bind(1, target.mips[0].t); full(P.final, { uT: 0, uB: 1 }, null);

    drawOverlay(hot);
    if (mouse && moving && !drag) showTip(mouse);
  }

  // Names go on the flat canvas above the scene: modules and files on the ground, and the hottest methods on their towers.
  function drawOverlay(hot) {
    const d = DPR();
    drawLabels((x, y) => project(x + 0.5, RAN, y + 0.5));
    drawThreads((t) => {
      const to = height(t.at); t.h = t.h === undefined ? to : t.h + (to - t.h) * 0.2;
      return project(t.x + 0.5, t.h, t.y + 0.5);
    });
    const tagged = new Set(opts.threads ? [...threads.values()].map(t => t.at) : []);
    const named = [...hot].sort((a, b) => b.v - a.v).slice(0, 6).filter(n => n.v > 0.35);
    for (const n of new Set([hover, pinned, ...named])) {
      if (!n || !n.placed) continue;
      const q = project(n.cx + 0.5, height(n), n.cy + 0.5); if (!q) continue;
      const marked = n === hover || n === pinned, up = (marked ? 26 : 10) * d + (tagged.has(n) ? 16 * d : 0);
      if (marked) {
        hctx.strokeStyle = n === pinned ? "#fff" : "#ffffffaa"; hctx.lineWidth = 1.5 * d;
        hctx.beginPath(); hctx.moveTo(q[0], q[1]); hctx.lineTo(q[0], q[1] - up + 8 * d); hctx.stroke();
      }
      label(n.name.length > 40 ? n.name.slice(0, 39) + "…" : n.name, q[0], q[1] - up, 11 * d, marked ? "#fff" : css(heatColor(n, opts.mode, n.v).map(v => v + (255 - v) * 0.4)));
    }
  }

  return { start, draw, pick, orbit, zoom, key, flyTo, home, follow, following: () => auto, releaseKeys: () => held.clear() };
})();
