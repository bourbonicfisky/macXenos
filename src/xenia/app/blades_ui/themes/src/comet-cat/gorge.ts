// The river is the depth axis. Landscape vertices carry projected position
// and inverse distance. The tree uses a local frame at the cat's perch.
type Point = [number,number,number];
type Color = [number,number,number];
type Vertex = [Point, Color, number, number, number];
const { sin,cos,PI,exp } = Math;
const clamp = (x:number) => Math.min(1,Math.max(0,x));
const mix = (a:number,b:number,t:number) => a+(b-a)*t;
function tint(c:Color,k:number): Color { return [c[0]*k,c[1]*k,c[2]*k]; }
function noise(x:number) {
  const hash = (i:number) => (Math.imul(i^(i<<13),1376312589)>>>0)/4294967296;
  const t=x-Math.floor(x);
  return mix(hash(Math.floor(x)),hash(Math.floor(x)+1),t*t*(3-2*t))-.5;
}

// Center, inverse distance, radius and exposed height. Share the
// geometry with the water shader so the ripples follow the waterline.
const offshore = [[328,.947,39,24],[391,.893,21,9]] as const;

function landscape() {
  let seed=414;
  function random() {
    seed=(Math.imul(1664525,seed)+1013904223)>>>0;
    return seed/4294967296;
  }
  const data:number[]=[];
  function triangle(a:Vertex,b:Vertex,c:Vertex) {
    for(const [p,rgb,kind,u,v] of [a,b,c]) data.push(...p,...rgb,kind,u,v);
  }
  function quad(a:Vertex,b:Vertex,c:Vertex,d:Vertex) {
    triangle(a,b,c); triangle(a,c,d);
  }
  function solid(p:Point,c:Color): Vertex { return [p,c,0,0,0]; }

  // Local coordinates on a fir billboard keep each crown attached to
  // its trunk in both the direct view and the reflected pass.
  function fir([x,y,d]:Point,h:number) {
    const color:Color=tint([.115+random()*.12,.226+random()*.09,.155],.53+random()*.7);
    const w=h*(.115+random()*.136),lean=(random()-.5)*h*.125;
    function corner(u:number,v:number):Vertex {
      return [[x+u*w+lean*(1-v),y-h*(1-v),d+.0006],color,-1,u,v];
    }
    quad(corner(-1,0),corner(1,0),corner(1,1),corner(-1,1));
  }
  // A few lowland broadleaf stands break up the pointed crowns. Each
  // clump shares a trunk and gets a lit rim on the river-facing side.
  function alder([x,y,d]:Point,h:number) {
    const wood:Color=[.225,.192,.135];
    const tilt=(random()-.5)*.24;
    const crown:Color=tint([.40+random()*.13,.51,.16],.64+.42*random());
    for(let i=0;i<6;i++){
      const t=i/5, dx=(i%2?1:-1)*(.08+random()*.18)*(1-t);
      const X=x+(tilt+dx)*h,Y=y-(.46+.35*t)*h;
      const r=h*(.145+.09*random());
      const width=(i===5 ? .029 : .012)*h;
      const base=y-(i===5?0:.28*h);
      triangle(solid([x-width,base,d],wood),solid([x+width,base,d],wood),solid([X,Y,d],wood));
      const tuft=(a:number,b:number):Vertex=>[[X+a*r,Y+b*r,d+.001+i*.0003],
        tint(crown,.67+.32*t+.15*random()),-2,a,b];
      quad(tuft(-1,-1),tuft(1,-1),tuft(1,1),tuft(-1,1));
    }
  }

  // Sparse triangles for the most distant stands. Group trees by site
  // so open gullies are visible between the densely wooded shoulders.
  function stand([x,y,z]:Point,h:number) {
    // Preserve the placement of the other trees when thinning the summit.
    const width=.11+.1*random();
    const color:Color=tint([.10,.21,.155],.55+.63*random());
    // The exposed central crest spans two overlapping ridges. Screen-space
    // terrain coordinates increase downhill, toward the forested saddles.
    const shoulder=clamp((Math.abs(x-967)-104)/60);
    const cover=clamp((y-320+12*noise(x/29))/24);
    h*=Math.max(shoulder,cover);
    if(h<.5) return;
    const w=h*width;
    triangle(solid([x-w,y,z+.0008],tint(color,.63)),
      solid([x+w,y,z+.0008],color),
      solid([x+.22*w,y-h,z+.0008],tint(color,1.45)));
  }

  // Each cross-section gives x, summit, foot of exposed basalt, and
  // projection toward the camera. Forested saddles connect the headlands.
  type Section = [number,number,number,number];
  function divide(depth:number, profile:Section[], near:boolean) {
    const columns:Point[][]=[];
    const levels=[0,.055,.12,.28,.46,.52,.56,.74,.91,1,1.1,1.22,1.4,1.67,2];
    let span=1;
    for(let x=-240;x<=1840;x+=4) {
      while(x>profile[span][0]) span++;
      const a=profile[span-1], b=profile[span], f=(x-a[0])/(b[0]-a[0]);
      const u=x+depth*3600;
      // Ease the skyline over broad shoulders, keeping small basalt breaks.
      const shoulder=mix(f,f*f*(3-2*f),.62);
      const top=mix(a[1],b[1],shoulder)+11*noise(u/32)+5*noise(u/9);
      const base=Math.max(top+2,mix(a[2],b[2],f)+23*noise(u/51)+7*noise(u/13));
      const shelf=mix(a[3],b[3],f);
      const floor=490+300*depth;
      const column:Point[]=[];
      for(const t of levels) {
        const foot=clamp(t-1);
        const lip=clamp((t-.45)*11)*clamp(.22+2.9*noise(u/74));
        const joint=u+9*t*sin(u*.036)+lip*4;
        const cut=14*noise(joint/21)+4*noise(joint/7)+11*noise(u/51+t*.79);
        const relief=shelf+cut+lip*11+6*t-5*clamp((t-.08)*12)*clamp(.44+2.5*noise(u/59));
        const y=t<=1 ? mix(top,base,t)+sin(t*PI)*(9*noise(u/86+t)+.19*(base-top)*noise(u/123))
          : mix(base,floor,foot)+sin(PI*foot)*18*noise(u/67+foot);
        column.push([x+(t-1)*(1-foot)*16*sin(u/47),y,
          depth+.024*foot+.00052*relief*(1-foot)]);
      }
      columns.push(column);
    }

    // Sun comes from high right. Trace a short horizon across adjacent
    // columns to shade sheltered clefts and the scree under ledges.
    for(let i=1;i<columns.length;i++) {
      const left=columns[i-1],right=columns[i];
      const height=right[9][1]-right[0][1];
      const x=right[0][0];
      const woods=noise(x/48+depth*269);
      for(let k=1;k<levels.length;k++) {
        const rock=k<=9 && height>11;
        const t=levels[k];
        const p=right[k];
        let horizon=0;
        if(rock) {
          for(const step of [1,2,4,7,11,17]){
            const other=columns[i+step];
            if(!other) break;
            const blocker=other[Math.max(0,k-Math.round(step*22/height))];
            horizon=Math.max(horizon,(blocker[2]-p[2])*1900-step*2.4);
          }
        }
        const visibility=1-.72*clamp(horizon/10);
        function facet(a:Point,b:Point,c:Point) {
          const dx=b[0]-a[0],dy=b[1]-a[1],dz=(b[2]-a[2])*1900;
          const ex=c[0]-a[0],ey=c[1]-a[1],ez=(c[2]-a[2])*1900;
          const sign=Math.sign(dx*ey-dy*ex);
          const nx=sign*(dy*ez-dz*ey),ny=sign*(dz*ex-dx*ez),nz=Math.abs(dx*ey-dy*ex);
          const sun=Math.max(0,(nx*.74-ny*.61+nz*.28)/Math.max(.001,Math.hypot(nx,ny,nz)));
          const exposure=visibility*(.27+1.14*sun);
          const ledge=k===6||k===2;
          const moss=ledge && woods>.025;
          const base:Color=moss?[.375,.393,.18]:k<=5?[.50,.475,.442]:[.427,.393,.356];
          const face=tint(base,exposure*(k===3 || k===7 ? .78 : ledge ? .86 : 1));
          const ground=tint([.154,.263,.166],(.83+.39*sun+.35*woods)*(k===10 ? .57 : 1));
          const point=(v:Point):Vertex=>[v,rock?face:ground,rock?2:0,v[0]+v[1]*.11,v[1]];
          triangle(point(a),point(b),point(c));
        }
        facet(left[k-1],right[k-1],p);
        facet(left[k],p,left[k-1]);
        if(x< -80||x>1680) continue;
        if(k===1) stand(right[0],(near?10:6)*(1+.73*woods)*(.38+random()));
        if(rock && k===6 && woods>.1 && random()<.5) stand(p,3+random()*6);
        if((k>=9||(!rock&&k%3===0)) && random()+woods*.54>.14){
          const h=(near?14:9)*(.35+random());
          if(near && k>11) fir(p,h); else stand(p,h);
        }
      }
    }
  }

  divide(.029,[[-240,323,355,3],[123,309,341,2],[320,354,375,0],
    [543,310,318,15],[712,362,381,0],[986,299,336,4],[1210,351,362,1],
    [1425,268,303,12],[1510,289,321,2],[1840,352,370,5]],false);
  divide(.078,[[-240,410,429,1],[48,348,419,7],[174,327,407,21],[244,324,396,13],[276,332,383,6],
    [320,356,393,-4],[427,378,391,6],[501,359,405,14],[615,403,417,4],
    [778,381,408,2],[826,349,398,0],[878,305,382,8],[919,288,403,26],
    [946,283,403,2],[970,289,391,-6],[1005,281,406,10],[1050,295,427,28],
    [1091,323,402,4],[1123,336,398,8],[1190,378,429,20],[1280,415,429,1],
    [1453,369,425,8],[1620,354,428,19],[1840,302,405,8]],false);
  divide(.13,[[-240,372,391,2],[98,361,418,15],[165,351,419,27],[215,357,412,5],
    [286,381,450,14],[342,423,431,1],[516,460,465,5],[656,410,428,9],
    [733,397,456,24],[784,389,439,7],[839,365,444,25],[877,371,428,5],
    [921,426,447,3],[1080,469,472,0],[1200,416,420,12],[1325,366,441,16],
    [1355,324,451,27],[1446,329,421,1],[1567,389,429,21],[1840,410,419,2]],true);
  divide(.191,[[-240,422,427,4],[81,418,424,12],[385,483,486,3],
    [738,449,454,9],[934,490,497,4],[1200,454,461,2],[1393,427,434,12],
    [1840,419,422,4]],true);
  // Keep near-bank placement independent of the ridge tessellation.
  seed=378339515;
  // Uneven rings give each block a different footprint, fractured
  // shoulders and sloped cap. Height zero is the local water plane.
  function boulder(x:number,d:number,r:number,h:number,lift=0) {
    const count=5+Math.floor(random()*5);
    const phase=random()*PI, tilt=(random()-.5)*.8, offset=(random()-.5)*.68;
    const base:Color=tint([.39,.364+random()*.04,.329+random()*.06],.68+random()*.56);
    const rings:Point[][]=[[],[],[]];
    for(let i=0;i<count;i++) {
      const angle=phase+(i+random()*.44)*2*PI/count;
      const radius=.72+random()*.43;
      const a=radius*cos(angle),b=radius*sin(angle);
      const taper=.45+random()*.38;
      rings[0].push([a,-.32,b]);
      rings[1].push([a*.96,.18+random()*.36,b*.96]);
      rings[2].push([a*taper+offset,.82+a*tilt*.4+random()*.16,b*taper]);
    }
    function plane(a:Point,b:Point,c:Point) {
      const dx=b[0]-a[0],dy=b[1]-a[1],dz=b[2]-a[2];
      const ex=c[0]-a[0],ey=c[1]-a[1],ez=c[2]-a[2];
      const nx=dy*ez-dz*ey,ny=dz*ex-dx*ez,nz=dx*ey-dy*ex;
      const sun=Math.max(0,(nx*.54+ny*.82+nz*.14)/Math.max(.001,Math.hypot(nx,ny,nz)));
      const point=([u,v,w]:Point):Vertex=>{
        const depth=d+w*r*.00064;
        const height=h*v+lift;
        return [[x+u*r,490+depth*300-height,depth],tint(base,.61+.71*sun+.17*v),-3,x+u*r,height];
      };
      triangle(point(a),point(b),point(c));
    }
    for(let j=0;j<count;j++){
      const k=(j+1)%count;
      for(let i=0;i<2;i++){
        plane(rings[i][j],rings[i+1][j],rings[i][k]);
        plane(rings[i][k],rings[i+1][j],rings[i+1][k]);
      }
      plane(rings[2][j],[offset,1.04,0],rings[2][k]);
    }
  }
  // Long projecting headlands on either side of the water.
  for(const side of [-1,1]){
    let prev:Point[]=[];
    for(let i=0;i<=135;i++){
      const d=.205+i*.009,row:Point[]=[];
      const inlet=exp(-(((d-(side<0?.59:.41))/.156)**2));
      const shore=side<0 ? 45+480*inlet : 1570-516*inlet;
      for(let j=0;j<=30;j++){
        const u=j*22;
        const x=shore+side*(u+noise(d*37+side)*40+noise(d*133)*11);
        const h=(1-exp(-u/142))*(184+43*sin(d*16)+54*noise(d*14+u/381))
          +clamp(u/46)*(18*noise(d*52+u/47)+8*noise(d*71+u/15));
        const p:Point=[x,490+300*d-h*d,d];
        row.push(p);
        if(!i||!j)continue;
        const a=prev[j-1],b=prev[j],c=row[j-1];
        const sand=j<4;
        const color:Color=sand?[.64,.529,.373]:[.243,.312,.129];
        const shade=tint(color,.88+.18*sin(d*42+u/56)+.14*random());
        const ground=(v:Point):Vertex=>[v,shade,sand?-4:-5,v[0],490+300*v[2]-v[1]];
        quad(ground(a),ground(b),ground(p),ground(c));
        if(j===1 && random()<.29+.32*noise(d*21+side)){
          const r=(6+48*random()**2)*d;
          const X=x-side*(13+random()*18);
          boulder(X,d,r,r*(.26+random()*.74),random()*5);
          for(let m=0;m<3;m++){
            const chip=r*(.09+random()*.33);
            boulder(X+(random()-.5)*3*r,d+.013*random(),chip,.65*chip,random()*3);
          }
        }
        if(j<=2 && random()<.43) {
          const radius=(1+random()*4)*d;
          boulder(x,d+.003,radius,radius*.63,h*d);
        }
        if(x>-160 && x<1760 && j>2 && random()<.34) {
          if(j<11 && random()<.31) alder(p,(46+random()*97)*d);
          else fir(p,(53+random()*183)*d);
        }
        if(j===3 && random()<.52) alder(p,(11+random()*23)*d);
        if((j===1||j===2) && random()<.67){
          const size=(3+random()*10)*d;
          for(let m=0;m<6;m++){
            const X=x+(random()-.5)*size*2.6;
            const color:Color=tint([.396,.412,.135],.62+.53*random());
            triangle(solid([X-size*.23,p[1],d+.002],tint(color,.48)),
              solid([X+size*.23,p[1],d+.002],tint(color,.68)),
              solid([X+size*(random()-.5),p[1]-random()*size,d+.002],color));
          }
        }
      }
      prev=row;
    }
  }
  // Offshore blocks participate in the same reflection pass as the banks.
  for(const [x,d,r,h] of offshore) boulder(x,d,r,h);
  const reflected=data.length/9;
  const water=(x:number,d:number):Vertex=>[[x,490+300*d,d-.0002],[.1,.4,.52],1,x,d];
  // Match the depth-dependent camera transform on the banks.
  for(let i=0;i<36;i++){
    const z=.192+i*.045;
    quad(water(-600,z),water(2200,z),water(2200,z+.045),water(-600,z+.045));
  }
  oak(quad,false);
  // Half-wing outlines in thorax coordinates. The rim and markings
  // fold with the wing, including the two long swallowtail streamers.
  const butterflies = [
    { // Monarch
      span:30, color:[1,.391,.044],
      fore:[[0,-.16],[.28,-.49],[.71,-.82],[.91,-.86],[1,-.77],[.95,-.52],
        [.81,-.26],[.63,-.082],[.38,.02],[0,.04]],
      hind:[[0,.01],[.64,-.12],[.69,.11],[.64,.36],[.51,.51],[.32,.56],[.16,.46],[0,.12]]
    },
    { // Orange sulphur
      span:19, color:[1,.702,.072],
      fore:[[0,-.17],[.32,-.52],[.67,-.71],[.86,-.69],[.98,-.56],[1,-.38],
        [.91,-.16],[.7,.01],[.51,.09],[0,.06]],
      hind:[[0,.01],[.68,-.04],[.76,.19],[.67,.43],[.49,.56],[.27,.54],[.1,.41],[0,.11]]
    },
    { // Western tiger swallowtail
      span:33, color:[1,.887,.31],
      fore:[[0,-.16],[.35,-.58],[.91,-.98],[1,-.94],[.91,-.54],[.83,-.41],
        [.82,-.32],[.72,-.16],[.62,-.06],[0,.04]],
      hind:[[0,.02],[.63,-.12],[.72,.12],[.66,.21],[.67,.32],[.54,.39],
        [.47,.52],[.34,.48],[.25,.56],[.13,.47],[0,.12]]
    }
  ] as const;
  const ink:Color=[.065,.055,.052];
  butterflies.forEach(({span,color,fore,hind},index)=>{
    for(const side of [-1,1]){
      const wing=(x:number,y:number,c:readonly number[]):Vertex=>
        [[side*x*span,y*span,index],[c[0],c[1],c[2]],5,x,y];
      for(const outline of [hind,fore]){
        const cy=outline===hind ? .18:-.24;
        const rim=index===1 && outline===hind ? .91:.79;
        const inside=([x,y]:readonly number[])=>wing(mix(.33,x,rim),mix(cy,y,rim),color);
        for(let j=1;j<outline.length;j++){
          const from=outline[j-1],to=outline[j];
          triangle(wing(.33,cy,color),inside(from),inside(to));
          quad(inside(from),inside(to),wing(to[0],to[1],ink),wing(from[0],from[1],ink));
        }
      }
      if(index===2) {
        quad(wing(.365,.39,ink),wing(.474,.41,ink),wing(.414,.86,ink),wing(.36,.95,ink));
      }
      // Abdomen and antennae.
      quad(wing(0,-.31,ink),wing(.051,-.18,ink),wing(.039,.11,ink),wing(0,.38,ink));
      triangle(wing(0,-.18,ink),wing(.028,-.19,ink),wing(.164,-.49,ink));
    }
  });
  // One oversized triangle for the light shafts behind the foreground.
  const screen=data.length/9;
  for(const [x,y] of [[-1,-1],[3,-1],[-1,3]]) data.push(x,y,0,0,0,0,6,0,0);
  return {mesh:new Float32Array(data),reflected,screen};
}

