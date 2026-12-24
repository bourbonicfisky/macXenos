// The river is the depth axis. Landscape vertices carry projected position
// and inverse distance. The tree uses a local frame at Cosmic's perch.
export type Point = [number,number,number];
export type Color = [number,number,number];
export type Vertex = [Point, Color, number, number, number];
export const clamp = (x:number) => Math.min(1,Math.max(0,x));
export const mix = (a:number,b:number,t:number) => a+(b-a)*t;
export function tint(c:Color,k:number): Color { return [c[0]*k,c[1]*k,c[2]*k]; }
export function noise(x:number) {
  const hash = (i:number) => (Math.imul(i^(i<<13),1376312589)>>>0)/4294967296;
  const t=x-Math.floor(x);
  return mix(hash(Math.floor(x)),hash(Math.floor(x)+1),t*t*(3-2*t))-.5;
}

/** Nine floats a vertex: position, colour, kind of surface, and two more for that kind. */
export function builder() {
  const data:number[]=[];
  function triangle(a:Vertex,b:Vertex,c:Vertex) {
    for(const [p,rgb,kind,u,v] of [a,b,c]) data.push(...p,...rgb,kind,u,v);
  }
  function quad(a:Vertex,b:Vertex,c:Vertex,d:Vertex) {
    triangle(a,b,c); triangle(a,c,d);
  }
  return {data,triangle,quad};
}
export type Quad=ReturnType<typeof builder>["quad"];
