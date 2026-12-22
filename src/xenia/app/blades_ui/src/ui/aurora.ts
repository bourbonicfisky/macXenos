// Paint a curtain of light with a continuous lower edge. Broad folds shimmer at
// different rates as they travel slowly across the horizon.
export function aurora(canvas: HTMLCanvasElement) {
  const ctx = canvas.getContext("2d");
  if (!ctx) return;
  const { width, height } = canvas;
  const colors = ["#48ffae", "#39ebff", "#998aff"].map(color => {
    const beam = ctx.createLinearGradient(0, -1, 0, .22);
    beam.addColorStop(0, color + "00");
    beam.addColorStop(.55, color + "22");
    beam.addColorStop(.74, color + "89");
    beam.addColorStop(.83, color + "ae");
    beam.addColorStop(1, color + "00");
    return beam;
  });
  return (t: number) => {
    ctx.clearRect(0,0,width,height);
    for (let band = 0; band < 3; band++) {
      const phase = 3.1*band + t*(band === 1 ? -.26 : .19);
      ctx.fillStyle = colors[band];
      for (let i = 0; i < width; i++) {
        const x = i/width;
        const fold = 11*x + phase + .54*Math.sin(15*x - .22*t + band);
        const edge = .68 + .13*Math.sin(fold) + .023*Math.cos(2*fold) - .09*band;
        const ray = .79 + .14*Math.cos(38*x + t*.71 + fold) + .07*Math.sin(67*x - t*.89 + 2*fold);
        const pulse = .78 + .22*Math.sin(18*x + .68*t + band);
        ctx.globalAlpha = ray*pulse*Math.sin(Math.PI*x)*(band ? .76 : 1);
        ctx.setTransform(1,0,0,height*(.48 + .13*Math.sin(2*fold) + .17*ray),i,height*edge);
        ctx.fillRect(0,-1,1,1.22);
      }
    }
    ctx.resetTransform();
  };
}
