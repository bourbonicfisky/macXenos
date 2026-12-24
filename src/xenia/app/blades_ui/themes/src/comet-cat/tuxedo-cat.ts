// Cosmic in a small transparent canvas: where she looks, and when an ear or
// her tail moves. The head turns about the neck, with everything on it.
import { catMesh } from "./cat-mesh";
import { fragment, vertex } from "./cat-shaders";
import { surface } from "./webgl";

export function createCat(canvas: HTMLCanvasElement, sleeping: boolean) {
  const pass = surface(canvas, "cat", vertex, fragment, { antialias: true });
  if (!pass) return;
  const { gl } = pass, { vertices, indices } = catMesh(sleeping), count = indices.length;
  pass.vertices(vertices, [["point", 3], ["normal", 3], ["part", 1]]);
  pass.indices(indices);
  gl.uniform1i(pass.at("sleeping"), Number(sleeping));
  gl.enable(gl.DEPTH_TEST);
  const time = pass.at("time"), attention = pass.at("attention");
  // Advance on the scene clock, so a pause never skips a head turn.
  let nextLook = 1 + Math.random()*3, nextFlick = 2 + Math.random()*5;
  let yaw = .94, pitch = .55, targetYaw = yaw, targetPitch = pitch;
  let tailStart = -10, nextTail = 3+Math.random()*5, direction = 1;
  let last = 0, twitch = -1, ear = 0, speed = 2;
  function flick() {
    ear = Math.random() < .5 ? 1 : -1;
    twitch = last + .05 + Math.random()*.12;
    nextFlick = last + (sleeping ? 6 : 3) + Math.random()*10;
  }
  return {
    listen() {
      if (!sleeping && last-twitch > .65 && Math.random() < .56) flick();
    },
    draw(seconds: number) {
      if (!sleeping) {
        if (seconds >= nextLook) {
          targetYaw = targetYaw > .6 ? Math.random()*.39 : .64 + Math.random()*.36;
          targetPitch = .09 + .32*targetYaw + Math.random()*.26;
          nextLook = seconds + 1.8 + Math.random()*5.4;
          speed = 1.5 + Math.random()*2;
        }

        const blend = 1-Math.exp(-speed*(seconds-last));
        yaw += (targetYaw-yaw)*blend;
        pitch += (targetPitch-pitch)*blend;
      } else if (seconds >= nextTail) {
        tailStart = seconds;
        direction = Math.random() < .5 ? -1 : 1;
        nextTail = seconds+7+Math.random()*13;
      }
      last = seconds;
      if (seconds >= nextFlick) flick();
      const u = Math.max(0,seconds-twitch);
      const pulse = Math.sin(14*u)*Math.exp(-5*u);
      gl.uniform4f(attention, sleeping ? seconds-tailStart : yaw, sleeping ? direction : pitch,
        pulse*(ear<0 ? 1.4 : .28),pulse*(ear>0 ? 1.4 : .28));
      gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
      gl.uniform1f(time,seconds);
      gl.drawElements(gl.TRIANGLES,count,gl.UNSIGNED_SHORT,0);
    },
    dispose: pass.dispose
  };
}
