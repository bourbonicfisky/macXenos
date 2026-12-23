// Orthographic character in a small transparent viewport. The head rotates
// around the neck joint, so the ears, eyes and white muzzle turn together.
const vertex = `
attribute vec3 point;
attribute vec3 normal;
attribute float part;
uniform float time;
uniform vec4 attention;
varying vec3 n;
varying vec3 fur;
varying vec3 local;
varying vec4 rest;
void main() {
  rest = vec4(point, part);
  vec3 p = point;
  n = normal;
  fur = vec3(.018,.029,.056);
  vec3 white = vec3(.18,.24,.30);
  if (part >= 7.) {
    float breath = sin(time*1.52);
    fur = vec3(.105,.118,.164);
    if (part == 7.) {
      p.y += 2.5*breath*smoothstep(15.,110.,p.y);
      fur *= .68+.32*smoothstep(5.,75.,p.y);
    } else if (part == 8.) {
      float t = (8.-p.y)/164.;
      // A flick travels down the tail and dies away at the tip.
      float age = max(0.,attention.x-.32*t);
      float curl = attention.y*sin(5.8*age)*exp(-1.94*age);
      p.x += 124. + 17.*sin(5.*t) + t*t*(2.*sin(time*.64-t*2.)+42.*curl);
      p.y += 12.*pow(max(t,0.),3.)*abs(curl);
    } else {
      if (part == 18. || part == 13. || part == 19.) {
        float twitch = p.x < 0. ? attention.z : attention.w;
        float tip = max(0.,p.y-17.);
        p.x += sign(p.x)*tip*.28*twitch;
        p.y -= tip*.27*twitch;
        p.z -= tip*.19*twitch;
      }
      float tilt = .28+.012*breath;
      mat3 roll = mat3(cos(tilt),sin(tilt),0, -sin(tilt),cos(tilt),0, 0,0,1);
      float yaw = -.125 + .012*breath;
      mat3 turn = mat3(cos(yaw),0,-sin(yaw),0,1,0,sin(yaw),0,cos(yaw));
      // Chin tips down toward the folded paw. Let the lower cheek
      // compress slightly where it rests against the wrist.
      float pitch = .109;
      mat3 nod = mat3(1,0,0, 0,cos(pitch),sin(pitch), 0,-sin(pitch),cos(pitch));
      p = roll*turn*nod*(p*1.105) + vec3(-80.,57.+.65*breath,69.);
      if (p.y < 24.) p.y = 24.+(p.y-24.)*.55;
      n = roll*turn*nod*n;
      if (part == 10. || part == 20.) fur = vec3(.92,.89,.79);
      if (part == 11.) fur = vec3(.72,.42,.40);
      if (part == 12.) fur = vec3(.019,.018,.026);
      if (part == 15.) fur = vec3(.21,.205,.208);
      if (part == 16.) fur = vec3(.38,.265,.23);
      if (part == 19.) fur = vec3(.64,.55,.49);
      if (part == 13.) fur = vec3(.49,.32,.31);
    }
    if (part == 14.) {
      p = point;
      n = normal;
      fur = vec3(.96,.92,.83);
      // Cool occlusion below the chin and between the overlapping paws.
      fur *= .78+.22*smoothstep(75.,101.,p.z);
    }
  } else if (part >= 1. && part < 6.) {
    float yaw = -2.91 + 1.42*attention.x + .05*sin(time*1.7);
    float pitch = attention.y + .04*sin(time*1.8);
    float listen = .045*sin(time*1.4) + .08*sin(time*.6);
    mat3 roll = mat3(cos(listen),sin(listen),0, -sin(listen),cos(listen),0, 0,0,1);
    if (part == 3. && p.y > 22.) {
      float flick = p.x < 0. ? attention.z : attention.w;
      p.x += sign(p.x)*flick*(p.y-22.)*.25;
      p.y -= flick*(p.y-22.)*.19;
    }
    mat3 tilt = mat3(1,0,0, 0,cos(pitch),-sin(pitch), 0,sin(pitch),cos(pitch));
    mat3 turn = mat3(cos(yaw),0,-sin(yaw), 0,1,0, sin(yaw),0,cos(yaw));
    if (part == 1.) {
      float bib = smoothstep(-1.,2.,-p.y-abs(p.x)*.89+5.) * smoothstep(14.,28.,p.z);
      fur = mix(fur,white,bib);
    }
    if (part == 2.) fur = white;
    if (part == 4.) fur = vec3(.07,.12,.14);
    if (part == 3. && p.z > 9. && p.y > 25.) fur = vec3(.115,.066,.09);
    if (part == 2. && abs(p.x)>21.) fur = vec3(.17,.26,.33);
    if (part == 5.) fur = vec3(.36,.53,.59);
    p = turn*tilt*roll*(p+vec3(0,23,7)) + vec3(-32,210,0);
    n = turn*tilt*roll*n;
  } else if (part == 6.) {
    // Integrate the angle along the spine of the tail. This preserves
    // its length and lets the tip trail the movement at the base.
    float t = max(0.,-point.y/192.);
    float angle = 0.;
    p.xy = vec2(24., 16.);
    for (int i=0; i<12; i++) {
      float u = t*(float(i)+.5)/12.;
      angle = u*(1.31*sin(time*1.12-u*1.15) + .43*sin(time*2.24-u*2.1)) - .2*u;
      p.xy += 16.*t*vec2(sin(angle),-cos(angle));
    }
    p.xy += point.x*vec2(cos(angle),sin(angle));
    n.xy = normal.x*vec2(cos(angle),sin(angle));
  } else {
    float chest = smoothstep(80.,140.,p.y)*(1.-smoothstep(165.,213.,p.y));
    p.x += chest*(1.25*normal.x*sin(time*1.62)-1.);
    p.y += chest*1.2*sin(time*1.62);
    fur = mix(fur,white*.46,smoothstep(67.,77.,-point.x)*smoothstep(115.,157.,p.y));
  }
  local = p;
  gl_Position = vec4(p.x/174.,(p.y-66.)/272.,-p.z/220.,1.);
}`;
const fragment = `
precision highp float;
uniform bool sleeping;
uniform float time;
varying vec3 n;
varying vec3 fur;
varying vec3 local;
varying vec4 rest;
void main() {
  vec3 N = normalize(n);
  float light = max(0.,dot(N,normalize(vec3(-.8,.88,.18))));
  float edge = pow(1.-abs(N.z),3.)*light;
  if (sleeping) {
    // Dappled skylight and short directional guard hairs. Sample in
    // character space to keep the fur stable under camera movement.
    vec2 uv = local.xy + vec2(local.z*.17,local.x*.12);
    float fleck = sin(.084*uv.x+.3*sin(time*.53))*cos(.109*uv.y+sin(.04*uv.x));
    float sun = smoothstep(.12,.73,fleck);
    // Comb the cheeks outwards and the flank back toward the tail.
    vec2 flow = rest.w < 7.5 ? vec2(.85,-.55) : vec2(.1,-1.);
    if (abs(rest.w-9.) < 1.5) flow = normalize(vec2(rest.x, -19.-.4*rest.y));
    vec2 coat = rest.xy + .23*rest.z;
    vec2 cell = floor(vec2(dot(coat,flow)*.38, dot(coat,vec2(-flow.y,flow.x))*1.45));
    float grain = fract(sin(dot(cell,vec2(13.17,7.43)))*1731.);
    float diffuse = .54+.58*light+.125*sun;
    // Light falls off toward the perch and beneath the resting chin.
    float chin = length((local.xy-vec2(-94.,24.))/vec2(39.,18.));
    diffuse *= .69+.31*smoothstep(.28,1.1,chin);
    diffuse *= .86+.14*smoothstep(-16.,49.,local.y);
    vec3 coatColor = fur;
    if (abs(rest.w-9.) < .1) {
      // Feather the white blaze along the nose bridge between the eyes.
      float width = 3.4+.64*max(0.,4.-rest.y)+10.*smoothstep(8.,21.,-rest.y);
      float blaze = (1.-smoothstep(width-1.,width+1.,abs(rest.x)+1.8*(grain-.5)))
        *(1.-smoothstep(4.,12.,rest.y))*smoothstep(13.,26.,rest.z);
      coatColor = mix(fur,vec3(.92,.89,.79),blaze);
    }
    vec3 color = coatColor*diffuse*(.91+grain*.16);
    if (rest.w < 9.5 || abs(rest.w-18.) < .1) {
      edge *= smoothstep(15.,44.,local.y);
      float sheen = smoothstep(.22,1.,N.y+.28*N.z);
      color += vec3(.047,.052,.068)*sheen*(.26+grain);
      color += vec3(.19,.14,.078)*smoothstep(15.,44.,local.y)*light*pow(1.-abs(N.z),1.6)*grain;
    }
    vec2 cheek = vec2(abs(rest.x),rest.y);
    if (abs(rest.w-9.) < .1 && rest.z>12.) {
      float cheekLight = length((cheek-vec2(24.,0.))/vec2(22.,16.));
      color += vec3(.084,.078,.071)*(1.-smoothstep(.15,1.,cheekLight))*(.5+grain);
    }
    if (abs(rest.w-13.) < .1) {
      float rim = smoothstep(17.,31.,cheek.y+grain*4.);
      color = mix(vec3(.074,.078,.104)*(.7+.6*grain),color*(.63+.37*rim),rim);
    }
    if (abs(rest.w-10.) < .1) {
      color *= .78+.22*smoothstep(.6,5.,cheek.x);
      vec2 dots = mod(cheek+vec2(.38*cheek.y,0.),vec2(4.,3.6))-vec2(2.,1.8);
      float patch = length((cheek-vec2(14.,-15.))/vec2(9.,5.));
      color *= 1.-.29*(1.-smoothstep(.29,.98,length(dots)))*(1.-smoothstep(.66,1.,patch));
    }
    if (abs(rest.w-11.) < .1) {
      color += vec3(.17,.105,.085)*smoothstep(-11.,-8.,rest.y);
      color *= .26+.74*smoothstep(.46,1.48,length((cheek-vec2(3.7,-11.))*vec2(.8,1.5)));
    }
    color += vec3(.35,.28,.16)*edge*(.5+.5*grain);
    color += vec3(.09,.066,.034)*sun*smoothstep(.1,.8,N.y);
    gl_FragColor = vec4(color,1.);
    return;
  }
  float bounce = pow(max(0.,N.x*.85-N.y*.35),3.);
  gl_FragColor = vec4(fur*(.63+.56*light)+vec3(.12,.24,.32)*edge
                      + vec3(.014,.044,.064)*bounce,1.);
}`;

