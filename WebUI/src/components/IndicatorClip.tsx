import { clipFor, clipSrc, clipsAvailable, useReducedMotion, useResolvedTheme } from "../indicatorClips";

/**
 * One filmed indicator: the GIF of the real SwiftUI view in the theme on
 * screen, or its still poster under Reduce Motion. Sized in points (the files
 * are 2x) and never wider than its container. Renders nothing on Windows or
 * for a clip that isn't in the manifest, so neither asks for a file.
 */
export function IndicatorClip({ id, className }: { id: string; className?: string }) {
  const theme = useResolvedTheme();
  const reduced = useReducedMotion();
  if (!clipsAvailable()) return null;
  const clip = clipFor(id);
  const src = clip && clipSrc(clip.id, theme, reduced);
  if (!clip || !src) return null;
  return (
    <img
      className={className ? `mu-clip ${className}` : "mu-clip"}
      src={src}
      width={clip.width}
      height={clip.height}
      alt={clip.alt}
      data-clip={clip.id}
      data-theme={theme}
      data-still={reduced || clip.posterOnly || undefined}
      decoding="async"
      draggable={false}
    />
  );
}
