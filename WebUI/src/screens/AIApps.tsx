import { MCPSetupContent } from "../components/MCPModal";
import { Icons } from "../components/Icons";
import "../screens.css";
import { thisDevice } from "../platform";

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
            <h1>AI apps</h1>
            <p className="scr-sub">
              Let them search what you’ve said. Resonant connects locally on {thisDevice()}, but anything an app reads may be sent to its AI servers.
            </p>
          </div>
        }
      />
    </section>
  );
}
