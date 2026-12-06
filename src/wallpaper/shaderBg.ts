import type { WallpaperPreset } from '../shared/types';

const VERT_SRC = `#version 300 es
in vec2 a_pos;
out vec2 v_uv;
void main() {
  v_uv = a_pos * 0.5 + 0.5;
  gl_Position = vec4(a_pos, 0.0, 1.0);
}
`;

// Mode 0: Nebula (Domain-warped cosmic fluid + stars)
// Mode 1: Liquid (Apple-style flowing iridescent silk ribbons)
// Mode 2: Horizon (3D perspective synthwave grid + volumetric sky)
// Mode 3: Blackhole (Interstellar glowing gravitational accretion disk)
// Mode 4: Prism (Holographic XDR glass caustics)
// Mode 5: Tunnel (Hyper-speed 3D neon plasma warp tunnel)
const FRAG_SRC = `#version 300 es
precision highp float;

in vec2 v_uv;
out vec4 outColor;

uniform vec2 u_res;
uniform float u_time;
uniform float u_bass;
uniform float u_mid;
uniform float u_treble;
uniform float u_beat;
uniform float u_glow;
uniform int u_mode;

float hash(vec2 p) {
  p = fract(p * vec2(123.34, 456.21));
  p += dot(p, p + 45.32);
  return fract(p.x * p.y);
}

float noise(vec2 p) {
  vec2 i = floor(p);
  vec2 f = fract(p);
  vec2 u = f * f * (3.0 - 2.0 * f);
  return mix(
    mix(hash(i + vec2(0.0, 0.0)), hash(i + vec2(1.0, 0.0)), u.x),
    mix(hash(i + vec2(0.0, 1.0)), hash(i + vec2(1.0, 1.0)), u.x),
    u.y
  );
}

float fbm(vec2 p) {
  float v = 0.0;
  float a = 0.5;
  mat2 rot = mat2(0.8, 0.6, -0.6, 0.8);
  for (int i = 0; i < 5; i++) {
    v += a * noise(p);
    p = rot * p * 2.04 + vec2(1.7, 9.2);
    a *= 0.5;
  }
  return v;
}

vec3 renderNebula(vec2 uv) {
  vec2 p = (uv - 0.5) * vec2(u_res.x / u_res.y, 1.0);
  float t = u_time * 0.14;
  float r = length(p);

  vec2 q = vec2(
    fbm(p * 1.6 + vec2(t, -t * 0.6)),
    fbm(p * 1.6 + vec2(-t * 0.7, t * 0.9) + 4.2)
  );
  float f = fbm(p * 2.1 + q * (1.8 + u_bass * 0.65 * u_glow) + vec2(t * 0.3));

  vec3 cDeep = vec3(0.015, 0.025, 0.065);
  vec3 cCyan = vec3(0.08, 0.68, 0.86);
  vec3 cViolet = vec3(0.48, 0.18, 0.88);
  vec3 cMagenta = vec3(0.92, 0.25, 0.58);

  vec3 col = mix(cDeep, cViolet, smoothstep(0.18, 0.72, f));
  col = mix(col, cCyan, smoothstep(0.35, 0.85, q.x) * 0.75);
  col = mix(col, cMagenta, smoothstep(0.45, 0.92, q.y) * (0.35 + u_mid * 0.45));

  float core = exp(-r * (2.6 - u_bass * 0.8 * u_glow));
  col += (cCyan * 0.45 + cViolet * 0.55) * core * (0.28 + (u_bass * 0.65 + u_beat * 0.55) * u_glow);

  vec2 starGrid = floor(uv * vec2(220.0, 140.0));
  float starRnd = hash(starGrid);
  if (starRnd > 0.992) {
    vec2 cellUv = fract(uv * vec2(220.0, 140.0)) - 0.5;
    float d = length(cellUv);
    float twinkle = 0.55 + 0.45 * sin(u_time * (2.0 + starRnd * 5.0) + starRnd * 40.0);
    col += vec3(0.85, 0.94, 1.0) * smoothstep(0.24, 0.0, d) * twinkle * (0.7 + u_treble * 0.6);
  }

  col *= 1.0 - smoothstep(0.55, 1.35, r) * 0.45;
  return col;
}

vec3 renderLiquid(vec2 uv) {
  vec2 p = (uv - 0.5) * vec2(u_res.x / u_res.y, 1.0);
  float t = u_time * 0.35;

  vec3 col = mix(vec3(0.02, 0.025, 0.055), vec3(0.05, 0.03, 0.11), uv.y);

  for (int i = 0; i < 5; i++) {
    float fi = float(i);
    float speed = 0.55 + fi * 0.18;
    float freq = 1.8 + fi * 0.55;
    float amp = (0.14 + 0.04 * fi) * (1.0 + (u_bass * 0.55 + u_beat * 0.35) * u_glow);
    float yOff = -0.18 + fi * 0.095;

    float wave = sin(p.x * freq + t * speed + fi * 1.3) * amp
               + cos(p.x * freq * 1.7 - t * speed * 0.8) * amp * 0.45;
    float dist = abs(p.y - yOff - wave);
    float glowBand = 0.018 / (dist + 0.016);
    float sharpCore = smoothstep(0.025, 0.0, dist);

    vec3 ribbonCol = 0.5 + 0.5 * cos(vec3(0.0, 1.8, 3.6) + fi * 0.85 + p.x * 0.9 + t * 0.4);
    col += ribbonCol * (glowBand * 0.13 + sharpCore * 0.28) * (0.72 + u_mid * 0.5 + u_beat * 0.35 * u_glow);
  }

  float bloom = exp(-length(p * vec2(0.8, 1.4)) * 1.9);
  col += vec3(0.18, 0.45, 0.85) * bloom * (0.14 + u_bass * 0.25 * u_glow);
  return col;
}

vec3 renderHorizon(vec2 uv) {
  float horizon = 0.44;
  vec3 col = vec3(0.012, 0.016, 0.04);

  if (uv.y >= horizon) {
    float sy = (uv.y - horizon) / (1.0 - horizon);
    vec3 skyTop = vec3(0.015, 0.02, 0.065);
    vec3 skyMid = vec3(0.09, 0.06, 0.24);
    vec3 skyLow = vec3(0.28, 0.14, 0.42);
    col = mix(skyLow, skyMid, smoothstep(0.0, 0.38, sy));
    col = mix(col, skyTop, smoothstep(0.32, 1.0, sy));

    vec2 sunPos = vec2(0.5, horizon + 0.07);
    vec2 dp = (uv - sunPos) * vec2(u_res.x / u_res.y, 1.0);
    float sd = length(dp);
    float sunGlow = exp(-sd * (3.6 - u_bass * 0.9 * u_glow));
    col += vec3(0.32, 0.82, 0.98) * sunGlow * (0.36 + (u_bass * 0.5 + u_beat * 0.45) * u_glow);
    col += vec3(0.95, 0.38, 0.72) * exp(-sd * 7.5) * (0.32 + u_beat * 0.4 * u_glow);

    float c = fbm(vec2(uv.x * 3.5 + u_time * 0.03, sy * 4.0));
    col += vec3(0.18, 0.22, 0.45) * smoothstep(0.45, 0.82, c) * (1.0 - sy) * 0.32;
  } else {
    float depth = max(0.008, horizon - uv.y);
    float z = 0.26 / depth;
    float x = (uv.x - 0.5) * (u_res.x / u_res.y) * z;

    float zScroll = z + u_time * 1.45;
    vec2 grid = abs(fract(vec2(x * 1.25, zScroll * 0.85) - 0.5) - 0.5) / fwidth(vec2(x * 1.25, zScroll * 0.85));
    float line = 1.0 - min(min(grid.x, grid.y), 1.0);
    float fade = exp(-depth * 4.2) * smoothstep(0.008, 0.06, depth);

    vec3 floorBase = mix(vec3(0.08, 0.04, 0.18), vec3(0.01, 0.015, 0.035), smoothstep(0.0, 0.35, depth));
    vec3 gridCol = mix(vec3(0.18, 0.92, 0.96), vec3(0.75, 0.32, 0.98), clamp(abs(x) * 0.22, 0.0, 1.0));
    col = floorBase + gridCol * line * fade * (0.62 + (u_bass * 0.65 + u_beat * 0.5) * u_glow);

    float refl = exp(-abs(uv.x - 0.5) * 4.5) * exp(-depth * 7.0);
    col += vec3(0.35, 0.78, 1.0) * refl * (0.32 + u_bass * 0.4 * u_glow);
  }

  float seam = exp(-abs(uv.y - horizon) * 140.0);
  col += vec3(0.55, 0.92, 1.0) * seam * (0.55 + u_beat * 0.65 * u_glow);
  return col;
}

vec3 renderBlackhole(vec2 uv) {
  vec2 p = (uv - 0.5) * vec2(u_res.x / u_res.y, 1.0);
  float r = length(p);
  float ang = atan(p.y, p.x);
  float t = u_time * 0.45;

  // Gravitational swirl
  float swirl = ang + 1.8 / (r + 0.12) - t;
  float plasma = fbm(vec2(r * 6.5 - t * 0.6, swirl * 2.2));
  float ringRadius = 0.22 + u_bass * 0.03 * u_glow;

  // Relativistic accretion halo
  float halo = exp(-abs(r - ringRadius) * 13.0) * (0.85 + plasma * 1.15);
  float outerDisk = exp(-abs(p.y * 4.2 + sin(p.x * 3.0) * 0.05) * 5.0) * exp(-r * 2.2) * (0.6 + plasma);

  vec3 col = vec3(0.008, 0.01, 0.022);
  vec3 gold = vec3(1.0, 0.62, 0.22);
  vec3 ember = vec3(0.95, 0.26, 0.18);
  vec3 blueRim = vec3(0.35, 0.72, 1.0);

  col += mix(ember, gold, plasma) * halo * (0.95 + (u_bass * 0.8 + u_beat * 0.7) * u_glow);
  col += mix(gold, vec3(1.0, 0.92, 0.78), 0.4) * outerDisk * (0.65 + u_mid * 0.5);
  col += blueRim * exp(-abs(r - ringRadius * 0.92) * 32.0) * (0.55 + u_beat * 0.8 * u_glow);

  // Event horizon shadow
  float shadow = smoothstep(ringRadius * 0.72, ringRadius * 0.88, r);
  col *= shadow;

  // Deep space stars outside gravity well
  vec2 sg = floor(uv * vec2(200.0, 120.0));
  float sr = hash(sg);
  if (sr > 0.992 && r > ringRadius * 1.25) {
    vec2 cu = fract(uv * vec2(200.0, 120.0)) - 0.5;
    col += vec3(0.85, 0.92, 1.0) * smoothstep(0.22, 0.0, length(cu)) * 0.7;
  }
  return col;
}

vec3 renderPrism(vec2 uv) {
  vec2 p = (uv - 0.5) * vec2(u_res.x / u_res.y, 1.0);
  float t = u_time * 0.28;

  vec2 z = p * 2.4;
  float v = 0.0;
  for (int i = 0; i < 4; i++) {
    z = vec2(
      sin(z.y * 1.4 + t + float(i) * 1.1),
      cos(z.x * 1.4 - t * 0.85 + float(i) * 0.9)
    ) + p * (1.1 + u_bass * 0.25 * u_glow);
    v += exp(-abs(z.x * z.y) * 5.0);
  }
  v *= 0.28;

  vec3 base = vec3(0.015, 0.018, 0.036);
  vec3 prismCol = 0.5 + 0.5 * cos(vec3(0.0, 2.0, 4.0) + v * 3.2 + t * 0.6 + p.x * 1.4 + u_treble * 1.2);
  vec3 col = base + prismCol * pow(v, 1.45) * (0.85 + (u_mid * 0.55 + u_beat * 0.55) * u_glow);
  col *= 1.0 - smoothstep(0.55, 1.35, length(p)) * 0.42;
  return col;
}

vec3 renderTunnel(vec2 uv) {
  vec2 p = (uv - 0.5) * vec2(u_res.x / u_res.y, 1.0);
  float r = max(0.03, length(p));
  float ang = atan(p.y, p.x);
  float t = u_time * (1.25 + u_bass * 0.45 * u_glow);

  // Polar warp tunnel coordinates
  float depth = 0.55 / r + t;
  float rings = smoothstep(0.92, 1.0, sin(depth * 5.2));
  float spokes = smoothstep(0.95, 1.0, cos(ang * 12.0 + depth * 0.4));
  float grid = max(rings, spokes * 0.75);

  float plasma = fbm(vec2(ang * 2.5, depth * 0.45));
  vec3 c1 = vec3(0.08, 0.88, 0.98);
  vec3 c2 = vec3(0.62, 0.24, 0.98);
  vec3 c3 = vec3(0.98, 0.25, 0.62);

  vec3 wallCol = mix(c1, c2, plasma);
  wallCol = mix(wallCol, c3, smoothstep(0.5, 1.0, sin(depth * 0.5) * 0.5 + 0.5) * 0.45);

  float depthFade = smoothstep(0.03, 0.45, r);
  vec3 col = vec3(0.01, 0.014, 0.032) + wallCol * (0.14 + grid * 0.95) * depthFade * (0.78 + (u_bass * 0.6 + u_beat * 0.5) * u_glow);
  // Central warp light
  col += vec3(0.65, 0.92, 1.0) * exp(-r * 8.5) * (0.55 + u_beat * 0.7 * u_glow);
  return col;
}

void main() {
  vec3 color;
  if (u_mode == 0) {
    color = renderNebula(v_uv);
  } else if (u_mode == 1) {
    color = renderLiquid(v_uv);
  } else if (u_mode == 2) {
    color = renderHorizon(v_uv);
  } else if (u_mode == 3) {
    color = renderBlackhole(v_uv);
  } else if (u_mode == 4) {
    color = renderPrism(v_uv);
  } else {
    color = renderTunnel(v_uv);
  }
  color = color / (1.0 + color * 0.35);
  outColor = vec4(color, 1.0);
}
`;

