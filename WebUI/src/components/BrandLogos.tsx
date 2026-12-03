import { useId } from "react";
import { Icons } from "./Icons";
import {
  siAnthropic,
  siApple,
  siClaude,
  siClaudecode,
  siCursor,
  siDeepgram,
  siGoogle,
  siLmstudio,
  siNvidia,
  siOllama,
  siOpenrouter,
  siPerplexity,
  siQwen,
  siRaycast,
  siZedindustries,
} from "simple-icons";

// Official brand marks for model makers, AI providers and command bots.
// simple-icons covers most; the few it lacks (Apple Intelligence, Cohere,
// OpenAI, Fluid/Bark, Grok) are drawn here as crisp inline SVG. Bundled PNG
// app icons (src/logos/mcp) win for bots, since they are the real app icons.

type SimpleIcon = { title: string; hex: string; path: string };

/** Brand colours too dark to read on a dark surface draw in the ink colour instead. */
const INKY = new Set(["000000", "191919", "0B100F"]);

/** One simple-icons glyph in its brand colour (or ink for black marks). */
export function SimpleBrandIcon({ icon, size = 16, mono = false, title }: { icon: SimpleIcon; size?: number; mono?: boolean; title?: string }) {
  const fill = mono || INKY.has(icon.hex.toUpperCase()) ? "currentColor" : `#${icon.hex}`;
  return (
    <svg className="brand-ico" viewBox="0 0 24 24" width={size} height={size} fill={fill} role={title ? "img" : undefined} aria-label={title} aria-hidden={title ? undefined : true}>
      <path d={icon.path} />
    </svg>
  );
}

/** Apple Intelligence: the multicolour looped emblem. */
export function AppleIntelligenceLogo({ size = 16 }: { size?: number }) {
  const id = useId().replace(/:/g, "");
  return (
    <svg className="brand-ico" viewBox="0 0 24 24" width={size} height={size} fill="none" aria-hidden="true">
      <defs>
        <linearGradient id={`ai-a-${id}`} x1="3" y1="3" x2="21" y2="21" gradientUnits="userSpaceOnUse">
          <stop offset="0" stopColor="#FF9F0A" />
          <stop offset=".3" stopColor="#FF375F" />
          <stop offset=".62" stopColor="#BF5AF2" />
          <stop offset="1" stopColor="#0A84FF" />
        </linearGradient>
        <linearGradient id={`ai-b-${id}`} x1="21" y1="4" x2="4" y2="20" gradientUnits="userSpaceOnUse">
          <stop offset="0" stopColor="#64D2FF" />
          <stop offset=".45" stopColor="#5E5CE6" />
          <stop offset="1" stopColor="#FF6482" />
        </linearGradient>
      </defs>
      {/* Two interlocking loops around a soft centre, like the system glyph. */}
      <path d="M12 3.2c3.3 0 5.6 2.3 5.6 5.1 0 2.6-2.1 4.1-5.6 3.7-3.5.4-5.6-1.1-5.6-3.7 0-2.8 2.3-5.1 5.6-5.1Z" stroke={`url(#ai-a-${id})`} strokeWidth="2" strokeLinejoin="round" />
      <path d="M12 20.8c-3.3 0-5.6-2.3-5.6-5.1 0-2.6 2.1-4.1 5.6-3.7 3.5-.4 5.6 1.1 5.6 3.7 0 2.8-2.3 5.1-5.6 5.1Z" stroke={`url(#ai-b-${id})`} strokeWidth="2" strokeLinejoin="round" />
      <path d="M3.2 12c0-3.3 2.3-5.6 5.1-5.6 2.6 0 4.1 2.1 3.7 5.6.4 3.5-1.1 5.6-3.7 5.6-2.8 0-5.1-2.3-5.1-5.6Z" stroke={`url(#ai-b-${id})`} strokeWidth="2" strokeLinejoin="round" opacity=".9" />
      <path d="M20.8 12c0 3.3-2.3 5.6-5.1 5.6-2.6 0-4.1-2.1-3.7-5.6-.4-3.5 1.1-5.6 3.7-5.6 2.8 0 5.1 2.3 5.1 5.6Z" stroke={`url(#ai-a-${id})`} strokeWidth="2" strokeLinejoin="round" opacity=".9" />
    </svg>
  );
}

