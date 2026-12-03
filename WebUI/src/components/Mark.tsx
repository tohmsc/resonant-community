/** Brand mark: the hole's dot rings, drawn flat. */
export function Mark({ size = 18 }: { size?: number }) {
  const dots: { x: number; y: number; r: number; o: number }[] = [];
  ([[0, 1, 2.2], [6, 6, 1.4], [11, 10, 1.2]] as const).forEach(([ring, n, r], ri) => {
    for (let k = 0; k < n; k++) {
      const a = (k / n) * Math.PI * 2 - Math.PI / 2;
      dots.push({ x: 16 + ring * Math.cos(a), y: 16 + ring * Math.sin(a), r, o: 1 - ri * 0.28 });
    }
  });
  return (
    <svg width={size} height={size} viewBox="0 0 32 32" aria-hidden="true">
      {dots.map((d, i) => <circle key={i} cx={d.x} cy={d.y} r={d.r} fill="currentColor" opacity={d.o} />)}
    </svg>
  );
}

/** How lit outer ring `ri` (1-based; 0 is the centre dot) is at `level` (0–1).
 *  Ring starts are spread over the first 60% of the range with overlapping
 *  ramps, so ordinary conversation reaches the outer ring without clipping. */
export function ringLevel(level: number, ri: number, ringCount: number): number {
  const outer = Math.max(1, ringCount - 1);
  const start = ((ri - 1) / outer) * 0.6;
  const span = 0.4;
  return Math.max(0, Math.min(1, (level - start) / span));
}

/** The listening hole: rings light from the inside out in crisp white with the voice level (0–1). */
export function Hole({ level, size = 56, active }: { level: number; size?: number; active?: boolean }) {
  const clamped = Math.max(0, Math.min(1, level));
  const lit = Boolean(active || clamped > 0.03);
  const dots: { x: number; y: number; r: number; alpha: number; on: boolean }[] = [];
  // Under 40px the four fine rings turn to mush; use three rings with bigger dots.
  const rings: readonly (readonly [number, number, number])[] = size < 40
    ? [[0, 1, 4], [12, 6, 3], [20, 10, 2.6]]
    : [[0, 1, 2], [8, 6, 1.25], [14, 12, 1.25], [20, 18, 1.25]];
  rings.forEach(([ring, n, r], ri) => {
    let alpha = 0.13;
    let on = false;
    if (lit) {
      if (ri === 0) {
        alpha = 0.96;
        on = true;
      } else {
        const p = ringLevel(clamped, ri, rings.length);
        alpha = 0.18 + p * 0.78;
        on = p > 0.05;
      }
    }
    for (let k = 0; k < n; k++) {
      const a = (k / n) * Math.PI * 2 - Math.PI / 2;
      dots.push({ x: 28 + ring * Math.cos(a), y: 28 + ring * Math.sin(a), r, alpha, on });
    }
  });
  return (
    <div className={"hole" + (lit ? " hearing" : "")} style={{ width: size, height: size }}>
      <svg viewBox="0 0 56 56">
        {dots.map((d, i) => (
          <circle key={i} cx={d.x} cy={d.y} r={d.r}
            fill={`rgba(255,255,255,${d.alpha.toFixed(2)})`}
            style={{ transition: d.on ? "fill .08s ease-out" : "fill .22s ease-out" }} />
        ))}
      </svg>
    </div>
  );
}
