import { SCREEN, surface } from "./webgl";

// A changing density field with high wind shear. Sample toward the sun
// to give the billows lit edges, shaded bases and translucent wisps.
export function cloudBank(canvas: HTMLCanvasElement) {
  const pass = surface(canvas, "clouds", `
    attribute vec2 position;
    varying vec2 uv;
    void main(){
      uv = vec2(.5+.5*position.x,.5-.5*position.y);
      gl_Position = vec4(position,0.,1.);
    }`, `
    precision highp float;
    uniform sampler2D noiseMap;
    uniform float time;
    varying vec2 uv;
    float noise(vec2 p) {
      vec2 f = fract(p);
      return texture2D(noiseMap,(floor(p)+f*f*(3.-2.*f)+.5)/256.).r-.5;
    }
    float density(vec2 p) {
      float t = time*.012;
      vec2 q = vec2(p.x*8.-t*(2.-p.y),p.y*5.);
      float billows = noise(q + vec2(0.,t));
      float weight = .56;
      for(int i=0;i<6;i++){
        q = mat2(1.64,1.21,-1.21,1.64)*q + vec2(t,42.3);
        billows += weight*noise(q);
        weight *= .55;
      }
      float high = .37-abs(p.y-.29)*2.9+.22*sin(p.x*10.+1.-t);
      float low = .27-abs(p.y-.69)*4.9+.19*cos(p.x*13.-t);
      return billows + max(high,low) - .34;
    }
    void main(){
      float d = density(uv);
      float alpha = smoothstep(-.13,.34,d)*.94*(1.-smoothstep(.85,1.,uv.y));
      float shade = smoothstep(-.1,.63,density(uv+vec2(.014,-.049)));
      float glow = smoothstep(.06,.54,d-density(uv+vec2(.004,-.012)));
      vec3 col = mix(vec3(1.,.995,.97),vec3(.67,.81,.92),shade*.85);
      col += vec3(.19,.14,.09)*glow;
      gl_FragColor = vec4(min(col,vec3(1.))*alpha,alpha);
    }`, { antialias: false });
  if (!pass) return;
  const { gl } = pass, time = pass.at("time");
  pass.vertices(SCREEN, [["position", 2]]);
  pass.texture(0);
  pass.grain(910);
  let drawn = -1;
  return {
    dispose: pass.dispose,
    draw(seconds: number) {
      // Clouds drift too slowly to need every frame.
      if (seconds - drawn < .1) return;
      drawn = seconds;
      gl.uniform1f(time, seconds);
      gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
    }
  };
}