/** Cohere: the three-shape mark (forest crescent, coral dot, lilac pill). */
export function CohereLogo({ size = 16 }: { size?: number }) {
  return (
    <svg className="brand-ico" viewBox="0 0 24 24" width={size} height={size} aria-hidden="true">
      <path d="M8.1 14.3c.7 0 2.1 0 4-.8 2.2-.9 6.6-2.6 9.8-4.3C24.1 8 25 5 22.8 2.5 21.6 1.1 19.8.8 17.5.8H8.4C4.6.8 1.6 3.9 1.6 7.6s2.9 6.7 6.5 6.7Z" fill="#39594D" />
      <path d="M9.6 18.9c0-1.8 1.1-3.4 2.8-4.1l3.4-1.4c3.5-1.4 7.3 1.1 7.3 4.9 0 2.9-2.4 5.3-5.3 5.3h-3.7c-2.5 0-4.5-2.1-4.5-4.7Z" fill="#D18EE2" />
      <circle cx="4.9" cy="19.2" r="3.9" fill="#FF7759" />
    </svg>
  );
}

/** OpenAI: the blossom knot, in ink. */
export function OpenAILogo({ size = 16 }: { size?: number }) {
  return (
    <svg className="brand-ico" viewBox="0 0 24 24" width={size} height={size} fill="currentColor" aria-hidden="true">
      <path d="M22.282 9.821a5.985 5.985 0 0 0-.516-4.911 6.046 6.046 0 0 0-6.51-2.9A6.065 6.065 0 0 0 4.981 4.182a5.985 5.985 0 0 0-3.998 2.9 6.046 6.046 0 0 0 .743 7.097 5.98 5.98 0 0 0 .511 4.911 6.051 6.051 0 0 0 6.515 2.9A5.985 5.985 0 0 0 13.26 24a6.056 6.056 0 0 0 5.772-4.206 5.99 5.99 0 0 0 3.997-2.9 6.056 6.056 0 0 0-.747-7.073ZM13.26 22.43a4.476 4.476 0 0 1-2.876-1.041l.141-.081 4.779-2.758a.795.795 0 0 0 .392-.681v-6.737l2.02 1.169a.071.071 0 0 1 .038.052v5.583a4.504 4.504 0 0 1-4.494 4.494ZM3.6 18.304a4.47 4.47 0 0 1-.535-3.014l.142.085 4.783 2.759a.771.771 0 0 0 .78 0l5.843-3.369v2.332a.08.08 0 0 1-.033.062L9.74 19.95a4.5 4.5 0 0 1-6.14-1.646ZM2.34 7.896a4.485 4.485 0 0 1 2.366-1.973V11.6a.766.766 0 0 0 .388.676l5.815 3.355-2.02 1.168a.076.076 0 0 1-.071 0l-4.83-2.786A4.504 4.504 0 0 1 2.34 7.872Zm16.597 3.855-5.833-3.387L15.119 7.2a.076.076 0 0 1 .071 0l4.83 2.791a4.494 4.494 0 0 1-.676 8.105v-5.678a.79.79 0 0 0-.407-.667Zm2.01-3.023-.141-.085-4.774-2.782a.776.776 0 0 0-.785 0L9.409 9.23V6.897a.066.066 0 0 1 .028-.061l4.83-2.787a4.5 4.5 0 0 1 6.68 4.66ZM8.306 12.863l-2.02-1.164a.08.08 0 0 1-.038-.057V6.074a4.5 4.5 0 0 1 7.376-3.454l-.142.081L8.704 5.46a.795.795 0 0 0-.392.681Zm1.097-2.365 2.602-1.5 2.607 1.5v2.999l-2.597 1.5-2.607-1.5Z" />
    </svg>
  );
}

