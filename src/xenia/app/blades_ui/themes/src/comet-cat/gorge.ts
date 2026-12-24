// The river gorge by day, and the moonlit oak at night.
import { widest } from "macxenos";
import { landscape, offshore } from "./gorge-land";
import { nightTree } from "./gorge-oak";
import { fragment, moonlight, vertex } from "./gorge-shaders";
import { surface } from "./webgl";

// Share the immutable geometry between scene toggles, but release GPU
// resources whenever the dashboard changes scenes.
let model:ReturnType<typeof landscape> | undefined;
let tree:ReturnType<typeof nightTree> | undefined;
export function gorge(canvas:HTMLCanvasElement,night=false) {
  const pass=surface(canvas,"gorge",vertex,night ? moonlight : fragment,{antialias:true});
  if(!pass) return;
  const {gl}=pass;
  const {mesh,reflected,screen}=night ? (tree??=nightTree()) : (model??=landscape());
  pass.vertices(mesh,[["position",3],["color",3],["material",3]]);
  pass.texture(0);
  pass.grain(19);
  const camera=pass.at("camera"),time=pass.at("time");
  gl.enable(gl.DEPTH_TEST);
  gl.depthFunc(gl.LEQUAL);
  const positionCamera = (seconds:number) => {
    const rect=canvas.getBoundingClientRect();
    if(!rect.width || !rect.height) return;
    gl.uniform3f(camera,(innerWidth*.5-rect.left)*1600/rect.width,
      (innerHeight*.5-rect.top)*900/rect.height,.56*(1.-innerWidth/rect.width));
    gl.uniform1f(time,seconds);
    return rect;
  }
  if(night) return {
    draw(seconds:number,level=1) {
      if(!positionCamera(seconds)) return;
      // No finer than it is seen, allowing for the camera's closest view.
      const width=Math.round(Math.min(2400,canvas.clientWidth*Math.min(devicePixelRatio,2)*1.06,widest("sky",level)));
      const height=Math.round(width*9/16);
      if(canvas.width!==width || canvas.height!==height) {
        canvas.width=width;
        canvas.height=height;
        gl.viewport(0,0,width,height);
      }
      gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);
      gl.drawArrays(gl.TRIANGLES,0,screen);
    },
    dispose:pass.dispose
  };
  gl.uniform2f(pass.at("resolution"),canvas.width,canvas.height);
  gl.uniform4fv(pass.at("offshore[0]"),offshore.flat());
  const mirror=pass.at("mirror");
  pass.texture(1,{edge:gl.CLAMP_TO_EDGE});
  gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,canvas.width,canvas.height,0,gl.RGBA,gl.UNSIGNED_BYTE,null);
  gl.uniform1i(pass.at("reflection"),1);
  // Reuse the alpha of the upper canopy. Its power-of-two crop supports
  // filtered mip levels even with the dashboard's WebGL 1 context.
  pass.texture(2,{least:gl.LINEAR_MIPMAP_LINEAR,edge:gl.CLAMP_TO_EDGE});
  gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,1024,256,0,gl.RGBA,gl.UNSIGNED_BYTE,null);
  gl.generateMipmap(gl.TEXTURE_2D);
  gl.uniform1i(pass.at("canopy"),2);
  gl.blendFunc(gl.ONE,gl.ONE_MINUS_SRC_ALPHA);
  let last="";
  return {
    draw(seconds:number) {
      const rect=positionCamera(seconds);
      if(!rect) return;
      // The river ripples continuously. Only redraw the mirrored
      // shoreline when the camera changes.
      const key=[rect.left,rect.top,rect.width,rect.height].join();
      if(key!==last) {
        last=key;
        gl.clearColor(.54,.765,.82,0);
        gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);
        gl.uniform1i(mirror,1);
        gl.drawArrays(gl.TRIANGLES,0,reflected);
        gl.activeTexture(gl.TEXTURE1);
        gl.copyTexSubImage2D(gl.TEXTURE_2D,0,0,0,0,0,canvas.width,canvas.height);
        gl.uniform1i(mirror,0);
        gl.clearColor(0,0,0,0);
      }
      gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);
      gl.drawArrays(gl.TRIANGLES,0,screen);
      gl.activeTexture(gl.TEXTURE2);
      gl.copyTexSubImage2D(gl.TEXTURE_2D,0,0,0,canvas.width-1024,canvas.height-256,1024,256);
      gl.generateMipmap(gl.TEXTURE_2D);
      gl.enable(gl.BLEND);
      gl.drawArrays(gl.TRIANGLES,screen,3);
      gl.disable(gl.BLEND);
    },
    dispose:pass.dispose
  };
}
