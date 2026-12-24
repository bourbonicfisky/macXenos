// Makes the stars already painted in a sky picture twinkle: finds each one,
// then covers it with the sky around it or lights it up, in place. The stars
// are found once; from then on the GPU alone works out how bright each is.
import { widest } from "macxenos";
import { randomFrom, surface } from "./webgl";

type Star = {
  x: number; y: number; sky: number[]; power: number; warm: boolean;
  rate: number; phase: number; depth: number; flares: boolean;
};

// Finer than the picture, where the Mac can, so flares stay sharp when it
// fills a big screen.
const FINEST = 1.5, MOST = 1400;

const vertex = `
attribute vec4 star; // Where in the picture, how fast, and where in its beat.
attribute vec4 sky;  // What is behind it, and whether anything is.
attribute vec4 look; // Power, warmth, how far it dims, and whether it flares.
uniform float time, scale; uniform vec2 size;
varying vec4 behind; varying vec3 tint; varying float level, flash, across, reach, span;
void main() {
  float beat = .6 * sin(time * star.z + star.w) + .4 * sin(time * star.z * 1.73 + star.w * 2.1);
  level = beat * look.z;
  behind = sky;
  tint = mix(vec3(.804, .910, 1.), vec3(1., .886, .769), look.y);
  // Now and then one flashes.
  flash = look.w * pow(max(0., sin(time * star.z * .31 + star.w * 3.)), 14.) * max(0., level);
  if (flash < .03) flash = 0.;
  reach = (5. + 9. * look.x) * scale * (.7 + .5 * level);
  span = flash > 0. ? (16. + 26. * look.x) * scale * (.6 + .4 * flash) : 0.;
  across = level < 0. ? 4.6 * scale + 2. : max(reach, span);
  if (level < 0. && sky.a < .5) across = 0.;
  level *= level < 0. ? 1.15 : .45 + .55 * look.x;
  gl_PointSize = across;
  vec2 at = star.xy / size * 2. - 1.;
  gl_Position = across > 0. ? vec4(at.x, -at.y, 0., 1.) : vec4(2., 2., 2., 1.);
}`;

const fragment = `
precision highp float;
uniform float scale;
varying vec4 behind; varying vec3 tint; varying float level, flash, across, reach, span;
// A bright point in a faint wide glow; \`d\` runs from 0 to 1 at its rim.
float glow(float d) {
  return d < .10 ? mix(1., .85, d / .10) : d < .22 ? mix(.85, .24, (d - .10) / .12) :
    d < .5 ? mix(.24, .06, (d - .22) / .28) : mix(.06, 0., min(1., (d - .5) / .5));
}
void main() {
  vec2 p = (gl_PointCoord - .5) * across;
  if (level < 0.) {
    float a = min(1., -level) * clamp(2.3 * scale + .5 - length(p), 0., 1.);
    gl_FragColor = vec4(behind.rgb * a, a);
    return;
  }
  float a = level * glow(length(p) / reach * 2.);
  vec4 color = vec4(tint * a, a);
  if (flash > 0.) {
    vec2 q = p / span * 2.;
    float one = glow(length(q * vec2(1., 16.))), two = glow(length(q * vec2(16., 1.)));
    float ray = min(1., flash * 1.3) * (one + two - one * two);
    color = vec4(.882, .945, 1., 1.) * ray + color * (1. - ray);
  }
  gl_FragColor = color;
}`;

