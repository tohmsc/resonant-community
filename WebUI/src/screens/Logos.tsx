import { BRANDS, GROUP_LABEL, type BrandGroup } from "../brands";
import { BrandMark } from "../components/AppLogo";

/** Every place Resonant can name, with the logo it will show. */
export function Logos() {
  const groups = Object.keys(GROUP_LABEL) as BrandGroup[];
  return (
    <div className="logos">
      <span className="eyebrow">{BRANDS.length} brands</span>
      <h1>Where you talk</h1>
      <p className="lede">How each place appears in your feed: the official mark, bare, at 16px. Brands without a usable mark use the installed app’s icon. Faded ones you can’t dictate into: no Mac app or web client, or the service has shut down.</p>
      {groups.map((g) => (
        <section className="logo-group" key={g}>
          <span className="eyebrow">{GROUP_LABEL[g]}</span>
          <div className="logo-grid">
            {BRANDS.filter((b) => b.group === g).map((b) => (
              <div className="logo-cell" key={b.id} style={{ opacity: b.reachable === false ? 0.45 : 1 }}>
                <span className="mark-slot"><BrandMark source={{ appName: b.name, bundleId: b.bundleIds?.[0] ?? null }} size={16} fallback={<span className="mark-none">–</span>} /></span>
                <span className="n">{b.name}</span>
                {b.reachable === false && <small>{b.id === "kik" ? "no Mac app" : "retired"}</small>}
              </div>
            ))}
          </div>
        </section>
      ))}
    </div>
  );
}
