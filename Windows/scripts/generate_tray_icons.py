#!/usr/bin/env python3
"""
Generate crisp Windows 11 system tray PNG assets (`tray_idle.png`,
`tray_recording.png`, `tray_meeting.png`) from the 7-dot minimal burst geometry
in `Sources/Resonant/App/StatusItemAppearance.swift` (`StatusItemGlyph`).

Renders at 8x supersampling (256x256) and downsamples with Lanczos filtering
to 32x32 RGBA so taskbar scaling (16/20/24/32 px) stays anti-aliased and legible
on both light and dark Windows 11 taskbars.
"""

from __future__ import annotations

import math
from pathlib import Path
from PIL import Image, ImageDraw

SIZE = 32
SCALE = 8
HI = SIZE * SCALE

TILE_BG = (29, 29, 33, 255)
TILE_BORDER = (255, 255, 255, 42)
WHITE = (255, 255, 255)
RECORDING_CORAL = (255, 77, 89)

# Exact StatusItemGlyph.idleRings ratios from Sources/Resonant/App/StatusItemAppearance.swift
IDLE_RINGS = (
    (0.0, 1, 0.450, 1.00),
    (1.0, 6, 0.295, 0.85),
)
TILE_CORNER_RATIO = 3.6 / 15.0


def render_tile_base() -> Image.Image:
    canvas = Image.new("RGBA", (HI, HI), (0, 0, 0, 0))
    draw = ImageDraw.Draw(canvas)
    inset = 1.5 * SCALE
    tile_side = HI - 2 * inset
    radius = TILE_CORNER_RATIO * tile_side
    rect = (inset, inset, HI - inset, HI - inset)
    draw.rounded_rectangle(
        rect,
        radius=radius,
        fill=TILE_BG,
        outline=TILE_BORDER,
        width=max(1, int(round(1.0 * SCALE))),
    )
    return canvas


def draw_seven_dot_burst(img: Image.Image, rgb: tuple[int, int, int]) -> None:
    overlay = Image.new("RGBA", (HI, HI), (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    max_extent = max(dist + rad for dist, _, rad, _ in IDLE_RINGS)
    burst_diameter = 21.5 * SCALE
    unit = (burst_diameter / 2.0) / max_extent
    cx = HI / 2.0
    cy = HI / 2.0

    for dist, count, dot_radius_ratio, alpha in IDLE_RINGS:
        dot_r = dot_radius_ratio * unit
        fill = (rgb[0], rgb[1], rgb[2], int(round(alpha * 255)))
        for idx in range(count):
            angle = (idx / count) * (2.0 * math.pi) + (math.pi / 2.0)
            dx = math.cos(angle) * dist * unit
            dy = -math.sin(angle) * dist * unit
            px = cx + dx
            py = cy + dy
            draw.ellipse((px - dot_r, py - dot_r, px + dot_r, py + dot_r), fill=fill)

    img.alpha_composite(overlay)


def draw_meeting_badge(img: Image.Image) -> None:
    badge = Image.new("RGBA", (HI, HI), (0, 0, 0, 0))
    draw = ImageDraw.Draw(badge)
    bx = 24.0 * SCALE
    by = 24.0 * SCALE
    outer_r = 5.1 * SCALE
    inner_r = 3.4 * SCALE
    draw.ellipse((bx - outer_r, by - outer_r, bx + outer_r, by + outer_r), fill=(255, 255, 255, 255))
    draw.ellipse(
        (bx - inner_r, by - inner_r, bx + inner_r, by + inner_r),
        fill=(RECORDING_CORAL[0], RECORDING_CORAL[1], RECORDING_CORAL[2], 255),
    )
    img.alpha_composite(badge)


def generate(assets_dir: Path) -> None:
    assets_dir.mkdir(parents=True, exist_ok=True)

    idle = render_tile_base()
    draw_seven_dot_burst(idle, WHITE)
    idle.resize((SIZE, SIZE), Image.Resampling.LANCZOS).save(assets_dir / "tray_idle.png", "PNG", optimize=True)

    recording = render_tile_base()
    draw_seven_dot_burst(recording, RECORDING_CORAL)
    recording.resize((SIZE, SIZE), Image.Resampling.LANCZOS).save(
        assets_dir / "tray_recording.png", "PNG", optimize=True
    )

    meeting = render_tile_base()
    draw_seven_dot_burst(meeting, WHITE)
    draw_meeting_badge(meeting)
    meeting.resize((SIZE, SIZE), Image.Resampling.LANCZOS).save(assets_dir / "tray_meeting.png", "PNG", optimize=True)


if __name__ == "__main__":
    script_path = Path(__file__).resolve()
    assets_dir = script_path.parent.parent / "assets"
    generate(assets_dir)
    print(f"Generated tray PNGs in {assets_dir}")