function find(image: HTMLImageElement) {
  const { naturalWidth: width, naturalHeight: height } = image;
  const page = document.createElement("canvas");
  page.width = width;
  page.height = height;
  const ctx = page.getContext("2d", { willReadFrequently: true });
  if (!ctx || !width) return;
  ctx.drawImage(image, 0, 0);
  const { data } = ctx.getImageData(0, 0, width, height);
  const light = new Float32Array(width * height);
  for (let i = 0; i < light.length; i++) {
    light[i] = (data[i * 4] * .3 + data[i * 4 + 1] * .5 + data[i * 4 + 2] * .2) * data[i * 4 + 3] / 255;
  }
  // WebKit sometimes calls a picture ready and then draws nothing.
  if (!light.some(Boolean)) return;
  const ring: number[] = [];
  for (let i = 0; i < 12; i++) {
    ring.push(Math.round(4.5 * Math.sin(i / 6 * Math.PI)) * width + Math.round(4.5 * Math.cos(i / 6 * Math.PI)));
  }
  const random = randomFrom(1010);
  const stars: Star[] = [];
  for (let y = 5; y < height - 5; y++) for (let x = 5; x < width - 5; x++) {
    const at = y * width + x, l = light[at];
    if (l < 34 || l < light[at - 1] || l <= light[at + 1] || l < light[at - width] || l <= light[at + width] ||
      l < light[at - width - 1] || l < light[at - width + 1] || l <= light[at + width - 1] || l <= light[at + width + 1]) continue;
    let low = 255, high = 0, sum = 0;
    for (const step of ring) {
      const near = light[at + step];
      low = Math.min(low, near); high = Math.max(high, near); sum += near;
    }
    // A point on an even sky, not a bright thread of nebula.
    const over = l - sum / 12;
    if (over < 24 || high - low > over * .8) continue;
    const color = [0, 0, 0, 0];
    for (const step of ring) for (let k = 0; k < 4; k++) color[k] += data[(at + step) * 4 + k] / 12;
    stars.push({
      x: x + .5, y: y + .5, power: Math.min(1, over / 130),
      // Where the picture is see-through there is no sky to cover the star with.
      sky: [...color.slice(0, 3).map(c => c / 255), Number(color[3] > 250)],
      warm: data[at * 4] > data[at * 4 + 2],
      rate: 1.3 + 3.2 * random(), phase: random() * 40,
      // A third hold steady, as stars high in a clear sky do.
      depth: random() < .33 ? 0 : .5 + .5 * random(), flares: random() < .3
    });
  }
  return stars.sort((a, b) => b.power - a.power).slice(0, MOST);
}

/** `canvas` lies exactly over `image`. Without WebGL the painted stars stay as they are. */
export function twinkle(canvas: HTMLCanvasElement, image: HTMLImageElement) {
  let last = 0, gone = false, again = 0, tries = 0;
  let pass: ReturnType<typeof surface>, draw: ((seconds: number) => void) | undefined;
  const start = () => {
    if (gone) return;
    const stars = find(image);
    if (!stars) {
      if (++tries < 20) again = window.setTimeout(start, 50 * tries);
      return;
    }
    canvas.dataset.stars = String(stars.length);
    const { naturalWidth: width, naturalHeight: height } = image, scale = Math.min(FINEST, widest("sky") / width);
    canvas.width = Math.round(width * scale);
    canvas.height = Math.round(height * scale);
    pass = surface(canvas, "stars", vertex, fragment, { antialias: false, depth: false });
    if (!pass) return;
    const { gl } = pass, time = pass.at("time"), moving = stars.filter(star => star.depth);
    pass.vertices(new Float32Array(moving.flatMap(({ x, y, sky, power, warm, rate, phase, depth, flares }) =>
      [x, y, rate, phase, ...sky, power, Number(warm), depth, Number(flares)])), [["star", 4], ["sky", 4], ["look", 4]]);
    gl.viewport(0, 0, canvas.width, canvas.height);
    gl.uniform1f(pass.at("scale"), scale);
    gl.uniform2f(pass.at("size"), width, height);
    gl.enable(gl.BLEND);
    gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    draw = seconds => {
      gl.clear(gl.COLOR_BUFFER_BIT);
      gl.uniform1f(time, seconds);
      gl.drawArrays(gl.POINTS, 0, moving.length);
    };
    draw(last);
  };
  void image.decode().then(start, () => { /* No picture, no stars. */ });
  return {
    draw(seconds: number) { last = seconds; draw?.(seconds); },
    dispose() { gone = true; clearTimeout(again); pass?.dispose(); }
  };
}
