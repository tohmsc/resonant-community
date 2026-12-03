import { useState } from "react";
import { call, type AskRecipe } from "../bridge";
import { notifyAIChanged } from "./AIStatusPill";
import { Icons } from "./Icons";
import "./ai-status.css";

const STARTER_PRESETS: { title: string; prompt: string }[] = [
  {
    title: "Follow-up Email",
    prompt: "Draft a concise follow-up email summarizing key decisions, owners, and next steps with dates.",
  },
  {
    title: "Executive Brief",
    prompt: "Summarize strategic outcomes, trade-offs, and blockers in 3 crisp executive bullets.",
  },
  {
    title: "Customer Objections",
    prompt: "List every customer objection, timeline or pricing concern, and how the team responded.",
  },
  {
    title: "Technical Decisions",
    prompt: "Extract architecture decisions, system constraints, and unresolved engineering questions.",
  },
];

export function AskTemplatesManager({
  recipes,
  onRecipesChange,
  onRunRecipe,
}: {
  recipes: AskRecipe[];
  onRecipesChange: (next: AskRecipe[]) => void;
  onRunRecipe?: (recipe: AskRecipe) => void;
}) {
  const [editingId, setEditingId] = useState<string | null>(null);
  const [creating, setCreating] = useState(false);
  const [title, setTitle] = useState("");
  const [prompt, setPrompt] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const openCreate = (preset?: { title: string; prompt: string }) => {
    setEditingId(null);
    setCreating(true);
    setTitle(preset?.title ?? "");
    setPrompt(preset?.prompt ?? "");
    setError(null);
  };

  const openEdit = (recipe: AskRecipe) => {
    if (recipe.isBuiltIn) {
      openCreate({ title: `${recipe.title} (Custom)`, prompt: recipe.prompt ?? recipe.title });
      return;
    }
    setCreating(true);
    setEditingId(recipe.id);
    setTitle(recipe.title);
    setPrompt(recipe.prompt ?? "");
    setError(null);
  };

  const closeForm = () => {
    setCreating(false);
    setEditingId(null);
    setTitle("");
    setPrompt("");
    setError(null);
  };

  const save = async (saveTitle = title, savePrompt = prompt, saveId = editingId) => {
    const cleanTitle = saveTitle.trim();
    const cleanPrompt = savePrompt.trim();
    if (!cleanTitle || !cleanPrompt) {
      setError("Enter both a button title and prompt instructions.");
      return;
    }
    setBusy(true);
    setError(null);
    try {
      const next = await call("meetings.saveRecipe", {
        ...(saveId ? { id: saveId } : {}),
        title: cleanTitle,
        prompt: cleanPrompt,
      });
      onRecipesChange(next);
      notifyAIChanged();
      closeForm();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const remove = async (id: string) => {
    setBusy(true);
    setError(null);
    try {
      const next = await call("meetings.deleteRecipe", { id });
      onRecipesChange(next);
      notifyAIChanged();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="ask-tpl-mgr" aria-label="Quick question templates">
      <div className="ask-tpl-head">
        <strong>Quick question templates</strong>
        <button
          type="button"
          className="btn s sm"
          disabled={busy}
          onClick={() => openCreate()}
        >
          <Icons.plus />
          New template
        </button>
      </div>

      <div className="ask-tpl-starters">
        <span>Add starter:</span>
        {STARTER_PRESETS.map((preset) => (
          <button
            key={preset.title}
            type="button"
            className="md-ask-chip"
            disabled={busy}
            onClick={() => void save(preset.title, preset.prompt, null)}
          >
            + {preset.title}
          </button>
        ))}
      </div>

      {creating && (
        <div className="ask-tpl-form">
          <input
            type="text"
            aria-label="Template title"
            placeholder="Button label (e.g. Executive Brief)"
            value={title}
            disabled={busy}
            onChange={(e) => setTitle(e.target.value)}
          />
          <textarea
            aria-label="Template prompt"
            placeholder="Prompt sent to the AI when you tap this quick question…"
            value={prompt}
            disabled={busy}
            onChange={(e) => setPrompt(e.target.value)}
          />
          {error && <small role="alert" style={{ color: "var(--live-text)" }}>{error}</small>}
          <div className="ask-tpl-form-acts">
            <button type="button" className="btn g sm" disabled={busy} onClick={closeForm}>
              Cancel
            </button>
            <button type="button" className="btn p sm" disabled={busy} onClick={() => void save()}>
              {busy ? "Saving…" : editingId ? "Save template" : "Add template"}
            </button>
          </div>
        </div>
      )}

      {error && !creating && (
        <small role="alert" style={{ color: "var(--live-text)" }}>{error}</small>
      )}

      <div className="ask-tpl-list">
        {recipes.map((r) => (
          <div key={r.id} className="ask-tpl-item">
            <div className="ask-tpl-item-w">
              <div className="ask-tpl-item-top">
                <b>{r.title}</b>
                {r.isBuiltIn && <span className="ask-tpl-badge">Built-in</span>}
              </div>
              <small>{r.prompt || r.title}</small>
            </div>
            <div className="ask-tpl-acts">
              {onRunRecipe && (
                <button
                  type="button"
                  className="btn g sm"
                  disabled={busy}
                  onClick={() => onRunRecipe(r)}
                >
                  Run
                </button>
              )}
              <button
                type="button"
                className="btn g sm"
                disabled={busy}
                onClick={() => openEdit(r)}
              >
                {r.isBuiltIn ? "Duplicate" : "Edit"}
              </button>
              {!r.isBuiltIn && (
                <button
                  type="button"
                  className="btn g sm"
                  disabled={busy}
                  aria-label={`Delete ${r.title}`}
                  onClick={() => void remove(r.id)}
                >
                  Delete
                </button>
              )}
            </div>
          </div>
        ))}
      </div>
    </div>
  );
}
