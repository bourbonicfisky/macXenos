// The scene's pictures, back to front, with the paths they drift along.
import galaxy from "./art/galaxy.webp";
import galaxy2 from "./art/galaxy-2.webp";
import curtain from "./art/aurora.webp";
import meteor from "./art/meteor.webp";
import far from "./art/ridge-far.webp";
import near from "./art/ridge-near.webp";

type Layer = {
  /** Left, top, width and height, in percent of the window. */
  box: number[];
  image?: string;
  pivot?: number[];
  /** Evenly spaced: x, y, turn, opacity. */
  frames?: number[][];
  seconds?: number;
  depth?: string;
  wing?: boolean; sky?: boolean; aurora?: boolean; meteor?: boolean; oak?: boolean; gorge?: boolean; clouds?: boolean;
};

/** The sky's slow loop, and how bright it is on the way. */
const loop = (bright: (angle: number) => number) => Array.from({ length: 33 }, (_, i) => {
  const angle = i / 32 * 2 * Math.PI;
  return [2 * Math.sin(angle), 1.45 * Math.cos(angle), 2 * Math.sin(angle), bright(angle)];
});
/** Eight steps down the sky, fading at the end, in a round of 48; it sets off at `start`. */
const fall = (start: number) => Array.from({ length: 49 }, (_, i) => {
  const step = Math.min(8, (i - start + 48) % 48);
  return [step * 13, step * 49, 215, [0, 1, 1, 1, 1, 1, .72, .36, 0][step]];
});
const SKY = [-7, -13, 114, 126];

export const night: Layer[] = [
  { image: galaxy, box: SKY, sky: true, seconds: 84, frames: loop(() => 1) },
  { image: galaxy2, box: SKY, sky: true, seconds: 84, frames: loop(angle => .7 + .28 * Math.cos(14 * angle)) },
  { image: curtain, box: [15.625, 48.67, 53.125, 42.78], aurora: true, seconds: 23,
    frames: [[-10, 1, 0, .4], [0, 0, 0, .9], [6, -2, 0, .5], [0, -1, 0, .8], [-10, 1, 0, .4]] },
  { image: meteor, box: [50, 3, 19, 6.1], pivot: [9, 50], meteor: true, seconds: 9, frames: fall(46) },
  { image: meteor, box: [42, 13, 19, 6.1], pivot: [9, 50], meteor: true, seconds: 12, frames: fall(21) },
  { image: far, box: [0, 63.33, 100, 36.67], depth: "far" },
  { image: near, box: [-1, 80, 102, 21], depth: "near" },
  { box: [0, 0, 100, 100], oak: true }
];
export const day: Layer[] = [{ gorge: true, clouds: true, box: [0, 0, 100, 100] }];