function oak(quad:(a:Vertex,b:Vertex,c:Vertex,d:Vertex)=>void,night:boolean) {
  let seed=426;
  function random() {
    seed=(Math.imul(1664525,seed)+1013904223)>>>0;
    return seed/4294967296;
  }
  // The oak is built from closed rings in planes perpendicular to each
  // limb. Bark coordinates follow the grain around bends and up forks.
  type Joint=[number,number,number,number];
  function limb(nodes:Joint[]) {
    const sides=nodes[0][3]>15?28:9;
    let prev:Vertex[]=[],length=0;
    nodes.forEach(([x,y,z,r],i)=>{
      const a=nodes[Math.max(0,i-1)],b=nodes[Math.min(nodes.length-1,i+1)];
      const dx=b[0]-a[0],dy=b[1]-a[1],dz=b[2]-a[2];
      const xy=Math.hypot(dx,dy),len=Math.hypot(xy,dz);
      length+=Math.hypot(x-a[0],y-a[1],z-a[2]);
      const ring:Vertex[]=[];
      for(let j=0;j<=sides;j++){
        const angle=j*PI*2/sides,cs=cos(angle),sn=sin(angle);
        const nx=(-dy*cs-dx*dz/len*sn)/xy,ny=(dx*cs-dy*dz/len*sn)/xy,nz=xy/len*sn;
        const radius=r*(1+.043*sin(7*angle+i*.65)+.024*sin(11*angle-i));
        const p:Point=[x+radius*nx,y+radius*ny,z+radius*nz];
        const l=.55+.69*Math.max(0,-.48*nx-.81*ny+.29*nz);
        const v:Vertex=[p,[l,-ny,r],3,length,angle*nodes[0][3]];
        ring.push(v);
        if(i&&j) quad(prev[j-1],prev[j],v,ring[j-1]);
      }
      prev=ring;
    });
  }
  // Rounded lobes on either side of a folded midrib. Each rosette
  // shares a twig but the blades have different pitch and azimuth.
  function leaf(x:number,y:number,z:number,a:number,size:number) {
    const tilt=random()*1.5-.75, pitch=random()*1.9-.95;
    const green:Color=tint([.228+random()*.165,.405+random()*.182,.113],.58+.7*random());
    const outline=[0,.08,.17,.19,.12,.24,.27,.24,.16,.28,.29,.25,.15,.19,.16,.1,0];
    for(const side of [-1,1]) {
      const blade=(t:number,w:number):Vertex=>{
        const s=t*size,u=w*size*side;
        const p:Point=[x+cos(a)*s-sin(a)*u*cos(tilt),y+sin(a)*s+cos(a)*u*cos(tilt)+t*t*size*.13,
          z+s*pitch+u*sin(tilt)+Math.abs(u)*.38];
        return [p,tint(green,(.85+.21*side*tilt)*(1+.32*t)),4,t,w];
      };
      let left=blade(0,0),right=left;
      for(let i=1;i<outline.length;i++){
        const t=i/(outline.length-1),l=blade(t,0),r=blade(t,outline[i]);
        quad(left,right,r,l);left=l;right=r;
      }
    }
  }
  if (night) {
    // Interpolate the centre and radius together. The large limbs swell at
    // forks and ease into their twigs instead of joining straight segments.
    function bough(points: Joint[]) {
      const rings: Joint[] = [];
      for(let i=0;i<points.length-1;i++) {
        const a=points[Math.max(i-1,0)], b=points[i], c=points[i+1];
        const d=points[Math.min(i+2,points.length-1)];
        const steps=Math.max(2,Math.ceil(Math.hypot(c[0]-b[0],c[1]-b[1])/14));
        for(let j=0;j<steps;j++) {
          const t=j/steps;
          const curve=(k:number)=> b[k]+.5*t*((c[k]-a[k])+t*((2*a[k]-5*b[k]+4*c[k]-d[k])
            +t*(3*(b[k]-c[k])+d[k]-a[k])));
          rings.push([curve(0),curve(1),curve(2),Math.max(.5,curve(3))]);
        }
      }
      limb([...rings,points[points.length-1]]);
    }
    // Alternate lateral shoots along a bent leader. Every leaf begins at
    // an actual joint. Its midrib stays anchored when the blade flutters.
    function shoot(start: Joint, angle: number, length: number, size: number) {
      const joints: Joint[]=[start];
      let a=angle;
      for(let i=1;i<=5;i++) {
        a+=(random()-.5)*.75;
        const [x,y,z]=joints[i-1], step=length*(.16+.08*random());
        const X=x+step*cos(a),Y=y+step*sin(a),Z=z+step*(random()-.5);
        joints.push([X,Y,Z,mix(start[3],.58,i/5)]);
        if(i===1) continue;
        const side=i%2 ? 1:-1;
        const dir=a+side*(.52+random()*.84);
        const reach=length*(.13+random()*.23);
        const tip:Joint=[X+cos(dir)*reach,Y+sin(dir)*reach,Z+reach*(random()-.5),.48];
        const bend=reach*.105*side;
        limb([[X,Y,Z,1.4],[(X+tip[0])*.5-bend*sin(dir),(Y+tip[1])*.5+bend*cos(dir),
          (Z+tip[2])*.5,.93],tip]);
        for(let k=-1;k<=1;k++) leaf(tip[0],tip[1],tip[2],dir+k*.95+random()*.4,size*(.55+random()*.62));
        if(i>=3) leaf(X,Y,Z,a-side*.92,size*(.67+random()*.4));
      }
      bough(joints);
    }
    // The saddle below the seated cat stays level at y=635. The rest
    // of the oak curls forward over the gorge, then divides below it.
    bough([[1730,776,-55,125],[1560,732,-35,96],[1455,712,-19,73],
      [1350,695,-8,55],[1260,686,0,53],[1180,682,5,46],[1108,694,15,43],
      [1045,707,25,36],[968,741,33,30],[898,748,44,25],[834,725,58,22],
      [778,719,58,17],[732,705,51,12],[688,676,48,7],[659,632,42,3]]);
    bough([[828,724,57,16],[784,750,68,12],[739,788,80,8],[694,796,79,5],[673,811,75,3],[657,827,72,2]]);
    bough([[737,706,49,9],[687,702,40,6],[648,720,32,3],[627,719,25,2],[616,716,20,1]]);
    bough([[905,745,44,15],[879,782,39,9],[845,801,31,6],[824,843,24,2]]);
    shoot([661,636,42,4],-2.27,62,25);
    shoot([687,676,48,3],-1.49,54,20);
    shoot([648,720,32,3],-2.74,75,26);
    shoot([616,716,20,2],2.02,53,20);
    shoot([740,788,80,3],2.04,85,24);
    shoot([659,826,72,3],2.81,78,24);
    shoot([695,796,79,3],-2.23,48,19);
    shoot([845,801,31,3],1.07,72,22);
    shoot([824,843,24,2],2.49,53,21);
    // High branches frame the sky, leaving the galaxy and the cat's
    // sightline clear. The two sides occupy different depth planes.
    bough([[1750,953,-88,146],[1624,710,-81,112],[1587,545,-78,78],
      [1627,393,-60,74],[1561,227,-43,66],[1558,57,-26,54],[1648,-124,8,41]]);
    bough([[1589,275,-45,55],[1472,218,-27,40],[1405,147,-4,33],
      [1341,102,13,22],[1273,4,25,14],[1180,-30,30,7]]);
    bough([[1420,160,-5,28],[1392,73,-2,19],[1407,-15,6,12],[1396,-89,13,8]]);
    bough([[1297,37,24,13],[1226,39,44,9],[1138,12,60,6],[1058,41,77,3]]);
    bough([[1218,36,44,6],[1171,90,39,4],[1101,112,33,2]]);
    bough([[-55,125,21,37],[65,48,32,18],[112,17,41,13],[219,-5,46,9],[377,-28,54,5]]);
    bough([[112,17,41,9],[174,70,32,6],[233,78,23,4],[289,116,16,2]]);
    for(const node of [[65,48,32],[112,17,41],[174,70,32],[233,78,23],[289,116,16],
      [219,-5,46],[300,-18,50],[377,-28,54],[1058,41,77],[1138,12,60],[1171,90,39],
      [1101,112,33],[1226,39,44],[1273,4,25],[1407,-15,6],[1558,57,-26]] as Point[]) {
      for(let j=0;j<3;j++) shoot([...node,3.5],.36+j*1.36,44+random()*63,24+random()*14);
    }
    return;
  }

  limb([[1710,700,-38,110],[1560,714,-20,87],[1460,695,-8,72],
    [1365,693,-3,65],[1240,689,0,61],[1130,681,4,54],[1050,676,15,44],
    [963,707,34,38],[900,710,37,32],[821,669,33,25],[735,661,10,18],
    [688,625,-16,12],[657,562,-24,7],[617,532,-41,2]]);
  limb([[1665,700,-118,108],[1608,510,-90,88],[1640,321,-68,86],
    [1583,182,-63,75],[1470,70,-42,56],[1440,-109,20,48]]);
  limb([[1576,180,-56,52],[1430,109,-24,34],[1390,54,12,25],[1220,5,34,12],[1080,-45,22,5]]);
  limb([[811,670,32,17],[745,710,54,12],[694,705,53,8],[634,745,32,3]]);
  limb([[888,706,30,16],[824,758,-14,10],[774,781,-40,5],[747,831,-46,2]]);

  function spray(x:number,y:number,z:number,a:number,size:number) {
    for(let j=0;j<6;j++){
      const angle=a+(random()-.5)*2.65,len=size*(.45+random()*.64);
      const X=x+cos(angle)*len,Y=y+sin(angle)*len,Z=z+random()*65-33;
      limb([[x,y,z,3.3],[(x+X)/2+7,(y+Y)/2,z,1.8],[X,Y,Z,.6]]);
      for(let k=0;k<7;k++)leaf(X,Y,Z,angle+(k-3)*.76,23+random()*27);
    }
  }
  spray(618,532,-41,3.8,76);spray(660,563,-24,5.1,65);
  spray(690,626,-16,3,83);spray(634,745,32,2.8,68);
  spray(748,829,-46,2,55);spray(1390,54,12,2.2,106);
  limb([[-63,119,21,38],[92,31,32,22],[172,33,34,19],[262,-15,35,11],[388,-41,64,6]]);
  for(const x of [15,100,170,270,361,1100,1215,1310,1475,1560])
    spray(x,x<193?32:-13,34,1.56,74+random()*60);
}