export class WebGLShaderBackground {
  private gl: WebGL2RenderingContext | null = null;
  private program: WebGLProgram | null = null;
  private vao: WebGLVertexArrayObject | null = null;
  private uniforms: Record<string, WebGLUniformLocation | null> = {};

  constructor(canvas: HTMLCanvasElement) {
    const gl = canvas.getContext('webgl2', {
      alpha: true,
      antialias: false,
      depth: false,
      stencil: false,
      powerPreference: 'high-performance',
    });
    if (!gl) return;
    this.gl = gl;
    this.initPipeline(gl);
  }

  private compile(gl: WebGL2RenderingContext, type: number, src: string): WebGLShader | null {
    const shader = gl.createShader(type);
    if (!shader) return null;
    gl.shaderSource(shader, src);
    gl.compileShader(shader);
    if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) {
      console.error('Shader compile error:', gl.getShaderInfoLog(shader));
      gl.deleteShader(shader);
      return null;
    }
    return shader;
  }

  private initPipeline(gl: WebGL2RenderingContext) {
    const vs = this.compile(gl, gl.VERTEX_SHADER, VERT_SRC);
    const fs = this.compile(gl, gl.FRAGMENT_SHADER, FRAG_SRC);
    if (!vs || !fs) return;

    const prog = gl.createProgram()!;
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      console.error('Shader link error:', gl.getProgramInfoLog(prog));
      return;
    }
    this.program = prog;

    const vao = gl.createVertexArray();
    gl.bindVertexArray(vao);
    const buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(
      gl.ARRAY_BUFFER,
      new Float32Array([-1, -1, 1, -1, -1, 1, -1, 1, 1, -1, 1, 1]),
      gl.STATIC_DRAW,
    );
    const loc = gl.getAttribLocation(prog, 'a_pos');
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    gl.bindVertexArray(null);
    this.vao = vao;

    for (const name of ['u_res', 'u_time', 'u_bass', 'u_mid', 'u_treble', 'u_beat', 'u_glow', 'u_mode']) {
      this.uniforms[name] = gl.getUniformLocation(prog, name);
    }
  }

  public render(
    preset: WallpaperPreset,
    timeSec: number,
    bass: number,
    mid: number,
    treble: number,
    beat: number,
    glow: number,
  ) {
    const gl = this.gl;
    if (!gl || !this.program || !this.vao) return;

    const w = gl.canvas.width;
    const h = gl.canvas.height;
    gl.viewport(0, 0, w, h);

    if (preset === 'transparent' || preset === 'custom') {
      gl.clearColor(0, 0, 0, 0);
      gl.clear(gl.COLOR_BUFFER_BIT);
      return;
    }

    const modeMap: Record<string, number> = {
      alpine: 0,
      amber: 1,
      aurora: 2,
      blackhole: 3,
      prism: 4,
      tunnel: 5,
    };
    const mode = modeMap[preset] ?? 0;

    gl.useProgram(this.program);
    gl.bindVertexArray(this.vao);
    gl.uniform2f(this.uniforms.u_res, w, h);
    gl.uniform1f(this.uniforms.u_time, timeSec);
    gl.uniform1f(this.uniforms.u_bass, bass);
    gl.uniform1f(this.uniforms.u_mid, mid);
    gl.uniform1f(this.uniforms.u_treble, treble);
    gl.uniform1f(this.uniforms.u_beat, beat);
    gl.uniform1f(this.uniforms.u_glow, glow);
    gl.uniform1i(this.uniforms.u_mode, mode);

    gl.drawArrays(gl.TRIANGLES, 0, 6);
    gl.bindVertexArray(null);
  }
}
