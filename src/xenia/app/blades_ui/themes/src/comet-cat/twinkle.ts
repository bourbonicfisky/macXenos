// Makes the stars already painted in a sky picture twinkle: finds each one,
// then covers it with the sky around it or lights it up, in place.

type Star = {
  x: number; y: number; sky: string; power: number; warm: boolean;
  rate: number; phase: number; depth: number; flares: boolean;
};

// Finer than the picture, so flares stay sharp when it fills a big screen.
const SCALE = 1.5, MOST = 1400;

function find(image: HTMLImageElement) {
  const { naturalWidth: width, naturalHeight: height } = image;
  const page = document.createElement("canvas");
  page.width = width;
  page.height = height;
  const ctx = page.getContext("2d", { willReadFrequently: true });
  if (!ctx || !width) return [];
  ctx.drawImage(image, 0, 0);
  const { data } = ctx.getImageData(0, 0, width, height);
  const light = new Float32Array(width * height);
  for (let i = 0; i < light.length; i++) {
    light[i] = (data[i * 4] * .3 + data[i * 4 + 1] * .5 + data[i * 4 + 2] * .2) * data[i * 4 + 3] / 255;
  }
  const ring: number[] = [];
  for (let i = 0; i < 12; i++) {
    ring.push(Math.round(4.5 * Math.sin(i / 6 * Math.PI)) * width + Math.round(4.5 * Math.cos(i / 6 * Math.PI)));
  }
  let seed = 1010;
  const random = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed / 4294967296;
  };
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
      sky: color[3] > 250 ? `rgb(${color.slice(0, 3).map(Math.round).join()})` : "",
      warm: data[at * 4] > data[at * 4 + 2],
      rate: 1.3 + 3.2 * random(), phase: random() * 40,
      // A third hold steady, as stars high in a clear sky do.
      depth: random() < .33 ? 0 : .5 + .5 * random(), flares: random() < .3
    });
  }
  return stars.sort((a, b) => b.power - a.power).slice(0, MOST);
}

function glow(color: string, cross: boolean) {
  const canvas = document.createElement("canvas");
  const size = canvas.width = canvas.height = 64, ctx = canvas.getContext("2d")!;
  const light = ctx.createRadialGradient(32, 32, 0, 32, 32, 32);
  for (const [at, alpha] of [[0, 1], [.10, .85], [.22, .24], [.5, .06], [1, 0]]) light.addColorStop(at, `rgba(${color},${alpha})`);
  ctx.fillStyle = light;
  if (!cross) ctx.fillRect(0, 0, size, size);
  else for (const turn of [0, Math.PI / 2]) {
    ctx.setTransform(1, 0, 0, 1, 32, 32);
    ctx.rotate(turn);
    ctx.scale(1, .05);
    ctx.translate(-32, -32);
    ctx.fillRect(0, 0, size, size);
  }
  return canvas;
}

/** `canvas` lies exactly over `image`. */
export function twinkle(canvas: HTMLCanvasElement, image: HTMLImageElement) {
  const ctx = canvas.getContext("2d");
  if (!ctx) return;
  let stars: Star[] = [], last = 0, gone = false;
  const cool = glow("205,232,255", false), warm = glow("255,226,196", false), cross = glow("225,241,255", true);
  function draw(t: number) {
    last = t;
    if (!stars.length) return;
    ctx!.clearRect(0, 0, canvas.width, canvas.height);
    for (const star of stars) {
      if (!star.depth) continue;
      const x = star.x * SCALE, y = star.y * SCALE;
      const beat = .6 * Math.sin(t * star.rate + star.phase) + .4 * Math.sin(t * star.rate * 1.73 + star.phase * 2.1);
      const level = beat * star.depth;
      if (level < 0) {
        if (!star.sky) continue;
        ctx!.globalAlpha = Math.min(1, -level * 1.15);
        ctx!.fillStyle = star.sky;
        ctx!.beginPath();
        ctx!.arc(x, y, 2.3 * SCALE, 0, 7);
        ctx!.fill();
        continue;
      }
      const reach = (5 + 9 * star.power) * SCALE * (.7 + .5 * level);
      ctx!.globalAlpha = level * (.45 + .55 * star.power);
      ctx!.drawImage(star.warm ? warm : cool, x - reach / 2, y - reach / 2, reach, reach);
      if (!star.flares) continue;
      // Now and then one flashes.
      const flash = Math.pow(Math.max(0, Math.sin(t * star.rate * .31 + star.phase * 3)), 14) * level;
      if (flash < .03) continue;
      const span = (16 + 26 * star.power) * SCALE * (.6 + .4 * flash);
      ctx!.globalAlpha = Math.min(1, flash * 1.3);
      ctx!.drawImage(cross, x - span / 2, y - span / 2, span, span);
    }
    ctx!.globalAlpha = 1;
  }
  void image.decode().then(() => {
    if (gone) return;
    canvas.width = Math.round(image.naturalWidth * SCALE);
    canvas.height = Math.round(image.naturalHeight * SCALE);
    stars = find(image);
    canvas.dataset.stars = String(stars.length);
    draw(last);
  }, () => { /* No picture, no stars. */ });
  return { draw, dispose() { gone = true; } };
}
