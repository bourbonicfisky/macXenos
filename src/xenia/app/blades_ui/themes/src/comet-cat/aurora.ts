// Curtains of light: each hangs from a slowly folding lower edge, in fine rays
// that brighten and fade as ripples of light run along it.
const vertex = `attribute vec2 position; varying vec2 at;
void main() { at = position * .5 + .5; gl_Position = vec4(position, 0., 1.); }`;

const fragment = `
precision highp float;
varying vec2 at;
uniform float time;
float hash(float n) { return fract(sin(mod(n, 991.) * 12.9898) * 43758.5453); }
float noise(float x) { float i = floor(x), f = fract(x); return mix(hash(i), hash(i + 1.), f * f * (3. - 2. * f)); }
void main() {
  vec3 sum = vec3(0.);
  for (int i = 0; i < 3; i++) {
    float n = float(i), t = time * (.75 + .18 * n) + n * 37.;
    float x = at.x * 1.7 + n * 3.1;
    // The edge sways, and small folds travel along it.
    float sway = .115 * sin(x * 2.1 + t * .17) + .055 * sin(x * 4.7 - t * .26 + n) + .020 * sin(x * 11. + t * .55 + 2. * sin(x * 3. - t * .2));
    float up = at.y - (.20 + .13 * n + sway);
    // Rays spread as they rise, and crowd together where the curtain turns.
    float s = x + (at.x - .5) * up * -.34 + .085 * sin(x * 5.3 - t * .31 + n * 2.) + .03 * sin(x * 13. + t * .43);
    float ray = .48 * noise(s * 26. + t * .22) + .32 * noise(s * 61. - t * .47) + .20 * noise(s * 140. + t * .9);
    ray = .16 + 1.5 * ray * ray;
    // Light runs along the curtain; a quicker glimmer rides on it.
    float run = .30 + .95 * smoothstep(.22, .82, noise(x * 2.3 - t * .33));
    float glimmer = .80 + .40 * noise(s * 19. - t * 2.1) * noise(x * 7. + t * 1.3 + 9.);
    float tall = .15 + .17 * noise(s * 9. + t * .30) + .10 * noise(s * 38. - t * .6);
    float body = smoothstep(-.022, .030, up) * exp(-max(0., up) / tall);
    float hem = smoothstep(-.022, .012, up) * exp(-max(0., up) / .035);
    float high = clamp(up / .52, 0., 1.);
    vec3 color = mix(vec3(.16, 1., .52), vec3(.10, .74, .86), smoothstep(.05, .42, high));
    color = mix(color, vec3(.60, .34, .98), smoothstep(.34, .95, high));
    color = color * body * ray + vec3(.42, 1., .66) * hem * (.10 + .26 * ray);
    sum += color * run * glimmer * (1. - .24 * n);
  }
  sum *= smoothstep(0., .20, at.x) * smoothstep(1., .74, at.x) * smoothstep(1., .72, at.y) * smoothstep(0., .06, at.y);
  sum = 1. - exp(-sum * 1.25);
  gl_FragColor = vec4(sum, max(sum.r, max(sum.g, sum.b)));
}`;

export function aurora(canvas: HTMLCanvasElement) {
  // Without WebGL the layer keeps its own still picture.
  const gl = canvas.getContext("webgl", { alpha: true, antialias: false, depth: false });
  if (!gl) return;
  const program = gl.createProgram()!;
  for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]] as const) {
    const shader = gl.createShader(type)!;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    if (!gl.isContextLost()) console.warn("aurora", gl.getProgramInfoLog(program));
    return;
  }
  gl.useProgram(program);
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
  const position = gl.getAttribLocation(program, "position"), time = gl.getUniformLocation(program, "time");
  gl.enableVertexAttribArray(position);
  gl.vertexAttribPointer(position, 2, gl.FLOAT, false, 0, 0);
  return {
    draw(seconds: number) {
      gl.viewport(0, 0, canvas.width, canvas.height);
      gl.uniform1f(time, seconds + 12);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    },
    dispose() {
      // React's development double-mount hands the same context straight back.
      setTimeout(() => {
        if (!canvas.isConnected) gl.getExtension("WEBGL_lose_context")?.loseContext();
      });
    }
  };
}