/** FluidAudio / Bark: a drop riding a sound wave. */
export function FluidLogo({ size = 16 }: { size?: number }) {
  return (
    <svg className="brand-ico" viewBox="0 0 24 24" width={size} height={size} fill="none" aria-hidden="true">
      <path d="M12 2.5c3.4 4 5.6 7.1 5.6 10a5.6 5.6 0 0 1-11.2 0c0-2.9 2.2-6 5.6-10Z" fill="#0EA5E9" />
      <path d="M2.5 15.5c1.6 0 1.6-2 3.2-2s1.6 2 3.2 2 1.6-2 3.1-2 1.6 2 3.2 2 1.6-2 3.2-2 1.6 2 3.1 2" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" />
    </svg>
  );
}

/** Grok (xAI / SpaceXSI): official singularity-slash mark, in ink. */
export function GrokLogo({ size = 16 }: { size?: number }) {
  return (
    <svg className="brand-ico" viewBox="0 0 34 32" width={size} height={size} fill="currentColor" aria-hidden="true">
      <path d="M13.374 20.5407L24.4555 12.3506C24.9988 11.9491 25.7753 12.1057 26.0342 12.7294C27.3966 16.0185 26.7879 19.9712 24.0772 22.6851C21.3666 25.3989 17.595 25.9941 14.1477 24.6386L10.3818 26.3843C15.7832 30.0806 22.3422 29.1665 26.4409 25.0601C29.692 21.8051 30.6989 17.3683 29.7574 13.3673L29.7659 13.3758C28.4006 7.49809 30.1016 5.14871 33.5859 0.344576C33.6683 0.230667 33.7508 0.116757 33.8333 0L29.2482 4.59055V4.57631L13.3712 20.5436" />
      <path d="M11.0867 22.5312C7.20979 18.8234 7.87821 13.0852 11.1862 9.77618C13.6323 7.3271 17.64 6.32755 21.1385 7.79698L24.8959 6.05986C24.219 5.57005 23.3514 5.04322 22.3559 4.67301C17.8562 2.81914 12.469 3.7418 8.81115 7.40114C5.29271 10.9238 4.18626 16.3402 6.08628 20.9621C7.5056 24.4164 5.17893 26.8597 2.8352 29.3259C2.00465 30.2001 1.17126 31.0744 0.5 31.9999L11.0838 22.534" />
    </svg>
  );
}

