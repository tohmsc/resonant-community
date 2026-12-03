import { useEffect, useRef, useState } from "react";
import { OTPField } from "@base-ui/react/otp-field";
import { siApple, siGithub, siGoogle, type SimpleIcon } from "simple-icons";
import { call } from "../bridge";
import { Mark } from "../components/Mark";
import { thisDevice } from "../platform";

// Sign in, in the app's monochrome language. Same flows as before (Swift's
// AuthManager): Google / Apple / GitHub in the browser, an emailed code, or
// email + password with a verification code for new accounts.

type Provider = { id: string; title: string };
type Step =
  | { kind: "start" }
  | { kind: "password" }
  | { kind: "code"; purpose: "signIn" | "verifyEmail" }
  | { kind: "browser"; provider: Provider }
  | { kind: "done" };

const ICONS: Record<string, SimpleIcon> = { google: siGoogle, apple: siApple, github: siGithub };
const ORDER = ["google", "apple", "github"];

function ProviderIcon({ id }: { id: string }) {
  const icon = ICONS[id];
  if (!icon) return null;
  // Google keeps its own colour; Apple and GitHub are black marks, so they take the text colour.
  const fill = id === "google" ? `#${icon.hex}` : "currentColor";
  return <svg viewBox="0 0 24 24" width={16} height={16} fill={fill} aria-hidden="true"><path d={icon.path} /></svg>;
}

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

