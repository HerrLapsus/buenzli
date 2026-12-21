import { createSignal } from "solid-js";

export default function App() {
  const [status] = createSignal("Ready for Phase 1 — local git diff & Gleam backend");

  return (
    <main class="shell">
      <header class="header">
        <span class="badge">buenzli</span>
        <span class="meta">Tauri v2 · SolidJS · Gleam</span>
      </header>
      <section class="card">
        <h1>Suuberi Reviews.</h1>
        <p class="subtitle">
          Lean, cross-platform, agentic code review without the bloat.
        </p>
        <p class="status">{status()}</p>
      </section>
    </main>
  );
}