export function createCat(canvas: HTMLCanvasElement, sleeping: boolean) {
  const gl = canvas.getContext("webgl", { alpha: true, antialias: true });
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
    gl.deleteProgram(program);
    return;
  }
  gl.useProgram(program);
  gl.uniform1i(gl.getUniformLocation(program,"sleeping"), Number(sleeping));
  const vertices: number[] = [], indices: number[] = [];
  // Elliptical cross sections, from bottom to top. Each row specifies
  // height, horizontal center, depth, width radius and depth radius.
  type Ring = [number, number, number, number, number];
  // Stable, short guard hairs follow the surface and point down the coat.
  // Generate once in model space so the outline stays attached as it turns.
  let seed = 73;
  function random() {
    seed = (Math.imul(seed,1664525)+1013904223) >>> 0;
    return seed / 4294967296;
  }
  function coat(part: number, rings: Ring[]) {
    for (let i=1; i<rings.length; i++) {
      const [y,x,z,w,d] = rings[i-1];
      const [Y,X,Z,W,D] = rings[i];
      const count = Math.floor((Y-y)*Math.max(w,W)*(sleeping ? .29 : .55));
      for (let h=0; h<count; h++) {
        const a = random()*Math.PI*2, t = random();
        const u = Math.cos(a), v = Math.sin(a);
        if ((part === 1 || part === 9) && v > .3) continue;
        const px = x+(X-x)*t+(w+(W-w)*t-.6)*u;
        const pz = z+(Z-z)*t+(d+(D-d)*t-.6)*v;
        const py = y+(Y-y)*t;
        if (py < 10 && part === 0) continue;
        const length = (part === 1 ? 2.9 : 4.1)*(.45+random()*.75);
        const k = vertices.length/7;
        const angle = random()*.5-.25;
        for (const side of [-1,1]) vertices.push(px+side*v*.5,py+side*.63,pz-side*u*.5,u,angle,v,part);
        vertices.push(px+length*u*.61,py-length,pz+length*v*.61,u,angle+.2,v,part);
        indices.push(k,k+1,k+2);
      }
    }
  }

  // Sculpt the sleeping face in head space. The same depth function
  // anchors the lids to the sockets as the head moves.
  function faceRelief(x: number, y: number) {
    const bump = (cx: number, cy: number, w: number, h: number) =>
      Math.exp(-(((Math.abs(x)-cx)/w)**2+((y-cy)/h)**2));
    return 6.4*bump(0,-8,10,17) + .65*bump(21,11,15,8)
      - 1.05*bump(22,4,12,6) + 5*bump(28,-9,14,13);
  }

  function cheekWidth(y: number) {
    // Broad zygomatic arch below the eyes, tapered temples and jaw.
    return 44 + 8*Math.exp(-(((y+10)/13)**2))
      + 5.7*Math.exp(-(((y-14)/14)**2)) - 5*Math.max(0,(-y-21)/18);
  }

  function mesh(part: number, rings: Ring[]) {
    if (part === 0 || part === 1 || part === 7 || part === 9 || part === 8) coat(part,rings);
    const sides = part === 9 ? 80 : sleeping ? 32 : 40;
    rings.forEach(([y,x,z,w,d], j) => {
      for (let i = 0; i < sides; i++) {
        const a = 2*Math.PI*i/sides, u = Math.cos(a), v = Math.sin(a);
        const k = vertices.length/7;
        const lo = rings[Math.max(0,j-1)], hi = rings[Math.min(j+1,rings.length-1)];
        const dy = Math.max(.01, hi[0]-lo[0]);
        const ny =
          ((lo[1]-hi[1])*u+(lo[2]-hi[2])*v+(lo[3]-hi[3])*u*u+(lo[4]-hi[4])*v*v)/dy;
        const px=x+w*u;
        if (part === 9 && v > 0) {
          const dx=faceRelief(px+.5,y)-faceRelief(px-.5,y);
          const dy=faceRelief(px,y+.5)-faceRelief(px,y-.5);
          vertices.push(px,y,z+d*v+faceRelief(px,y),u-v*dx,ny-v*dy,v,part);
        } else vertices.push(px,y,z+d*v,u,ny,v,part);
        if (j) {
          const next = i+1 === sides ? k-i : k+1;
          indices.push(k,next,k-sides,next,next-sides,k-sides);
        }
      }
    });
  }
  function oval(part: number, x: number, y: number, z: number, w: number, h: number, d: number) {
    mesh(part,Array.from({length:25},(_,i) => {
      const a = Math.PI*(i/24-.5);
      return [y+h*Math.sin(a),x,z,w*Math.cos(a),d*Math.cos(a)];
    }));
  }
  if (sleeping) {
    // Reclining spine and raised haunch, with the nearer white foreleg
    // folded over the front edge of the branch.
    mesh(7,[[-5,27,3,0,0],[1,24,4,86,43],[10,24,5,107,55],
      [24,21,5,122,61],[48,19,7,130,68],[72,21,7,123,65],
      [90,30,7,109,57],[107,42,8,88,42],[119,59,8,60,24],
      [126,67,9,34,12],[128,71,9,0,0]]);
    oval(7,81,56,34,66,62,41);
    oval(7,-29,55,29,65,54,47);
    oval(7,38,24,62,57,23,25);
    // Resting paw is seen side-on. The near wrist narrows then
    // broadens into four closely overlapping toes at the knuckles.
    oval(14,-91,9,79,44,13,20);
    oval(14,-123,8,81,18,12,19);
    for (let i=0;i<3;i++) oval(14,-134+i*3,5-i,76+i*9,11,8,10);
    mesh(14,[[-33,-55,91,0,0],[-29,-55,91,14,10],[-22,-55,90,18,14],
      [-14,-54,88,18,16],[-5,-52,85,15,16],[7,-48,82,16,17],
      [21,-40,76,21,19],[32,-30,70,18,18],[38,-23,62,0,0]]);
    for (let i=0;i<4;i++) {
      const u = i-1.5;
      oval(14,-56+u*8,-27+u*u*2-u,95-u*u*1.5,6.7,10-u*u*.8,10);
    }
    mesh(9,Array.from({length:41},(_,i): Ring => {
      const angle=Math.PI*(i/40-.5);
      const y=37*Math.sin(angle), r=Math.cos(angle);
      return [y,0,Math.max(0,-y*.16),cheekWidth(y)*r,42*r];
    }));
    function lid(t: number): [number, number, number] {
      const x=10+24*t, y=.8+2.15*Math.sin(t*Math.PI)+3.6*t;
      const r=Math.sqrt(1-(y/37)**2);
      const w=cheekWidth(y)*r;
      return [x,y,42*r*Math.sqrt(1-(x/w)**2)+faceRelief(x,y)+.85];
    }
    function strand(part: number, side: number, width: number,
                    position: (t: number) => [number,number,number]) {
      for (let i=0;i<=14;i++) {
        const t = i/14, [x,y,z] = position(t);
        const j = vertices.length/7;
        const r = width*(1-t*t);
        for (const dy of [-r,r]) vertices.push(side*x,y+dy,z,0,0,1,part);
        if (i) indices.push(j-2,j-1,j,j,j-1,j+1);
      }
    }
    for (const side of [-1,1]) {
      // Sink each pinna into the temple. Its outer rim follows the cheek
      // up to the mobile tip, with the lower rings below the twitch pivot.
      if (side < 0) {
        // The far ear curves behind the skull. Keep the lower outer edge
        // inside the temple all the way up to the hinge.
        mesh(18, [[-4,-29,2,10,9],[8,-28,4,15,16],[16,-26,0,15,15],
          [22,-26,0,17,15],[29,-28,1,17,15],[39,-35,2,13,12],
          [49,-43,0,7,7],[55,-48,0,2.5,2.3],[56,-48,0,0,0]]);
        mesh(13, [[19,-30,10,7,3],[28,-31,14,10,4],
          [38,-37,13,7,3],[49,-46,6,1,1]]);
      } else {
        mesh(18, [[-5,34,-1,10,8],[2,32,0,15,16],
          [10,30,1,17,20],[19,30,1,18,20],[28,31,0,18,17],
          [39,37,0,13,12],[49,44,0,7,7],
          [56,49,0,2.4,2.3],[57,49,0,0,0]]);
        mesh(13, [[16,35,16,9,4],[25,33,17,12,4],
          [36,38,13,8,3],[49,47,6,1,1]]);
      }
      // Fine ear furnishings follow the ear joint during a twitch.
      for (let j=0;j<7;j++) {
        strand(19,side,.46,t=>[25+j*2.4+(10-j)*t,22+j*3+8*t-4*t*t,22-j*1.35+2*t]);
      }
      for (let j=0;j<2;j++) {
        strand(15,side,.34,t=>[18+j*4+19*t,12+16*t-6*t*t-j*3,40-5*t]);
      }
      mesh(10,[[-28,8*side,38,0,0],[-24,9*side,40,10,6],
        [-19,10*side,39,16,11],[-14,11*side,39,17,12],
        [-9,10*side,39,13,9],[-5,8*side,39,8,4],[-3,6*side,39,0,0]]);
      strand(12,side,.82,lid);
      strand(16,side,.66,t=>[11*t,-18-4*Math.sin(t*2.46),52-2*t]);
      for(let j=0;j<4;j++) {
        strand(20,side,.42,t=>[15+(46+8*Math.sin(j*2))*t,-14+(j-1.5)*(2+10*t)-10*t*t,51+5*t]);
      }
    }
    oval(10,0,-25,36,14,8,12);
    mesh(11,[[-16,0,52,0,0],[-14,0,52,2.6,2],[-11,0,52,6.3,3.6],
      [-9,0,51,6.7,3],[-8,0,50,4.5,2],[-7.5,0,49,0,0]]);
    mesh(16,[[-19,0,51,0,0],[-17,0,51,.6,1],[-14,0,52,.48,.7]]);
    mesh(8,Array.from({length:50},(_,i) => {
      const radius = i === 0 ? 0 : i === 1 ? 8 : 12+i*.083;
      return [i*4-148,0,68-40*Math.max(0,(i-41)/8)**2,radius,radius];
    }));
  } else {
    // The seated spine arcs from a broad rump to a narrow nape. The
    // near hock overlaps the flank, with the front paws tucked below.
    mesh(0, [[-5,0,0,0,0],[2,2,0,46,45],[14,5,0,56,54],[39,7,0,59,58],
      [64,5,0,56,55],[84,1,0,52,54],[102,-5,0,51,52],[129,-13,0,55,52],
      [148,-19,0,56,50],[162,-23,0,52,47],[175,-26,0,46,44],[188,-29,0,36,38],
      [203,-31,0,32,35],[220,-34,0,30,29],[237,-34,0,0,0]]);
    oval(0,34,43,15,35,47,41);
    oval(0,-32,40,-15,32,43,39);
    oval(0,-42,9,-9,29,11,24);
    oval(0,-40,61,-26,15,56,19);
    const head: Ring[] = [[-37,0,3,0,0],[-31,0,2,24,26],[-21,0,1,38,36],
      [-8,0,0,46,41],[4,0,-1,46,40],[15,0,-2,42,37],[26,0,-3,34,30],
      [33,0,-3,21,21],[37,0,-3,0,0]];
    mesh(1,head);
    /** The front of the head at a point of the face. */
    const face = (x: number, y: number) => {
      const j = head.findIndex(ring => ring[0] > y);
      const lo = head[j-1], hi = head[j], t = (y-lo[0])/(hi[0]-lo[0]);
      const [z,w,d] = [2,3,4].map(i => lo[i]+(hi[i]-lo[i])*t);
      return z+d*Math.sqrt(Math.max(0,1-(x/w)**2));
    };
    // Eyes lie on the curve of the face, a little proud of it in the middle.
    // As balls of their own they stood out past the head seen from behind.
    const eye = (part: number, x: number, y: number, w: number, h: number, lift: number) => {
      const start = vertices.length/7, rings = 6, sides = 24;
      for (let i=0; i<=rings; i++) for (let j=0; j<sides; j++) {
        const a = 2*Math.PI*j/sides, r = i/rings, u = r*Math.cos(a), v = r*Math.sin(a);
        const px = x+w*u, py = y+h*v;
        vertices.push(px,py,face(px,py)+lift*(.35+.65*(1-r*r)),
          u+px/46,v,Math.sqrt(Math.max(.1,1-r*r)),part);
        if (i) {
          const k = start+i*sides+j, next = start+i*sides+(j+1)%sides;
          indices.push(k,next,k-sides,next,next-sides,k-sides);
        }
      }
    };
    for (const s of [-1,1]) {
      mesh(3, [[11,26*s,-4,20,16],[24,29*s,-3,17,14],[34,33*s,-4,13,10],
        [48,39*s,-6,7,6],[58,42*s,-8,2,2],[59,42*s,-8,0,0]]);
      oval(2,7*s,-13,36,11,9,10);
      eye(4,23*s,4,7,4,.6);
      eye(3,24*s,4,1.6,4,.9);
      eye(5,25*s,6,1.15,1.15,1.2);
      // Fine tapered whiskers fan away from the muzzle.
      for (let j=0; j<4; j++) {
        const start = vertices.length/7;
        for (let k=0;k<=9;k++) {
          const t = k/9;
          for (const side of [-1,1]) vertices.push(s*(15+50*t),
            -13+(j-1.5)*(2+9*t)-9*t*t+side*.55*(1-t),42+14*t-6*t*t,0,0,1,2);
          const v = start+k*2;
          if (k) indices.push(v-2,v-1,v,v,v-1,v+1);
        }
      }
    }
    oval(2,0,-20,30,14,9,12);
    oval(2,0,-8,39,10,10,8);
    oval(3,0,-6,46,5,3,3);
    mesh(6,Array.from({length:50},(_,i) => {
      const r = i === 0 ? 0 : i === 1 ? 7 : i === 2 ? 9 : 10+i*.095;
      return [4*i-192,0,58,r,r];
    }));
  }
  if (vertices.length/7 > 65535) throw Error("Cat mesh exceeds 16-bit index range");
  const buffer = gl.createBuffer(), elements = gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER, buffer);
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(vertices), gl.STATIC_DRAW);
  gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, elements);
  gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint16Array(indices), gl.STATIC_DRAW);
  for (const [name, size, offset] of [["point",3,0],["normal",3,12],["part",1,24]] as const) {
    const location = gl.getAttribLocation(program,name);
    gl.enableVertexAttribArray(location);
    gl.vertexAttribPointer(location,size,gl.FLOAT,false,28,offset);
  }
  gl.enable(gl.DEPTH_TEST);
  const time = gl.getUniformLocation(program,"time");
  const attention = gl.getUniformLocation(program,"attention");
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
      gl.drawElements(gl.TRIANGLES,indices.length,gl.UNSIGNED_SHORT,0);
    },
    dispose() {
      gl.deleteBuffer(buffer);
      gl.deleteBuffer(elements);
      gl.deleteProgram(program);
      if (!canvas.isConnected) gl.getExtension("WEBGL_lose_context")?.loseContext();
    }
  };
}