export function SignIn() {
  const [providers, setProviders] = useState<Provider[]>([]);
  const [step, setStep] = useState<Step>(() => {
    const s = new URLSearchParams(location.search).get("step");
    if (s === "code") return { kind: "code", purpose: "signIn" };
    if (s === "password") return { kind: "password" };
    return { kind: "start" };
  });
  const [email, setEmail] = useState(() => new URLSearchParams(location.search).get("email") ?? "");
  const [password, setPassword] = useState("");
  const [code, setCode] = useState("");
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [cooldown, setCooldown] = useState(0);
  const emailRef = useRef<HTMLInputElement>(null);

  useEffect(() => { call("auth.providers").then((p) => setProviders([...p].sort((a, b) => ORDER.indexOf(a.id) - ORDER.indexOf(b.id)))); }, []);
  useEffect(() => { if (cooldown <= 0) return; const id = setTimeout(() => setCooldown((c) => c - 1), 1000); return () => clearTimeout(id); }, [cooldown]);

  const validEmail = /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim());

  async function run<T>(label: string, fn: () => Promise<T>): Promise<T | undefined> {
    setBusy(label); setError(null); setNotice(null);
    try { return await fn(); }
    catch (e) { setError(errorText(e)); return undefined; }
    finally { setBusy(null); }
  }

  const finish = (status?: string) => { if (status === "signedIn") setStep({ kind: "done" }); };

  const oauth = async (p: Provider) => {
    setStep({ kind: "browser", provider: p });
    const r = await run("oauth", () => call("auth.oauth", { provider: p.id }));
    if (r?.status === "signedIn") finish(r.status);
    else setStep({ kind: "start" });
  };
  const sendCode = async () => {
    if (!validEmail) { setError("Enter your email address, like name@company.com."); emailRef.current?.focus(); return; }
    const r = await run("send", () => call("auth.sendCode", { email }));
    if (r?.status === "codeSent") { setCode(""); setCooldown(30); setStep({ kind: "code", purpose: "signIn" }); }
  };
  const signInWithPassword = async () => {
    if (!validEmail) { setError("Enter your email address, like name@company.com."); return; }
    if (!password) { setError("Enter your password."); return; }
    const r = await run("password", () => call("auth.password", { email, password }));
    if (r?.status === "verifyEmail") { setPassword(""); setCode(""); setCooldown(30); setStep({ kind: "code", purpose: "verifyEmail" }); }
    else finish(r?.status);
  };
  const verify = async (value: string) => {
    if (value.length !== 6 || step.kind !== "code") return;
    const method = step.purpose === "signIn" ? "auth.verifyCode" : "auth.verifyEmail";
    const r = await run("verify", () => call(method, { email, code: value }));
    if (r) finish(r.status); else setCode("");
  };
  const resend = async () => {
    if (step.kind !== "code" || cooldown > 0) return;
    const method = step.purpose === "signIn" ? "auth.sendCode" : "auth.resendVerification";
    const r = await run("resend", () => call(method, { email }));
    if (r) { setCooldown(30); setNotice(`New code sent to ${email}.`); }
  };

  return (
    <div className="signin">
      <div className="signin-drag" data-drag />
      <main className="signin-col" aria-live="polite">
        <span className="signin-mark"><Mark size={36} /></span>

        {step.kind === "done" && (
          <>
            <h1 className="signin-h">You’re signed in</h1>
            <p className="signin-sub">You can close this window.</p>
          </>
        )}

        {step.kind === "browser" && (
          <>
            <h1 className="signin-h">Continue in your browser</h1>
            <p className="signin-sub">Finish signing in with {step.provider.title}. This window updates when you’re done.</p>
            <div className="signin-waiting" role="status"><ProviderIcon id={step.provider.id} /><span className="mc-dots" aria-hidden="true"><i /><i /><i /></span></div>
            <button className="btn s signin-wide" onClick={() => { call("auth.cancel"); setStep({ kind: "start" }); }}>Cancel</button>
          </>
        )}

        {(step.kind === "start" || step.kind === "password") && (
          <>
            <h1 className="signin-h">Sign in to Resonant</h1>
            <p className="signin-sub">Optional — Resonant is free, offline, and open source. Your dictations and meetings stay on {thisDevice()}.</p>

            <div className="signin-providers">
              {providers.map((p) => (
                <button key={p.id} className="btn s signin-wide signin-provider" disabled={!!busy} onClick={() => oauth(p)}>
                  <ProviderIcon id={p.id} />Continue with {p.title}
                </button>
              ))}
            </div>

            <form className="signin-email" noValidate onSubmit={(e) => { e.preventDefault(); step.kind === "password" ? signInWithPassword() : sendCode(); }}>
              <span className="eyebrow signin-or">Or with email</span>
              <label className="field">
                <span className="field-l">Email</span>
                <input ref={emailRef} type="email" autoComplete="email" inputMode="email" placeholder="name@company.com"
                  value={email} onChange={(e) => { setEmail(e.target.value); setError(null); }}
                  aria-invalid={!!error && !validEmail} aria-describedby={error ? "signin-err" : undefined} />
              </label>
              {step.kind === "password" && (
                <label className="field">
                  <span className="field-l">Password</span>
                  <input type="password" autoComplete="current-password" value={password} autoFocus
                    onChange={(e) => { setPassword(e.target.value); setError(null); }} aria-describedby={error ? "signin-err" : undefined} />
                </label>
              )}
              {error && <p className="field-err" id="signin-err" role="alert">{error}</p>}
              <button className="btn p signin-wide" type="submit" disabled={!!busy}>
                {busy === "send" ? "Sending code…" : busy === "password" ? "Signing in…" : step.kind === "password" ? "Sign in" : "Email me a code"}
              </button>
              <button type="button" className="signin-link" onClick={() => { setError(null); setStep(step.kind === "password" ? { kind: "start" } : { kind: "password" }); }}>
                {step.kind === "password" ? "Email me a code instead" : "Use a password instead"}
              </button>
            </form>
          </>
        )}

        {step.kind === "code" && (
          <>
            <h1 className="signin-h">{step.purpose === "signIn" ? "Check your email" : "Verify your email"}</h1>
            <p className="signin-sub">Enter the 6-digit code we sent to <b>{email}</b>.</p>
            <form className="signin-email" onSubmit={(e) => { e.preventDefault(); verify(code); }}>
              <OTPField.Root length={6} value={code} onValueChange={(v) => { setCode(v); setError(null); }} onValueComplete={(v) => verify(v)}
                className="otp" aria-label="6-digit code" validationType="numeric" disabled={busy === "verify"} autoComplete="one-time-code">
                {Array.from({ length: 6 }, (_, i) => <OTPField.Input key={i} className="otp-cell" autoFocus={i === 0} aria-describedby={error ? "signin-err" : undefined} />)}
              </OTPField.Root>
              {error && <p className="field-err" id="signin-err" role="alert">{error}</p>}
              {notice && !error && <p className="signin-note" role="status">{notice}</p>}
              <button className="btn p signin-wide" type="submit" disabled={code.length !== 6 || !!busy}>
                {busy === "verify" ? "Checking…" : step.purpose === "signIn" ? "Sign in" : "Verify email"}
              </button>
              <div className="signin-row">
                <button type="button" className="signin-link" onClick={() => { setError(null); setCode(""); setStep({ kind: "start" }); }}>Use a different email</button>
                <button type="button" className="signin-link" disabled={cooldown > 0 || !!busy} onClick={resend}>
                  {cooldown > 0 ? `Resend in ${cooldown}s` : "Resend code"}
                </button>
              </div>
            </form>
          </>
        )}
      </main>
      <footer className="signin-foot">
        <button className="signin-link quiet" onClick={() => call("auth.openAccount")}>Manage your account on the web</button>
      </footer>
    </div>
  );
}