/** GrokBot (SpaceXSI / xAI): official bot mark fallback, in ink. */
export function GrokBotLogo({ size = 16 }: { size?: number }) {
  return (
    <svg className="brand-ico" viewBox="-15 -15 259 259" width={size} height={size} fill="currentColor" aria-hidden="true">
      <g transform="translate(114.2705 114.2705) scale(1.0403973220146152) translate(-114.2705 -114.2705)">
        <path
          fillRule="evenodd"
          clipRule="evenodd"
          d="M221.23 74.07C226.83 88.96 229.26 104.98 228.35 120.86C227.48 135.80 223.65 150.55 217.14 164.02C194.82 210.17 144.19 235.89 93.76 226.68C81.80 224.50 70.20 220.40 59.53 214.58C48.04 208.31 37.64 200.05 28.94 190.27C19.60 179.80 12.24 167.61 7.30 154.47C1.70 139.58 -0.73 123.56 0.19 107.68C1.05 92.74 4.88 77.99 11.39 64.52C33.71 18.37 84.34 -7.35 134.77 1.86C146.73 4.04 158.33 8.14 169.00 13.96C180.49 20.23 190.89 28.49 199.59 38.27C208.93 48.74 216.29 60.94 221.23 74.07ZM114.40 49.45L117.68 49.47L120.89 50.12L123.90 51.40L126.58 53.29L128.75 55.74L130.74 58.36L132.67 61.01L134.59 63.67L136.49 66.35L138.35 69.06L140.18 71.78L142.00 74.52L143.78 77.26L145.55 80.03L147.28 82.82L148.81 85.72L149.71 88.87L149.89 92.13L149.32 95.36L148.01 98.37L146.02 100.97L143.47 103.02L140.51 104.41L137.29 105.07L134.02 104.98L130.85 104.17L127.92 102.70L125.36 100.64L123.30 98.10L121.55 95.33L119.76 92.57L117.96 89.83L116.15 87.09L114.30 84.37L112.46 81.67L110.58 78.97L108.68 76.29L106.77 73.62L104.84 70.97L102.97 68.27L101.76 65.23L101.43 61.98L101.99 58.76L103.39 55.80L105.52 53.30L108.17 51.38L111.18 50.09ZM162.75 26.43L165.71 26.73L168.56 27.58L171.28 28.83L173.81 30.37L176.18 32.19L178.32 34.27L180.29 36.51L182.20 38.81L184.06 41.14L185.86 43.52L187.60 45.92L189.30 48.39L190.93 50.88L192.51 53.41L194.03 55.98L195.50 58.58L196.90 61.20L198.23 63.86L199.23 66.68L199.80 69.60L199.77 72.58L198.95 75.42L197.05 77.70L194.30 78.76L191.34 78.55L188.56 77.49L186.06 75.88L183.84 73.88L181.92 71.60L180.29 69.11L178.90 66.47L177.46 63.87L175.98 61.27L174.43 58.72L172.84 56.20L171.20 53.71L169.51 51.25L167.76 48.85L165.96 46.47L164.11 44.12L162.20 41.84L160.24 39.58L158.50 37.16L157.21 34.48L156.69 31.56L157.51 28.74L159.83 26.94Z"
        />
      </g>
    </svg>
  );
}

/** A neutral rounded monogram for anything without a mark. */
export function Monogram({ name, size = 16 }: { name: string; size?: number }) {
  return (
    <span className="brand-mono" style={{ width: size, height: size, fontSize: Math.round(size * 0.56) }} aria-hidden="true">
      {(name.trim()[0] ?? "?").toUpperCase()}
    </span>
  );
}

// ── speech-model makers ────────────────────────────────────────────────

export type ModelMaker = "nvidia" | "qwen" | "cohere" | "deepgram" | "apple" | "fluid";

export const MAKER_NAME: Record<ModelMaker, string> = {
  nvidia: "NVIDIA",
  qwen: "Qwen",
  cohere: "Cohere",
  deepgram: "Deepgram",
  apple: "Apple",
  fluid: "FluidAudio",
};

/** Best guess at a model's maker when Swift doesn't say. */
export function inferMaker(id: string, name = ""): ModelMaker | null {
  const s = `${id} ${name}`.toLowerCase();
  if (/parakeet|nemotron|canary/.test(s)) return "nvidia";
  if (/qwen/.test(s)) return "qwen";
  if (/cohere/.test(s)) return "cohere";
  if (/deepgram|nova/.test(s)) return "deepgram";
  if (/bark|fluid/.test(s)) return "fluid";
  if (/apple|speechanalyzer|sfspeech/.test(s)) return "apple";
  return null;
}

export function isModelMaker(v: string | null | undefined): v is ModelMaker {
  return !!v && v in MAKER_NAME;
}

/** The maker's official logo, sized for a model row. */
export function ModelMakerLogo({ maker, size = 18 }: { maker: string | null | undefined; size?: number }) {
  switch (maker) {
    case "nvidia": return <SimpleBrandIcon icon={siNvidia} size={size} />;
    case "qwen": return <SimpleBrandIcon icon={siQwen} size={size} />;
    case "deepgram": return <SimpleBrandIcon icon={siDeepgram} size={size} />;
    case "apple": return <SimpleBrandIcon icon={siApple} size={size} />;
    case "cohere": return <CohereLogo size={size} />;
    case "fluid": return <FluidLogo size={size} />;
    default: return <Monogram name={maker ?? "?"} size={size} />;
  }
}

