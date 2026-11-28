import { MCPSetupContent } from "../components/MCPModal";
import { Icons } from "../components/Icons";
import "../screens.css";

/** Settings › AI apps (MCP): every AI app on this Mac that can search your
 *  Resonant history over MCP. */
export function AIAppsScreen({ onBack }: { onBack?: () => void } = {}) {
  return (
    <section className="col set-page mcp-screen">
      {onBack && (
        <button className="scr-back" type="button" onClick={onBack}>
          <Icons.back />
          Back to Home
        </button>
      )}
      <MCPSetupContent
        active
        title={
          <div className="mcp-title">
            <span className="eyebrow">Settings</span>
            <h1>AI apps</h1>
            <p className="scr-sub">Let them search what you've said. It all stays on this Mac.</p>
          </div>
        }
      />
    </section>
  );
}