function nightTree() {
  const data:number[]=[];
  oak((a,b,c,d)=>{
    for (const [p,color,kind,u,v] of [a,b,c,a,c,d]) data.push(...p,...color,kind,u,v);
  },true);
  return {mesh:new Float32Array(data),screen:data.length/9,reflected:0};
}

const vertex=`
attribute vec3 position;
attribute vec3 color;
attribute vec3 material;
uniform vec3 camera;
uniform bool mirror;
uniform float time;
varying vec3 shade;
varying vec3 surface;
varying vec3 world;
void main() {
  vec3 p=position;
  shade=color;
  surface=material;
  world=p;
  if(material.x>5.5) {
    gl_Position=vec4(p.xy,-.35,1.);
    return;
  }
  if(material.x>4.5) {
    float id=p.z;
    float phase=time*(id<.5 ? .41 : id<1.5 ? .62 : .353)+id*2.15;
    float rate=id<.5 ? 15. : id<1.5 ? 23. : 13.;
    float glide=id>1.5 ? .8*smoothstep(.48,.93,sin(phase*4.)) : 0.;
    float flap=.23+(.93-glide)*sin(time*rate+id+.32*sin(phase*5.));
    float roll=.51*sin(phase*2.31)+.125;
    vec2 wing=vec2(p.x*cos(flap),p.y*.86-abs(p.x)*sin(flap)*.48);
    p.xy=mat2(cos(roll),sin(roll),-sin(roll),cos(roll))*wing;
    p.xy+=vec2(1080.+194.*sin(phase)+41.*cos(phase*2.3),
               301.+62.*cos(phase*1.5)+20.*sin(phase*4.1)+32.*id);
    p.z=-.95+.005*id-.0006*abs(position.x)*sin(flap);
    shade*=.86+.17*cos(flap+roll);
  } else if(material.x<2.5) {
    if(mirror) p.y=2.*(490.+300.*p.z)-p.y;
    float distance=1.-smoothstep(.1,1.36,p.z);
    p.xy=mix(p.xy,camera.xy,camera.z*distance);
    p.z=.86-p.z*.73;
  } else {
    p.xy+=(p.z-30.)*(vec2(800.,450.)-camera.xy)*.00036;
    if(material.x>3.5) {
      p.y+=material.y*2.6*sin(time*1.45+p.x*.021+p.z*.016);
      p.x+=material.y*1.4*sin(time*1.72+p.y*.033);
    }
    p.z=-.64-p.z*.0016;
  }
  gl_Position=vec4(p.x/800.-1.,1.-p.y/450.,p.z,1.);
}`;
const wood=`
float n(vec2 p){return texture2D(grain,p/256.).r;}
float bark(vec2 p) {
  float grain=n(p*vec2(.032,.137))+.47*n(p*vec2(.091,.32));
  float groove=abs(grain-.68+.13*n(p*.177));
  float plate=smoothstep(.014,.165,groove);
  float cracks=smoothstep(.68,.91,n(p*vec2(.16,.051)));
  return .14+.72*plate-.22*cracks+.13*(grain-.75);
}
`;

