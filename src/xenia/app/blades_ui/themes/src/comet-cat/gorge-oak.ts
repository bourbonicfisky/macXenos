// The oak Cosmic rests on: whole by day, a framed close-up at night.
import { builder, mix, tint, type Color, type Point, type Quad, type Vertex } from "./gorge-geometry";
import { randomFrom } from "./webgl";

const { sin,cos,PI } = Math;

export function oak(quad:Quad,night:boolean) {
  const random=randomFrom(426);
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
    // The saddle below Cosmic stays level at y=635. The rest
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
    // High branches frame the sky, leaving the galaxy and Cosmic's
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

export function nightTree() {
  const {data,quad}=builder();
  oak(quad,true);
  return {mesh:new Float32Array(data),screen:data.length/9,reflected:0};
}
