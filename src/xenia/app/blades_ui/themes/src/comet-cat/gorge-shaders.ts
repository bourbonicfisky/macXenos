// The gorge's surfaces. `moonlight` is the oak at night, `fragment` everything by day.
export const vertex=`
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

export const moonlight=`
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

export const fragment=`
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
