// What the scene's WebGL pieces share. Each draws in a canvas of its own.

/** The same "random" numbers on every run: 0 up to 1. */
export function randomFrom(seed: number) {
  return () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed / 4294967296;
  };
}

/** A canvas ready to draw with one program, or nothing where there is no WebGL. */
export function surface(canvas: HTMLCanvasElement, name: string, vertex: string, fragment: string, options?: WebGLContextAttributes) {
  const gl = canvas.getContext("webgl", { alpha: true, ...options });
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
    if (!gl.isContextLost()) console.warn(name, gl.getProgramInfoLog(program));
    gl.deleteProgram(program);
    return;
  }
  gl.useProgram(program);
  const buffers: WebGLBuffer[] = [], textures: WebGLTexture[] = [];
  return {
    gl,
    at: (uniform: string) => gl.getUniformLocation(program, uniform),
    /** Uploads vertices whose floats are these attributes, in this order. */
    vertices(data: Float32Array<ArrayBuffer>, fields: [name: string, size: number][]) {
      const buffer = gl.createBuffer();
      buffers.push(buffer);
      gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
      gl.bufferData(gl.ARRAY_BUFFER, data, gl.STATIC_DRAW);
      const stride = fields.reduce((sum, [, size]) => sum + size, 0) * 4;
      let offset = 0;
      for (const [field, size] of fields) {
        const place = gl.getAttribLocation(program, field);
        if (place >= 0) {
          gl.enableVertexAttribArray(place);
          gl.vertexAttribPointer(place, size, gl.FLOAT, false, stride, offset);
        }
        offset += size * 4;
      }
    },
    indices(data: Uint16Array<ArrayBuffer>) {
      const buffer = gl.createBuffer();
      buffers.push(buffer);
      gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, buffer);
      gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, data, gl.STATIC_DRAW);
    },
    /** A new picture, bound to this unit. */
    texture(unit: number, { least = gl.LINEAR as number, edge = gl.REPEAT as number } = {}) {
      const texture = gl.createTexture();
      textures.push(texture);
      gl.activeTexture(gl.TEXTURE0 + unit);
      gl.bindTexture(gl.TEXTURE_2D, texture);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, least);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, edge);
      gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, edge);
    },
    /** Fills the bound picture with 256 by 256 grains. */
    grain(seed: number) {
      const random = randomFrom(seed);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.LUMINANCE, 256, 256, 0, gl.LUMINANCE, gl.UNSIGNED_BYTE,
        Uint8Array.from({ length: 65536 }, () => random() * 256));
    },
    dispose() {
      // Day and Night may share a canvas, and so its context.
      for (const buffer of buffers) gl.deleteBuffer(buffer);
      for (const texture of textures) gl.deleteTexture(texture);
      gl.deleteProgram(program);
      // React's development double-mount hands the same canvas straight back.
      setTimeout(() => {
        if (!canvas.isConnected) gl.getExtension("WEBGL_lose_context")?.loseContext();
      });
    }
  };
}
export type Surface = NonNullable<ReturnType<typeof surface>>;

/** One rectangle over the whole canvas, for `gl.TRIANGLE_STRIP`. */
export const SCREEN = new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]);