// ── AI providers (AI & Processing) ─────────────────────────────────────

export type ProviderLogoId =
  | "apple-intelligence"
  | "claude"
  | "claude-code"
  | "anthropic"
  | "openai"
  | "codex"
  | "gemini"
  | "gemini-cli"
  | "ollama"
  | "lmstudio"
  | "openrouter"
  | "builtin";

export function ProviderLogo({ id, size = 18 }: { id: ProviderLogoId | string; size?: number }) {
  switch (id) {
    case "apple-intelligence": return <AppleIntelligenceLogo size={size} />;
    case "claude": return <SimpleBrandIcon icon={siClaude} size={size} />;
    case "claude-code": return <SimpleBrandIcon icon={siClaudecode} size={size} />;
    case "anthropic": return <SimpleBrandIcon icon={siAnthropic} size={size} />;
    case "openai":
    case "codex": return <OpenAILogo size={size} />;
    case "gemini":
    case "gemini-cli": {
      const png = botPng("gemini-cli");
      if (png) return <img className="brand-img" src={png} width={size} height={size} alt="" draggable={false} />;
      return <SimpleBrandIcon icon={siGoogle} size={size} />;
    }
    case "ollama": return <SimpleBrandIcon icon={siOllama} size={size} />;
    case "lmstudio":
    case "lm-studio": return <SimpleBrandIcon icon={siLmstudio} size={size} />;
    case "openrouter": return <SimpleBrandIcon icon={siOpenrouter} size={size} />;
    case "builtin": return <SimpleBrandIcon icon={siApple} size={size} />;
    default: return <Monogram name={String(id)} size={size} />;
  }
}

// ── command bots / AI apps ─────────────────────────────────────────────

const BOT_PNGS = import.meta.glob("../logos/mcp/*.png", { eager: true, import: "default" }) as Record<string, string>;

/** Bundled PNG icon for an AI app id, if there is one. */
export function botPng(id: string): string | undefined {
  return BOT_PNGS[`../logos/mcp/${id}.png`];
}

const BOT_GLYPHS: Record<string, SimpleIcon> = {
  cursor: siCursor,
  raycast: siRaycast,
  perplexity: siPerplexity,
  zed: siZedindustries,
  "claude-code": siClaudecode,
  "claude-desktop": siClaude,
};

/** Official logo for a command bot, connected webhook, or AI app. */
export function BotLogo({ id, name, preset, size = 18 }: { id: string; name?: string; preset?: string | null; size?: number }) {
  if (preset === "grokbot" || id === "grokbot") {
    const gb = botPng("grokbot");
    if (gb) return <img className="brand-img" src={gb} width={size} height={size} alt="" draggable={false} />;
    return <GrokBotLogo size={size} />;
  }
  if (preset === "openclaw") {
    const oc = botPng("openclaw");
    if (oc) return <img className="brand-img" src={oc} width={size} height={size} alt="" draggable={false} />;
  }
  if (preset === "agent-thread" || preset === "custom") {
    return (
      <span className="cmd-wh-ico" style={{ width: size, height: size }} aria-hidden="true">
        <Icons.route />
      </span>
    );
  }
  const png = botPng(id);
  if (png) return <img className="brand-img" src={png} width={size} height={size} alt="" draggable={false} />;
  if (id === "grok") return <GrokLogo size={size} />;
  if (id === "chatgpt" || id === "codex") return <OpenAILogo size={size} />;
  const glyph = BOT_GLYPHS[id];
  if (glyph) return <SimpleBrandIcon icon={glyph} size={size} />;
  if (id.startsWith("webhook-")) {
    return (
      <span className="cmd-wh-ico" style={{ width: size, height: size }} aria-hidden="true">
        <Icons.route />
      </span>
    );
  }
  return <Monogram name={name ?? id} size={size} />;
}

/** Human names for bot ids live with the routing logic. */
export { BOT_NAMES } from "../commands";
