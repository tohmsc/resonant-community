import type { ReactNode } from "react";
import { BrandMark, luminance } from "./AppLogo";
import { faceDomains, faceEmails, faceMark, firstText, initialsOf, pickLogo, type FaceLogo, type FaceMotif } from "./faceIdentity";
import { useFit, usePersonPhoto, useSiteIcon } from "./faceIcons";

export { emailDomain } from "./faceIdentity";
export { useDomainIcon } from "./faceIcons";

// One round face for a person, resolved in tiers:
//   1. their photo (custom upload, Contacts, Gravatar) for any of their emails
//   2. their company's logo: known brand → Simple Icons glyph → cached site icon
//   3. a seeded mark: a quiet near-neutral tint, one geometric shape, monogram on top
// Seeds are stable ids (person key, then email, then name) so a person keeps
// their mark across every list, and merged profiles keep the survivor's.

/** Shapes drawn in a 32×32 box; the round frame clips them. */
const MOTIF: Record<FaceMotif, ReactNode> = {
  orbit: <circle cx="27" cy="27" r="15" />,
  split: <path d="M0 19h32v13H0z" />,
  corner: <circle cx="0" cy="0" r="19" />,
  pair: <><circle cx="7" cy="25" r="9" /><circle cx="27" cy="6" r="5" /></>,
  band: <path d="M-6 26 26-6l12 12L6 38z" />,
  ring: <circle cx="16" cy="16" r="12.5" fill="none" strokeWidth="3.5" />,
};

function MarkFace({ className, label, seed, initials }: { className: string; label: string; seed: string; initials: string }) {
  const mark = faceMark(seed);
  return (
    <span className={className + " face-mark"} data-tone={mark.tone} data-motif={mark.motif} title={label} aria-label={label} role="img">
      <svg viewBox="0 0 32 32" aria-hidden="true" focusable="false">
        <g transform={`rotate(${mark.turn} 16 16)`}>{MOTIF[mark.motif]}</g>
      </svg>
      <b aria-hidden="true">{initials}</b>
    </span>
  );
}

function LogoFace({ className, label, logo, initials }: { className: string; label: string; logo: FaceLogo; initials: string }) {
  if (logo.kind === "brand") {
    return (
      <span className={className + " face-img face-logo"} data-logo={logo.name} title={label}>
        <BrandMark source={logo.source} size={16} fallback={<b aria-hidden="true">{initials}</b>} />
      </span>
    );
  }
  const hex = `#${logo.glyph.hex}`;
  const lum = luminance(hex);
  // Near-black or near-white brand colours follow the text colour, so they survive dark mode.
  const fill = lum < 60 || lum > 235 ? "var(--ink)" : hex;
  return (
    <span className={className + " face-img face-logo"} data-logo={logo.name} title={label}>
      <svg className="mark" viewBox="0 0 24 24" fill={fill} aria-hidden="true" focusable="false">
        <path d={logo.glyph.path} />
      </svg>
    </span>
  );
}

function ImageFace({ className, label, src, variant }: { className: string; label: string; src: string; variant: string }) {
  return (
    <span className={`${className} face-img ${variant}`} title={label}>
      <img src={src} alt="" draggable={false} />
    </span>
  );
}

export interface PersonFaceProps {
  name: string | null;
  email: string | null;
  letters?: 1 | 2;
  className?: string;
  /** Other emails of a merged person; any of them can carry the photo or company. */
  aliasEmails?: readonly string[];
  /** The company the person is filed under, when it isn't in their email. */
  companyDomain?: string | null;
  /** Stable id (person key) so the default mark never changes with a rename. */
  seed?: string | null;
}

type FaceSource =
  | { kind: "photo"; src: string }
  | { kind: "logo"; logo: FaceLogo }
  | { kind: "site"; src: string; fit: boolean }
  | { kind: "mark" };

/** Walks the tiers; image lookups for every email/domain batch into one RPC per frame. */
function useFaceSource(email: string | null, aliasEmails: readonly string[] | undefined, companyDomain: string | null | undefined): FaceSource {
  const emails = faceEmails(email, aliasEmails);
  const photo = usePersonPhoto(emails);
  const domains = faceDomains(emails, companyDomain);
  const logo = photo ? null : pickLogo(domains);
  const site = useSiteIcon(photo || logo ? [] : domains);
  const fit = useFit(site);
  if (photo) return { kind: "photo", src: photo };
  if (logo) return { kind: "logo", logo };
  if (site && fit !== null) return { kind: "site", src: site, fit };
  return { kind: "mark" };
}

/** A round face: photo → company logo → seeded default mark with the person's initials. */
export function PersonFace({ name, email, letters = 1, className = "face", aliasEmails, companyDomain, seed }: PersonFaceProps) {
  const source = useFaceSource(email, aliasEmails, companyDomain);
  const label = firstText(name, email) || "?";
  const initials = initialsOf(label).slice(0, letters);
  switch (source.kind) {
    case "photo": return <ImageFace className={className} label={label} src={source.src} variant="face-photo fill" />;
    case "logo": return <LogoFace className={className} label={label} logo={source.logo} initials={initials} />;
    case "site": return <ImageFace className={className} label={label} src={source.src} variant={source.fit ? "face-site fill" : "face-site"} />;
    case "mark": return <MarkFace className={className} label={label} seed={firstText(seed, email, name) || label} initials={initials} />;
  }
}
