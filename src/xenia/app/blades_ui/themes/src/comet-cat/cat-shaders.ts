// Cosmic's fur, light and pose. The mesh tags every vertex with its part.
// Orthographic character in a small transparent viewport. The head rotates
// around the neck joint, so the ears, eyes and white muzzle turn together.
export const vertex = `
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
export const fragment = `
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