const moonlight=`
precision highp float;
varying vec3 shade;
varying vec3 surface;
varying vec3 world;
uniform sampler2D grain;
${wood}
void main(){
  vec2 uv=surface.yz;
  vec3 c=vec3(.009,.016,.054);
  if(surface.x<3.5) {
    vec2 p=uv*vec2(1.,.72);
    p.y+=19.*n(uv*vec2(.011,.023))+7.*n(uv*.054)+2.6*n(uv*.23);
    float grainLight=smoothstep(.15,.83,bark(p));
    float lit=smoothstep(.43,1.,shade.y);
    float rim=smoothstep(.93,1.,shade.y);
    float contact=smoothstep(.48,1.12,length((world.xy-vec2(1256.,632.))/vec2(113.,51.)));
    float light=(lit*(.18+.36*grainLight)+.51*rim)*contact;
    c+=vec3(.064,.145,.198)*light*(.62+.38*n(world.xy*.023));
  } else {
    float vein=1.-smoothstep(.004,.026,uv.y);
    float glint=pow(shade.g,3.)+.12*vein;
    c+=vec3(.036,.089,.119)*glint;
  }
  gl_FragColor=vec4(c,1.);
}`;

const fragment=`
precision highp float;
varying vec3 shade;
varying vec3 surface;
varying vec3 world;
uniform float time;
uniform bool mirror;
uniform sampler2D grain;
uniform sampler2D reflection;
uniform vec4 offshore[2];
uniform sampler2D canopy;
uniform vec2 resolution;
${wood}
// Project the animated canopy from the upper-right sun. Sample a
// widening penumbra so the downstream shafts stay soft at every zoom.
vec4 sunlight(vec2 pixel) {
  vec2 delta=pixel-vec2(1168.,34.);
  float radius=length(delta);
  vec2 dir=delta/max(1.,radius);
  vec2 crossRay=vec2(-dir.y,dir.x);
  float angle=atan(dir.x,dir.y);
  float field=exp(-1.38*(angle+1.01)*(angle+1.01));
  float pulse=.5+.5*sin(.64*time+angle*8.+.42*sin(time*.87));
  float openness=0.;
  for(int i=0;i<12;i++){
    float k=(float(i)+.5)/12.;
    vec2 pos=vec2(1168.,34.)+dir*mix(16.,135.,k);
    pos+=crossRay*(k-.5)*9.;
    vec2 uv=vec2((pos.x-576.)/1024.,1.-pos.y/256.);
    openness+=1.-texture2D(canopy,uv,2.8).a;
  }
  openness/=12.;
  float veil=n(vec2(angle*11.+time*.083,time*.135));
  float band=n(vec2(angle*34.+.42*sin(time*.57),time*.16));
  float shafts=field*smoothstep(.13,.98,openness)*(.29+.32*veil+.39*band);
  float strength=shafts*(.52+.18*pulse)*exp(-radius*.00128);
  float streak=angle+1.07+.014*sin(.49*time);
  strength+=.155*exp(-radius*.00096)*(.35+.65*pulse)*(.36+.64*openness)
    *(exp(-1800.*streak*streak)+.62*exp(-4100.*(streak+.064)*(streak+.064)));
  strength+=.53*exp(-radius*.008);
  return vec4(vec3(1.,.973,.758),1.)*min(.86,strength);
}
// Warm where the sun falls, cool where it does not, and a little deeper.
vec3 grade(vec3 c){
  float l=dot(c,vec3(.3,.59,.11));
  c=max(vec3(0.),mix(vec3(l),c,1.10));
  c*=mix(vec3(.84,.97,1.14),vec3(1.14,1.06,.90),smoothstep(.12,.58,l));
  vec3 s=min(c,vec3(1.));
  return mix(c,s*s*(3.-2.*s),.42)*1.07;
}
void main(){
  if(surface.x>5.5){
    gl_FragColor=sunlight(vec2(gl_FragCoord.x,resolution.y-gl_FragCoord.y));
    return;
  }
  vec3 c=shade;
  vec2 uv=surface.yz;
  if(surface.x<2.5){
    if(surface.x< -3.5) {
      // The moist strip at the waterline grades into dry sand and gravel.
      vec2 soil=vec2(world.x,.75*world.y+137.*world.z);
      float grit=n(soil*.91);
      float clod=n(soil*.29);
      float patches=n(soil*.046)+.46*n(soil*.137);
      float height=uv.y/max(.36,world.z);
      float wet=smoothstep(1.,15.,height+4.*patches);
      // Cut the turf into uneven shelves, loose tufts and exposed roots.
      float edge=height-45.+52.*(patches-.69)+14.*(clod-.5)+6.*(grit-.5);
      float grass=smoothstep(-1.,1.4,edge);
      float ledge=smoothstep(-9.,-2.,edge)*(1.-grass);
      float stones=clod+.49*grit;
      float rut=n(soil*vec2(.068,.182)+patches*.47);
      vec3 sand=mix(vec3(.715,.61,.446),vec3(.417,.282,.18),smoothstep(8.,51.,height+12.*rut));
      sand*=.44+.44*wet+.29*(grit-.5)+.26*patches+.21*(rut-.5);
      sand-=.22*smoothstep(.91,1.11,stones);
      sand+=.26*smoothstep(1.08,1.29,stones);
      sand*=1.-.29*ledge;
      vec3 turf=mix(vec3(.148,.197,.081),vec3(.395,.428,.15),clod);
      turf*=.56+.32*patches+.54*grit;
      turf+=.087*(1.-smoothstep(1.,7.,edge));
      float canopy=n(soil*vec2(.018,.049))+.32*patches;
      float shadow=smoothstep(.41,.83,canopy)*smoothstep(16.,64.,height);
      c=mix(sand,turf,grass)*mix(vec3(1.),vec3(.42,.52,.61),shadow);
      c*=.83+.31*shade.r;
    } else if(surface.x< -2.5) {
      // Mineral flecks and darker wet faces on the shoreline rocks.
      float chips=n(uv*.22)+.48*n(uv*.87);
      c*=.63+.41*chips+.18*n(uv*.06);
      c*=.39+.61*smoothstep(.3,4.5,uv.y+chips);
      c*=.83+.26*n(uv*vec2(.07,.21));
      c+=.14*smoothstep(1.06,1.31,chips);
    } else if(surface.x< -1.5) {
      float fine=n(world.xy*.62), clump=n(world.xy*.167);
      float r=length(uv)+.26*(fine-.5)+.28*(clump-.5);
      if(r>.83) discard;
      float rim=smoothstep(.23,.77,r);
      c*=.83+.33*(uv.x-uv.y)+.55*(fine-.5)+.57*(clump-.5);
      c+=vec3(.19,.153,.016)*rim*max(0.,uv.x-uv.y);
    } else if(surface.x<-.5) {
      float u=abs(uv.x), t=uv.y;
      float id=floor(world.z*2000.+.25);
      float tuft=n(vec2(t*31.,id+sign(uv.x)*14.));
      float needles=n(uv*vec2(31.,94.)+id);
      float b=t+u*.084-.16*u*u+.028*needles;
      float tips=n(vec2(b*17.,id+sign(uv.x)));
      float frond=fract(b*15.+id*.23);
      float edge=pow(t,.49+.52*fract(id*.287))*(.21+.64*tips+.4*tuft+.18*needles);
      edge*=.49+.84*frond;
      if(u<.028*t) c=vec3(.21,.151,.109);
      else if(u>edge || t>.77+.12*tuft || needles<.38*u) discard;
      else c*=.31+.37*needles+.49*tips+.35*uv.x+.38*(1.-t)+.26*frond;
    } else if(surface.x>.5 && surface.x<1.5) {
      // Unproject onto the river plane so wavelengths shrink with distance.
      float z=max(.2,world.z);
      float nearWater=smoothstep(.2,1.42,z);
      vec2 p=vec2((world.x-800.)*.016,-46.)/(z+.26);
      vec2 drift=vec2(.25,-.32)*time;
      float wind=.38+.62*n(p*.15+drift*.11);
      float swell=n(p+drift)-.5;
      vec2 q=vec2(p.x,p.y*2.7)+swell*.83;
      float a=n(q*vec2(2.4,1.7)+drift*1.64)-.5;
      float b=n(q*vec2(4.3,3.8)-vec2(.51,.61)*time)-.5;
      float fine=n(q*vec2(8.,6.)+vec2(-.68,1.25)*time)-.5;
      float chop=n(q*vec2(13.3,14.)+drift*2.8)-.5;
      fine=mix(.53*fine,fine+.84*chop,nearWater);
      float slope=wind*(swell*.49+a+.68*b+.32*fine);
      vec2 normal=vec2(.42*swell+.23*b,slope);
      vec2 pixel=gl_FragCoord.xy/resolution;
      vec2 shift=normal*vec2(.018,.052)*(.19+nearWater);
      // Reflection alpha stores the distance to the mirrored bank.
      float shore=texture2D(reflection,pixel).a*1.6;
      float depth=max(0.,z-shore);
      float shallow=(1.-smoothstep(.0,.12,depth))*smoothstep(.26,.44,z);
      vec3 reflected=texture2D(reflection,pixel+shift*(1.-.59*shallow)).rgb;
      vec3 bed=mix(vec3(.027,.285,.31),vec3(.246,.461,.365),shallow);
      float grazing=clamp(.12+.47*nearWater-.34*slope,.015,.93);
      float fresnel=.13+.82*pow(1.-grazing,4.);
      c=mix(bed,reflected,.24+.74*fresnel);
      c+=vec3(.087,.137,.15)*slope;
      c*=1.-.33*shallow;
      // Short broken ripples where the river laps at the offshore rocks.
      float bank=2.;
      for(int i=0;i<2;i++){
        vec4 rock=offshore[i];
        vec2 delta=world.xy-vec2(rock.x,490.+300.*rock.y);
        bank=min(bank,length(delta/rock.z*vec2(1.,4.9))+.19*a);
      }
      c*=.55+.45*smoothstep(.85,1.47,bank);
      c+=vec3(.52,.66,.61)*(.52+b)*(1.-smoothstep(.0,.14,abs(bank-1.1-.065*sin(2.*time))));
      // A broken path of sunlight, strongest on the sun-facing ripples.
      float sun=(world.x-1140.)/(140.+180.*z);
      float path=exp(-sun*sun*1.54);
      float sparkle=smoothstep(.32,.63,slope+.27*fine);
      c+=vec3(1.,.95,.76)*path*(.042+sparkle*1.27);
      c+=vec3(.037,.052,.053)*fine*nearWater;
      c+=vec3(.47,.61,.57)*smoothstep(.56,.82,slope+.24*fine)*nearWater;
      gl_FragColor=vec4(grade(c),1.);
      return;
    } else if(surface.x>1.5){
      // Steep fractures terminate at a bed boundary. Short cross
      // fractures and mineral staining vary between successive flows.
      vec2 p=uv;
      float bed=p.y+.071*p.x+4.*n(p*.049)+1.3*n(p*.28);
      p.x+=3.*n(p*.083)+.71*n(p*.54)+floor(bed/23.)*4.;
      float joint=n(p*vec2(.18,.021))+.38*n(p*vec2(.49,.079));
      float detail=n(p*.73)+.42*n(p*.19);
      float cracks=smoothstep(.85,1.16,joint+.11*detail);
      float seam=abs(fract(bed*.064)-.5);
      // Offset columns across successive flows. A narrow sunlit bevel
      // catches the light beside the shaded fracture, fading into intact rock.
      float layer=floor(bed/17.);
      float split=fract(p.x*.081+.24*n(p*.055)+layer*.39)-.5;
      float broken=smoothstep(.29,.75,n(p*vec2(.047,.078))+.16*detail);
      float cut=1.-smoothstep(.017,.103,abs(split));
      float lip=1.-smoothstep(.018,.112,abs(split+.096));
      c*=1.+broken*(.20*lip-.34*cut);
      // Whole faces turn toward the sun or away from it.
      float face=n(vec2(p.x*.021+3.,p.y*.006))+.35*n(p*vec2(.07,.012));
      c*=mix(vec3(.66,.73,.85),vec3(1.34,1.20,.98),smoothstep(.42,.86,face));
      // Weathering below fractured ledges leaves cool, uneven streaks.
      float stain=smoothstep(.52,.91,n(p*vec2(.11,.018))+.12*detail);
      c*=mix(vec3(1.),vec3(.69,.74,.79),stain);
      c*=.82+.4*detail;
      c*=1.-.40*cracks-.22*(1.-smoothstep(.012,.093,seam))*n(p*.065);
      c+=vec3(.135,.107,.072)*smoothstep(.67,.94,n(p*.066)+detail*.16);
    } else {
      c*=.66+.35*n(world.xy*.126)+.24*n(world.xy*.5)+.17*n(world.xy*.032);
      // Break up the transition from wooded talus to the cliff lip.
      float trees=n(world.xy*vec2(.48,.069))+.53*n(world.xy*.38);
      c*=1.-.26*smoothstep(.77,1.26,trees);
    }
    // The shadows of the clouds move over the far slopes.
    if(world.z<.34) {
      float passing=n(vec2(world.x*.021-time*.10,world.y*.034+world.x*.006))*.7+n(vec2(world.x*.055-time*.16,world.y*.09))*.3;
      c*=mix(vec3(.62,.70,.82),vec3(1.24,1.18,1.02),smoothstep(.34,.62,passing));
    }
    float fog=.49*exp(-world.z*5.4)+.032;
    fog+=.085*smoothstep(360.,550.,world.y)*(1.-smoothstep(.15,.32,world.z));
    c=mix(c,vec3(.66,.81,.88),fog);
  } else if(surface.x<3.5) {
    // Long furrows break into short interlocking plates around the
    // circumference. Sample both sides of the cracks for raking light.
    vec2 p=uv*vec2(1.,.72);
    p.y+=21.*n(uv*vec2(.011,.023))+8.*n(uv*.054)+2.6*n(uv*.23);
    p.x+=12.*n(uv*vec2(.016,.064));
    float relief=bark(p);
    float slope=bark(p+vec2(.4,1.4))-bark(p-vec2(.4,1.4));
    float fleck=n(uv*.89)-.5;
    c=mix(vec3(.157,.119,.089),vec3(.595,.527,.431),relief);
    c+=.157*slope+.226*fleck+.13*(n(p*.11)-.5);
    float moss=smoothstep(.43,.82,n(uv*.048)+.25*fleck+.27*n(uv*.28))*smoothstep(.42,.96,shade.y);
    c=mix(c,vec3(.42,.495,.112)*(.78+.72*fleck+.24*relief),moss);
    float lichen=smoothstep(.853,1.065,n(uv*.066)+.31*n(uv*.4));
    c=mix(c,vec3(.689,.704,.526),.69*lichen);
    vec2 shadow=(world.xy-vec2(1250.,630.))/vec2(163.,57.);
    vec2 paw=(world.xy-vec2(1196.,661.))/vec2(29.,18.);
    c*=.61+.39*smoothstep(.35,1.1,length(paw));
    // Sky light reaches the mossy crest. The underside only picks up
    // a cool bounce from the river and deepens around the smaller forks.
    c*=mix(vec3(.32,.36,.45),vec3(1.),smoothstep(-.86,.12,shade.y));
    c*=shade.x*(.87+.22*n(world.xy*.021))*(.29+.71*smoothstep(.63,1.17,length(shadow)));
  } else if(surface.x<4.5) {
    c+=vec3(.19,.16,.05)*(1.-smoothstep(.0,.018,uv.y));
    float vein=abs(fract(uv.x*5.-uv.y*2.5)-.5);
    c+=vec3(.096,.09,.042)*(1.-smoothstep(.01,.09,vein))*smoothstep(.02,.12,uv.y);
    c*=.75+.23*n(world.xy*.07)+.19*n(world.xy*.35);
  } else {
    // Wing coordinates are independent of the hinge angle.
    float x=uv.x,y=uv.y;
    vec3 black=vec3(.048,.042,.036);
    if(world.z<.5) {
      // Branching black veins and pale spots near the monarch's apex.
      float vein=abs(fract(atan(y+.063,x-.02)*4.3+.35*x)-.5);
      c=mix(black,c,smoothstep(.036,.105,vein));
      c=mix(c,black,1.-smoothstep(.011,.046,abs(y+.28*x-.064)));
      float tip=smoothstep(.83,.965,x-.23*y);
      c=mix(c,black,tip);
      float spots=min(length(uv-vec2(.864,-.706)),length(uv-vec2(.795,-.562)));
      spots=min(spots,min(length(uv-vec2(.685,-.641)),length(uv-vec2(.575,.345))));
      c=mix(c,vec3(1.,.96,.785),1.-smoothstep(.034,.062,spots));
    } else if(world.z<1.5) {
      float orange=1.-smoothstep(.14,.55,length(uv-vec2(.53,-.19)));
      c.g*=1.-.34*orange;
      c=mix(c,black,1.-smoothstep(.057,.098,length(uv-vec2(.47,-.29))));
      c=mix(c,vec3(1.,.49,.052),1.-smoothstep(.049,.096,length(uv-vec2(.39,.247))));
    } else {
      float bar=abs(fract((x-.31*y)*4.56+.18)-.5);
      float width=.26*smoothstep(.0,.55,-y+.11);
      c=mix(c,black,1.-smoothstep(width,width+.045,bar));
      if(y>.31 && x>.25) c=black;
      float blue=min(length(uv-vec2(.445,.388)),length(uv-vec2(.567,.293)));
      c=mix(c,vec3(.22,.67,.97),1.-smoothstep(.037,.076,blue));
      c=mix(c,vec3(1.,.388,.026),1.-smoothstep(.038,.075,length(uv-vec2(.245,.442))));
    }
    if(x<.052) c=black;
  }
  gl_FragColor=mirror ? vec4(c,world.z/1.6) : vec4(grade(c),1.);
}`;

