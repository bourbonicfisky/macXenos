// Cosmic's model, asleep on a branch by day and sitting up at night. Seven
// floats a vertex: position, normal and the part it belongs to.
import { randomFrom } from "./webgl";

export function catMesh(sleeping: boolean) {
  const vertices: number[] = [], indices: number[] = [];
  // Elliptical cross sections, from bottom to top. Each row specifies
  // height, horizontal center, depth, width radius and depth radius.
  type Ring = [number, number, number, number, number];
  // Stable, short guard hairs follow the surface and point down the coat.
  // Generate once in model space so the outline stays attached as it turns.
  const random = randomFrom(73);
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
  if (vertices.length/7 > 65535) throw Error("Cosmic's mesh exceeds 16-bit index range");
  return { vertices: new Float32Array(vertices), indices: new Uint16Array(indices) };
}
