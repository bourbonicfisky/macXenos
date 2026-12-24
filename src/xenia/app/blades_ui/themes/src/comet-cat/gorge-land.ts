import { builder, clamp, mix, noise, tint, type Color, type Point, type Vertex } from "./gorge-geometry";
import { oak } from "./gorge-oak";
import { randomFrom } from "./webgl";

const { sin,cos,PI,exp } = Math;

// Center, inverse distance, radius and exposed height. Share the
// geometry with the water shader so the ripples follow the waterline.
export const offshore = [[328,.947,39,24],[391,.893,21,9]] as const;

/** The gorge by day: banks and forest, then the river, oak and butterflies. */
export function landscape() {
  const {data,triangle,quad}=builder();
  let random=randomFrom(414);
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
  random=randomFrom(378339515);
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