// Share the immutable geometry between scene toggles, but release GPU
// resources whenever the dashboard changes scenes.
let model:ReturnType<typeof landscape> | undefined;
let tree:ReturnType<typeof nightTree> | undefined;
export function gorge(canvas:HTMLCanvasElement,night=false) {
  const gl=canvas.getContext("webgl",{alpha:true,antialias:true});
  if(!gl) return;
  const program=gl.createProgram()!;
  for(const [type,source] of [[gl.VERTEX_SHADER,vertex],[gl.FRAGMENT_SHADER,night ? moonlight : fragment]] as const) {
    const shader=gl.createShader(type)!;
    gl.shaderSource(shader,source);
    gl.compileShader(shader);
    gl.attachShader(program,shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if(!gl.getProgramParameter(program,gl.LINK_STATUS)) {
    gl.deleteProgram(program);
    return;
  }
  gl.useProgram(program);
  const buffer=gl.createBuffer();
  gl.bindBuffer(gl.ARRAY_BUFFER,buffer);
  const {mesh,reflected,screen}=night ? (tree??=nightTree()) : (model??=landscape());
  gl.bufferData(gl.ARRAY_BUFFER,mesh,gl.STATIC_DRAW);
  for(const [i,name] of ["position","color","material"].entries()){
    const location=gl.getAttribLocation(program,name);
    gl.enableVertexAttribArray(location);
    gl.vertexAttribPointer(location,3,gl.FLOAT,false,36,i*12);
  }
  const texture=gl.createTexture();
  gl.activeTexture(gl.TEXTURE0);
  gl.bindTexture(gl.TEXTURE_2D,texture);
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
  let seed=19;
  const noise=Uint8Array.from({length:65536},()=>{
    seed=(Math.imul(seed,1664525)+1013904223)>>>0;
    return seed>>>24;
  });
  gl.texImage2D(gl.TEXTURE_2D,0,gl.LUMINANCE,256,256,0,gl.LUMINANCE,gl.UNSIGNED_BYTE,noise);
  const camera=gl.getUniformLocation(program,"camera"),time=gl.getUniformLocation(program,"time");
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
  const disposeMesh = () => {
    gl.deleteBuffer(buffer);
    gl.deleteTexture(texture);
    gl.deleteProgram(program);
  }
  if(night) return {
    draw(seconds:number) {
      if(!positionCamera(seconds)) return;
      gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);
      gl.drawArrays(gl.TRIANGLES,0,screen);
    },
    dispose() {
      disposeMesh();
      if (!canvas.isConnected) gl.getExtension("WEBGL_lose_context")?.loseContext();
    }
  };
  gl.uniform2f(gl.getUniformLocation(program,"resolution"),canvas.width,canvas.height);
  gl.uniform4fv(gl.getUniformLocation(program,"offshore[0]"),offshore.flat());
  const mirror=gl.getUniformLocation(program,"mirror");
  const reflection=gl.createTexture();
  gl.activeTexture(gl.TEXTURE1);
  gl.bindTexture(gl.TEXTURE_2D,reflection);
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,canvas.width,canvas.height,0,gl.RGBA,gl.UNSIGNED_BYTE,null);
  gl.uniform1i(gl.getUniformLocation(program,"reflection"),1);
  // Reuse the alpha of the upper canopy. Its power-of-two crop supports
  // filtered mip levels even with the dashboard's WebGL 1 context.
  const canopy=gl.createTexture();
  gl.activeTexture(gl.TEXTURE2);
  gl.bindTexture(gl.TEXTURE_2D,canopy);
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.LINEAR_MIPMAP_LINEAR);
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,1024,256,0,gl.RGBA,gl.UNSIGNED_BYTE,null);
  gl.generateMipmap(gl.TEXTURE_2D);
  gl.uniform1i(gl.getUniformLocation(program,"canopy"),2);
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
    dispose(){
      disposeMesh();
      gl.deleteTexture(canopy);
      gl.deleteTexture(reflection);
      if (!canvas.isConnected) gl.getExtension("WEBGL_lose_context")?.loseContext();
    }
  };
}
