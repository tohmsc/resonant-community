import { useEffect, useState } from "react";
import { Icons } from "../components/Icons";

export type BillingPlanId = "yearly" | "monthly";

export type BillingMode =
  | "offer"
  | "browserOpened"
  | "activatingTrial"
  | "syncing"
  | "success"
  | "pending";

export interface BillingPlanItem {
  id: BillingPlanId;
  title: string;
  priceText: string;
  detailText: string;
  badgeText?: string | null;
}

export interface BillingState {
  mode: BillingMode;
  source?: string;
  checkoutId?: string | null;
  isLoggedIn: boolean;
  paywall: {
    primaryAction: "startTrial" | "checkout";
    primaryActionLabel: string;
    headerMessage: string;
    footerMessage: string;
  };
  success: {
    title: string;
    message: string;
  };
  plans: BillingPlanItem[];
}

declare global {
  interface Window {
    __resonantBilling?: (next: BillingState) => void;
    __resonantBillingInitialState?: BillingState;
  }
}

const DEFAULT_STATE: BillingState = {
  mode: "offer",
  checkoutId: null,
  isLoggedIn: true,
  paywall: {
    primaryAction: "startTrial",
    primaryActionLabel: "Start 14-day free trial",
    headerMessage: "Unlock unlimited cloud intelligence, meetings & priority transcription.",
    footerMessage: "Cancel anytime. No commitment required.",
  },
  success: {
    title: "Welcome to Resonant Pro",
    message: "Your subscription is active.",
  },
  plans: [
    {
      id: "yearly",
      title: "Yearly",
      priceText: "$8/mo",
      detailText: "$96 billed yearly",
      badgeText: "Save 27%",
    },
    {
      id: "monthly",
      title: "Monthly",
      priceText: "$11/mo",
      detailText: "Billed monthly",
      badgeText: null,
    },
  ],
};

function sendBillingAction(action: string, payload?: { planId?: BillingPlanId; checkoutId?: string | null }) {
  const handlers = window.webkit?.messageHandlers as
    | Record<string, { postMessage: (msg: unknown) => void } | undefined>
    | undefined;
  const handler = handlers?.resonantBilling;
  if (handler) {
    handler.postMessage({ action, ...payload });
    return;
  }
  window.dispatchEvent(new CustomEvent("resonant:billing-action", { detail: { action, ...payload } }));
}

export function BillingScreen() {
  const [state, setState] = useState<BillingState>(() => window.__resonantBillingInitialState ?? DEFAULT_STATE);
  const [selectedPlan, setSelectedPlan] = useState<BillingPlanId>("yearly");

  useEffect(() => {
    window.__resonantBilling = (next: BillingState) => {
      setState(next);
    };
    sendBillingAction("ready");
    return () => {
      delete window.__resonantBilling;
    };
  }, []);

  const mode = state.mode;
  const isBusy = mode === "activatingTrial" || mode === "syncing";

  return (
    <div className="bill-shell" data-drag>
      <div className="bill-drag" data-drag />
      <div className="bill-card">
        <div className="bill-head">
          <div className="bill-badge">Resonant Pro</div>
          <button
            className="btn g sm"
            onClick={() => sendBillingAction("dismiss")}
            aria-label="Close"
            title="Close"
          >
            <Icons.x />
          </button>
        </div>

        {mode === "offer" && (
          <>
            <h1 className="bill-title">Upgrade your workspace</h1>
            <p className="bill-sub">{state.paywall.headerMessage}</p>

            <div className="bill-plans">
              {state.plans.map((plan) => {
                const active = selectedPlan === plan.id;
                return (
                  <button
                    key={plan.id}
                    type="button"
                    className={`bill-plan ${active ? "on" : ""}`}
                    onClick={() => setSelectedPlan(plan.id)}
                  >
                    <div className="bill-plan-top">
                      <span className="bill-plan-name">{plan.title}</span>
                      {plan.badgeText && <span className="bill-plan-pill">{plan.badgeText}</span>}
                    </div>
                    <div className="bill-plan-price">{plan.priceText}</div>
                    <div className="bill-plan-detail">{plan.detailText}</div>
                  </button>
                );
              })}
            </div>

            <div className="bill-actions">
              <button
                className="btn p"
                onClick={() => {
                  if (state.paywall.primaryAction === "startTrial") {
                    sendBillingAction("startTrial", { planId: selectedPlan });
                  } else {
                    sendBillingAction("startCheckout", { planId: selectedPlan });
                  }
                }}
              >
                {state.paywall.primaryActionLabel}
              </button>

              {!state.isLoggedIn && (
                <button className="btn s" onClick={() => sendBillingAction("signIn")}>
                  Sign in to existing account
                </button>
              )}
            </div>

            <p className="bill-foot">{state.paywall.footerMessage}</p>
          </>
        )}

        {mode === "browserOpened" && (
          <div className="bill-status">
            <h1 className="bill-title">Complete checkout in your browser</h1>
            <p className="bill-sub">
              We opened checkout in your default browser. Once finished, return here and verify your plan.
            </p>
            <div className="bill-actions">
              <button
                className="btn p"
                onClick={() => sendBillingAction("checkAgain", { checkoutId: state.checkoutId ?? null })}
              >
                I completed checkout
              </button>
              <button className="btn s" onClick={() => sendBillingAction("openBillingPage")}>
                Open billing page
              </button>
              <button className="btn g sm" onClick={() => sendBillingAction("dismiss")}>
                Cancel
              </button>
            </div>
          </div>
        )}

        {(mode === "activatingTrial" || mode === "syncing") && (
          <div className="bill-status">
            <div className="bill-spinner" aria-hidden="true" />
            <h1 className="bill-title">
              {mode === "activatingTrial" ? "Activating your free trial…" : "Confirming subscription…"}
            </h1>
            <p className="bill-sub">
              {mode === "activatingTrial"
                ? "Provisioning Resonant Pro access for your account."
                : "Checking payment confirmation with your account."}
            </p>
            <div className="bill-actions">
              <button className="btn g sm" disabled={isBusy} onClick={() => sendBillingAction("dismiss")}>
                Cancel
              </button>
            </div>
          </div>
        )}

        {mode === "pending" && (
          <div className="bill-status">
            <h1 className="bill-title">Still waiting for confirmation</h1>
            <p className="bill-sub">
              Checkout hasn’t settled yet. If you completed payment, check again in a moment or reopen billing.
            </p>
            <div className="bill-actions">
              <button
                className="btn p"
                onClick={() => sendBillingAction("checkAgain", { checkoutId: state.checkoutId ?? null })}
              >
                Check again
              </button>
              <button className="btn s" onClick={() => sendBillingAction("openBillingPage")}>
                Open billing page
              </button>
              <button className="btn g sm" onClick={() => sendBillingAction("dismiss")}>
                Close
              </button>
            </div>
          </div>
        )}

        {mode === "success" && (
          <div className="bill-status">
            <div className="bill-check">
              <Icons.check />
            </div>
            <h1 className="bill-title">{state.success.title}</h1>
            <p className="bill-sub">{state.success.message}</p>
            <div className="bill-actions">
              <button className="btn p" onClick={() => sendBillingAction("dismiss")}>
                Done
              </button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
