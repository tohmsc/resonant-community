import type { ReactNode } from "react";
import { siDiscord } from "simple-icons";

function Icon({ children, size = 15 }: { children: ReactNode; size?: number }) {
  return (
    <svg className="ico" viewBox="0 0 16 16" width={size} height={size} fill="none" stroke="currentColor"
      strokeWidth={1.4} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      {children}
    </svg>
  );
}

export const Icons = {
  home: () => <Icon><path d="M2.5 7 8 2.5 13.5 7v6a.5.5 0 0 1-.5.5H3a.5.5 0 0 1-.5-.5Z" /><path d="M6.5 13.5v-4h3v4" /></Icon>,
  dictation: () => <Icon><rect x="5.5" y="1.8" width="5" height="8" rx="2.5" /><path d="M3 7.5a5 5 0 0 0 10 0M8 12.5v2" /></Icon>,
  meeting: () => <Icon><circle cx="5.5" cy="6" r="2.2" /><circle cx="11" cy="6.5" r="1.8" /><path d="M1.8 13c.6-2 2-3 3.7-3s3.1 1 3.7 3M9.5 10.3c.5-.2 1-.3 1.5-.3 1.4 0 2.6.9 3.1 2.6" /></Icon>,
  memo: () => <Icon><path d="M2 8h1M5 5.5v5M8 3v10M11 5.5v5M14 8h0" /></Icon>,
  space: () => <Icon><rect x="2.5" y="2.5" width="4.5" height="4.5" rx="1" /><rect x="9" y="2.5" width="4.5" height="4.5" rx="1" /><rect x="2.5" y="9" width="4.5" height="4.5" rx="1" /><rect x="9" y="9" width="4.5" height="4.5" rx="1" /></Icon>,
  vault: () => <Icon><rect x="2.5" y="2.5" width="11" height="11" rx="2" /><circle cx="8" cy="8" r="2.2" /><path d="M8 5.8V4.5M8 11.5v-1.3M5.8 8H4.5M11.5 8h-1.3" /></Icon>,
  /** The Model Context Protocol mark (simple-icons), filled. */
  mcpLogo: ({ size = 15 }: { size?: number } = {}) => <svg className="ico" viewBox="0 0 24 24" width={size} height={size} fill="currentColor" aria-hidden="true"><path d="M13.85 0a4.16 4.16 0 0 0-2.95 1.217L1.456 10.66a.835.835 0 0 0 0 1.18.835.835 0 0 0 1.18 0l9.442-9.442a2.49 2.49 0 0 1 3.541 0 2.49 2.49 0 0 1 0 3.541L8.59 12.97l-.1.1a.835.835 0 0 0 0 1.18.835.835 0 0 0 1.18 0l.1-.098 7.03-7.034a2.49 2.49 0 0 1 3.542 0l.049.05a2.49 2.49 0 0 1 0 3.54l-8.54 8.54a1.96 1.96 0 0 0 0 2.755l1.753 1.753a.835.835 0 0 0 1.18 0 .835.835 0 0 0 0-1.18l-1.753-1.753a.266.266 0 0 1 0-.394l8.54-8.54a4.185 4.185 0 0 0 0-5.9l-.05-.05a4.16 4.16 0 0 0-2.95-1.218c-.2 0-.401.02-.6.048a4.17 4.17 0 0 0-1.17-3.552A4.16 4.16 0 0 0 13.85 0m0 3.333a.84.84 0 0 0-.59.245L6.275 10.56a4.186 4.186 0 0 0 0 5.902 4.186 4.186 0 0 0 5.902 0L19.16 9.48a.835.835 0 0 0 0-1.18.835.835 0 0 0-1.18 0l-6.985 6.984a2.49 2.49 0 0 1-3.54 0 2.49 2.49 0 0 1 0-3.54l6.983-6.985a.835.835 0 0 0 0-1.18.84.84 0 0 0-.59-.245" /></svg>,
  /** Discord's mark, in the text colour so it sits with the other strip icons. */
  discord: ({ size = 15 }: { size?: number } = {}) => <svg className="ico" viewBox="0 0 24 24" width={size} height={size} fill="currentColor" aria-hidden="true"><path d={siDiscord.path} /></svg>,
  insights: () => <Icon><path d="M2.5 13.5h11M4.5 11V8M8 11V4.5M11.5 11V6.5" /></Icon>,
  mcp: () => <Icon size={15}><circle cx="4.5" cy="8" r="2" /><circle cx="11.5" cy="4.5" r="2" /><circle cx="11.5" cy="11.5" r="2" /><path d="M6.3 7.1 9.7 5.4M6.3 8.9l3.4 1.7" /></Icon>,
  trash: () => <Icon size={14}><path d="M2.5 4.5h11M6 4.5V3a.8.8 0 0 1 .8-.8h2.4a.8.8 0 0 1 .8.8v1.5M4.2 4.5l.6 8.3a1 1 0 0 0 1 .9h4.4a1 1 0 0 0 1-.9l.6-8.3" /></Icon>,
  back: () => <Icon size={14}><path d="M9.5 3.5 5 8l4.5 4.5" /></Icon>,
  words: () => <Icon><path d="M3 13 6.5 3h1L11 13M4.3 9.5h5.4" /></Icon>,
  /** Settings: a 6-tooth cog (one continuous outline + hub), so it never reads as a sun.
   *  Drawn on a 24 grid with a 1-unit margin; 2.15 there ≈ the 1.4 stroke of the 16-grid icons. */
  gear: () => (
    <svg className="ico" viewBox="-1 -1 26 26" width={15} height={15} fill="none" stroke="currentColor"
      strokeWidth={2.15} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d="M12.22 2h-.44a2 2 0 0 0-2 2v.18a2 2 0 0 1-1 1.73l-.43.25a2 2 0 0 1-2 0l-.15-.08a2 2 0 0 0-2.73.73l-.22.38a2 2 0 0 0 .73 2.73l.15.1a2 2 0 0 1 1 1.72v.51a2 2 0 0 1-1 1.74l-.15.09a2 2 0 0 0-.73 2.73l.22.38a2 2 0 0 0 2.73.73l.15-.08a2 2 0 0 1 2 0l.43.25a2 2 0 0 1 1 1.73V20a2 2 0 0 0 2 2h.44a2 2 0 0 0 2-2v-.18a2 2 0 0 1 1-1.73l.43-.25a2 2 0 0 1 2 0l.15.08a2 2 0 0 0 2.73-.73l.22-.39a2 2 0 0 0-.73-2.73l-.15-.08a2 2 0 0 1-1-1.74v-.5a2 2 0 0 1 1-1.74l.15-.09a2 2 0 0 0 .73-2.73l-.22-.38a2 2 0 0 0-2.73-.73l-.15.08a2 2 0 0 1-2 0l-.43-.25a2 2 0 0 1-1-1.73V4a2 2 0 0 0-2-2z" />
      <circle cx="12" cy="12" r="3" />
    </svg>
  ),
  /** AI & Processing: a chip with pins. */
  cpu: () => <Icon><rect x="3.8" y="3.8" width="8.4" height="8.4" rx="1.6" /><rect x="6.4" y="6.4" width="3.2" height="3.2" rx=".6" /><path d="M6.5 1.8v2M9.5 1.8v2M6.5 12.2v2M9.5 12.2v2M1.8 6.5h2M1.8 9.5h2M12.2 6.5h2M12.2 9.5h2" /></Icon>,
  help: () => <Icon><circle cx="8" cy="8" r="6" /><path d="M6.3 6.2a1.8 1.8 0 1 1 2.4 1.7c-.5.2-.7.6-.7 1.1M8 11.3h0" /></Icon>,
  account: () => <Icon><circle cx="8" cy="5.5" r="2.6" /><path d="M3 14c.7-2.6 2.6-4 5-4s4.3 1.4 5 4" /></Icon>,
  search: () => <Icon size={14}><circle cx="7" cy="7" r="4.5" /><path d="m10.5 10.5 3 3" /></Icon>,
  phone: () => <Icon size={14}><rect x="4.5" y="1.8" width="7" height="12.4" rx="1.8" /><path d="M7.2 12h1.6" /></Icon>,
  copy: () => <Icon size={14}><rect x="5" y="5" width="8.5" height="8.5" rx="1.5" /><path d="M11 5V3.5A1 1 0 0 0 10 2.5H3.5a1 1 0 0 0-1 1V10a1 1 0 0 0 1 1H5" /></Icon>,
  download: () => <Icon><path d="M8 2.5v8M4.8 7.5 8 10.7l3.2-3.2M3 13.5h10" /></Icon>,
  pause: () => <Icon size={14}><path d="M5.5 3.5v9M10.5 3.5v9" /></Icon>,
  play: () => <Icon size={14}><path d="M5 3.3v9.4a.4.4 0 0 0 .6.3l7.2-4.7a.4.4 0 0 0 0-.6L5.6 3a.4.4 0 0 0-.6.3Z" /></Icon>,
  bookmark: () => <Icon size={14}><path d="M4.5 2.5h7v11L8 10.8l-3.5 2.7Z" /></Icon>,
  x: () => <Icon size={14}><path d="m4 4 8 8M12 4l-8 8" /></Icon>,
  sidebar: () => <Icon size={15}><rect x="2" y="3" width="12" height="10" rx="2" /><path d="M6 3v10" /></Icon>,
  panel: () => <Icon size={14}><rect x="2" y="3" width="12" height="10" rx="2" /><path d="M10 3v10" /></Icon>,
  mini: () => <Icon size={14}><rect x="2" y="3" width="12" height="10" rx="2" /><rect x="8" y="4.8" width="4.4" height="2.6" rx=".8" fill="currentColor" stroke="none" /></Icon>,
  folder: () => <Icon size={14}><path d="M2 4.5a1 1 0 0 1 1-1h3.2l1.5 1.5H13a1 1 0 0 1 1 1V12a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1Z" /></Icon>,
  /** Companies: an office block. */
  company: () => <Icon size={14}><path d="M3.5 13.5v-10a1 1 0 0 1 1-1h4.5a1 1 0 0 1 1 1v10M10 6.5h1.5a1 1 0 0 1 1 1v6M2 13.5h12M5.8 5.3h1.9M5.8 7.8h1.9M5.8 10.3h1.9" /></Icon>,
  plus: () => <Icon size={14}><path d="M8 3.5v9M3.5 8h9" /></Icon>,
  tag: () => <Icon size={14}><path d="M2.5 8.2V3a.5.5 0 0 1 .5-.5h5.2l5.3 5.3-5.7 5.7Z" /><circle cx="5.5" cy="5.5" r=".8" fill="currentColor" stroke="none" /></Icon>,
  eye: () => <Icon size={14}><path d="M1.8 8S4 3.8 8 3.8 14.2 8 14.2 8 12 12.2 8 12.2 1.8 8 1.8 8Z" /><circle cx="8" cy="8" r="2" /></Icon>,
  eyeOff: () => <Icon size={14}><path d="M6.2 4.1A6 6 0 0 1 8 3.8C12 3.8 14.2 8 14.2 8a10 10 0 0 1-1.7 2.2M4.2 5.2A10 10 0 0 0 1.8 8S4 12.2 8 12.2a6 6 0 0 0 3-.8M6.6 6.6a2 2 0 0 0 2.8 2.8M2.5 2.5l11 11" /></Icon>,
  check: () => <Icon size={14}><path d="m3.5 8.5 3 3 6-7" /></Icon>,
  more: () => <Icon size={14}><circle cx="3.5" cy="8" r=".9" fill="currentColor" stroke="none" /><circle cx="8" cy="8" r=".9" fill="currentColor" stroke="none" /><circle cx="12.5" cy="8" r=".9" fill="currentColor" stroke="none" /></Icon>,
  chevDown: () => <Icon size={12}><path d="m4 6 4 4 4-4" /></Icon>,
  calendar: () => <Icon size={14}><rect x="2.5" y="3.5" width="11" height="10" rx="1.5" /><path d="M2.5 6.5h11M5.5 2v3M10.5 2v3" /></Icon>,
  repeat: () => <Icon size={12}><path d="M3 7V6a2 2 0 0 1 2-2h7.5M10.5 2l2 2-2 2M13 9v1a2 2 0 0 1-2 2H3.5M5.5 14l-2-2 2-2" /></Icon>,
  /** Send: an arrow up the column, for the meeting chat. */
  arrowUp: () => <Icon size={14}><path d="M8 13V3.5M3.8 7.7 8 3.5l4.2 4.2" /></Icon>,
  chev: () => <Icon size={12}><path d="m6 4 4 4-4 4" /></Icon>,
  pulse: () => <Icon><path d="M1.5 8.5h3l1.75-4 3.5 8 1.75-4h3" /></Icon>,
  pen: () => <Icon><path d="M11.5 2.5a1.5 1.5 0 0 1 2 2L6 12l-3.2.7.7-3.2Z" /></Icon>,
  note: () => <Icon size={14}><rect x="3" y="2.2" width="10" height="11.6" rx="1.6" /><path d="M5.5 5.5h5M5.5 8.2h5M5.5 10.9h3.2" /></Icon>,
  shield: () => <Icon><path d="M8 2 3 4.2v3.6c0 3.2 2.1 5.4 5 6.2 2.9-.8 5-3 5-6.2V4.2Z" /></Icon>,
  /** Voice commands: a dispatch paper plane for sending a task to an agent. */
  command: () => <Icon><path d="M13.6 2.4 2.3 6.7l4.6 2.1 2.1 4.6 4.6-11ZM6.9 8.8l3.5-3.5" /></Icon>,
  /** Keyboard shortcut / Input Monitoring (macOS ⌘). */
  shortcut: () => <Icon><path d="M10 4v8a2 2 0 1 0 2-2H4a2 2 0 1 0 2 2V4a2 2 0 1 0-2 2h8a2 2 0 1 0-2-2Z" /></Icon>,
  /** Support: a lifebuoy. */
  support: () => <Icon><circle cx="8" cy="8" r="5.8" /><circle cx="8" cy="8" r="2.4" /><path d="m3.9 3.9 2.4 2.4M9.7 9.7l2.4 2.4M12.1 3.9 9.7 6.3M6.3 9.7l-2.4 2.4" /></Icon>,
  /** Speech models: a waveform inside a chip outline. */
  speech: () => <Icon><rect x="2" y="2.5" width="12" height="11" rx="2.2" /><path d="M5 7v2M7 5.5v5M9 6.5v3M11 7.2v1.6" /></Icon>,
  /** Suggestion / recommended. */
  // Never add a sparkle or star icon: the app doesn't use them.
  target: () => <Icon><circle cx="8" cy="8" r="5.8" /><circle cx="8" cy="8" r="3" /><circle cx="8" cy="8" r=".6" fill="currentColor" /></Icon>,
  /** Open in an app / chat. */
  chat: () => <Icon size={14}><path d="M2.8 4a1.5 1.5 0 0 1 1.5-1.5h7.4A1.5 1.5 0 0 1 13.2 4v5.2a1.5 1.5 0 0 1-1.5 1.5H7l-3 2.6v-2.6h-.2a1 1 0 0 1-1-1Z" /></Icon>,
  external: () => <Icon size={13}><path d="M9.5 2.5h4v4M13.5 2.5 7.5 8.5M11.5 9.5v3a1 1 0 0 1-1 1h-7a1 1 0 0 1-1-1v-7a1 1 0 0 1 1-1h3" /></Icon>,
  record: () => <Icon size={14}><circle cx="8" cy="8" r="5.5" /><circle cx="8" cy="8" r="2.4" fill="currentColor" stroke="none" /></Icon>,
  /** Settings › Indicators: a display with a listening pill at the top. */
  indicator: () => <Icon><rect x="1.8" y="2.8" width="12.4" height="8.9" rx="1.6" /><path d="M6.6 5.2h2.8M5.8 14h4.4M8 11.7V14" /></Icon>,
  mic: () => <Icon size={14}><rect x="5.8" y="2" width="4.4" height="7.4" rx="2.2" /><path d="M3.6 7.6a4.4 4.4 0 0 0 8.8 0M8 12v2" /></Icon>,
  /** System (call) audio: a speaker with one wave. */
  speaker: () => <Icon size={14}><path d="M2.8 6.2h2.1L8 3.6v8.8L4.9 9.8H2.8a.4.4 0 0 1-.4-.4V6.6a.4.4 0 0 1 .4-.4Z" /><path d="M10.6 5.8a3.2 3.2 0 0 1 0 4.4M12.4 4.2a5.6 5.6 0 0 1 0 7.6" /></Icon>,
  notes: () => <Icon size={14}><rect x="3" y="2.2" width="10" height="11.6" rx="1.6" /><path d="M5.6 5.4h4.8M5.6 8h4.8M5.6 10.6h2.8" /></Icon>,
  route: () => <Icon size={14}><circle cx="3.8" cy="4" r="1.6" /><circle cx="12.2" cy="12" r="1.6" /><path d="M5.4 4h4.1a2.5 2.5 0 0 1 0 5h-3a2.5 2.5 0 0 0 0 5h4.1" /></Icon>,
  /** Labs: an Erlenmeyer flask. */
  labs: () => <Icon><path d="M6.2 2.5h3.6M6.8 2.5v3.3L3.3 12a1 1 0 0 0 .9 1.5h7.6a1 1 0 0 0 .9-1.5L9.2 5.8V2.5" /><path d="M4.8 9.5h6.4" /></Icon>,
  refresh: () => <Icon size={13}><path d="M13 8a5 5 0 1 1-1.3-3.4" /><path d="M13 2.5v2.9h-2.9" /></Icon>,
  slash: () => <Icon size={13}><path d="M10.4 3.2 5.6 12.8" /></Icon>,
};
