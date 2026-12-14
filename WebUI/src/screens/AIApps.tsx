import { MCPSetupContent } from "../components/MCPModal";
import "../screens.css";
import { thisDevice } from "../platform";

/** Settings › AI › Connect AI apps (MCP): every AI app on this device that can
 *  search your Resonant history over MCP. `?settings=mcp`, `nav.open` "ai-apps"
 *  and the MCP pill in the top bar land here (`#sec-ai-apps`). */
export function AIAppsSection() {
  return (
    <section className="sl-sec mcp-screen" id="sec-ai-apps" aria-labelledby="sec-ai-apps-h">
      <MCPSetupContent
        active
        title={
          <div className="sl-sec-h">
            <div className="sl-sec-hw">
              <h2 className="sl-sec-title" id="sec-ai-apps-h">Connect AI apps</h2>
              <p className="sl-sec-sub">
                Let Claude, ChatGPT, Cursor and cloud agents search what you’ve said. Resonant connects locally on {thisDevice()} or over a remote HTTPS URL you turn on, and anything an app reads may be sent to its AI servers.
              </p>
            </div>
          </div>
        }
      />
    </section>
  );
}
