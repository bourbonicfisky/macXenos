// The theme opts into built-in effects. Shader code never comes from a pack.
function surface(canvas: HTMLCanvasElement, vertex: string, fragment: string) {
  const gl = canvas.getContext("webgl", { alpha: true, antialias: false });
  if (!gl) return;
  const program = gl.createProgram()!;
  for (const [kind, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]] as const) {
    const shader = gl.createShader(kind)!;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    gl.deleteProgram(program);
    return;
  }
  gl.useProgram(program);
  const buffer = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
  const location = gl.getAttribLocation(program,"position");
  gl.enableVertexAttribArray(location);
  const texture = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, texture);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  return {
    gl, program,
    geometry(vertices: number[], size: number) {
      gl.vertexAttribPointer(location,size,gl.FLOAT,false,0,0);
      gl.bufferData(gl.ARRAY_BUFFER,new Float32Array(vertices),gl.STATIC_DRAW);
    },
    dispose() {
      gl.deleteTexture(texture);
      gl.deleteBuffer(buffer);
      gl.deleteProgram(program);
      if (!canvas.isConnected) gl.getExtension("WEBGL_lose_context")?.loseContext();
    }
  };
}

// A changing density field with high wind shear. Sample toward the sun
// to give the billows lit edges, shaded bases and translucent wisps.
export function cloudBank(canvas: HTMLCanvasElement) {
  const pass = surface(canvas, `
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
    }`);
  if (!pass) return;
  const { gl, program } = pass;
  pass.geometry([-1,-1,1,-1,-1,1,1,1],2);
  let seed = 910;
  const noise = Uint8Array.from({length:65536}, () => {
    seed = (Math.imul(seed,1664525)+1013904223) >>> 0;
    return seed >>> 24;
  });
  gl.texImage2D(gl.TEXTURE_2D,0,gl.LUMINANCE,256,256,0,gl.LUMINANCE,gl.UNSIGNED_BYTE,noise);
  const time = gl.getUniformLocation(program,"time");
  let drawn = -1;
  return {
    dispose: pass.dispose,
    draw(seconds: number) {
      if (seconds-drawn < .1) return;
      drawn = seconds;
      gl.uniform1f(time,seconds);
      gl.drawArrays(gl.TRIANGLE_STRIP,0,4);
    }
  };
}
