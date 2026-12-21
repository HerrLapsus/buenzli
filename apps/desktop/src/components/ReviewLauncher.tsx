import { For, Show, createEffect, createSignal } from "solid-js";
import type { ConfigResponse, QualityBar, StartReviewPayload } from "../api";

interface ReviewLauncherProps {
  config: ConfigResponse | null;
  starting: boolean;
  error: string | null;
  carriedSettledIds: string[];
  onStart: (payload: StartReviewPayload) => Promise<void>;
  onClose: () => void;
}

export function ReviewLauncher(props: ReviewLauncherProps) {
  const [baseRef, setBaseRef] = createSignal("main");
  const [committedOnly, setCommittedOnly] = createSignal(false);
  const [bar, setBar] = createSignal<QualityBar>("strict");
  const [selectedFacets, setSelectedFacets] = createSignal<string[]>([]);
  const [selectedRunners, setSelectedRunners] = createSignal<string[]>(["claude"]);
  const [customRunner, setCustomRunner] = createSignal("");
  const [hintsText, setHintsText] = createSignal("");
  const [includeSettled, setIncludeSettled] = createSignal(true);
  const [initialized, setInitialized] = createSignal(false);

  createEffect(() => {
    const cfg = props.config;
    if (cfg && !initialized()) {
      setBar(cfg.default_bar);
      setSelectedFacets([...cfg.default_facets]);
      setHintsText(cfg.default_hints.join("\n"));
      setInitialized(true);
    }
  });

  const toggleFacet = (facet: string) => {
    const current = selectedFacets();
    if (current.includes(facet)) {
      if (current.length > 1) {
        setSelectedFacets(current.filter((f) => f !== facet));
      }
    } else {
      setSelectedFacets([...current, facet]);
    }
  };

  const toggleRunner = (spec: string) => {
    const current = selectedRunners();
    if (current.includes(spec)) {
      if (current.length > 1) {
        setSelectedRunners(current.filter((r) => r !== spec));
      }
    } else {
      setSelectedRunners([...current, spec]);
    }
  };

  const addCustomRunner = () => {
    const trimmed = customRunner().trim();
    if (!trimmed) return;
    if (!selectedRunners().includes(trimmed)) {
      setSelectedRunners([...selectedRunners(), trimmed]);
    }
    setCustomRunner("");
  };

  const submit = async (e: Event) => {
    e.preventDefault();
    const hints = hintsText()
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.length > 0);
    await props.onStart({
      base_ref: baseRef().trim() || "main",
      committed_only: committedOnly(),
      facets: selectedFacets(),
      runners: selectedRunners(),
      hints,
      bar: bar(),
      settled_ids: includeSettled() ? props.carriedSettledIds : [],
    });
  };

  const availableFacets = () =>
    props.config?.available_facets ?? [
      "security",
      "performance",
      "sloppiness",
      "architecture",
      "correctness",
      "contracts",
      "tests",
      "holistic",
    ];

  return (
    <form class="launcher-panel" onSubmit={submit}>
      <div class="launcher-head">
        <h2>Start Agentic Review</h2>
        <button type="button" class="btn btn-ghost" onClick={props.onClose}>
          Close
        </button>
      </div>

      <div class="launcher-grid">
        <label class="field">
          <span>Git Base Ref</span>
          <input
            type="text"
            value={baseRef()}
            onInput={(e) => setBaseRef(e.currentTarget.value)}
            placeholder="main"
            required
          />
        </label>

        <label class="field">
          <span>Quality Bar</span>
          <select
            value={bar()}
            onChange={(e) => setBar(e.currentTarget.value as QualityBar)}
          >
            <option value="lenient">lenient (block critical)</option>
            <option value="standard">standard (block critical + major)</option>
            <option value="strict">strict (block critical + major + minor)</option>
          </select>
        </label>

        <label class="field field-checkbox">
          <input
            type="checkbox"
            checked={committedOnly()}
            onChange={(e) => setCommittedOnly(e.currentTarget.checked)}
          />
          <span>Committed only (base...HEAD)</span>
        </label>
      </div>

      <div class="launcher-section">
        <div class="section-label">Specialist Facets ({selectedFacets().length})</div>
        <div class="chip-row">
          <For each={availableFacets()}>
            {(facet) => (
              <button
                type="button"
                class={`chip ${selectedFacets().includes(facet) ? "chip-active" : ""}`}
                onClick={() => toggleFacet(facet)}
              >
                {facet}
              </button>
            )}
          </For>
        </div>
      </div>

      <div class="launcher-section">
        <div class="section-label">
          Runners / Models ({selectedRunners().length} selected — select multiple to compare)
        </div>
        <div class="chip-row">
          <For each={props.config?.runners ?? []}>
            {(entry) => (
              <button
                type="button"
                class={`chip ${selectedRunners().includes(entry.spec) ? "chip-active" : ""}`}
                onClick={() => toggleRunner(entry.spec)}
                title={
                  entry.env_var
                    ? `${entry.kind} · env: ${entry.env_var} (${entry.configured ? "configured" : "missing key"})`
                    : `${entry.kind} (official headless CLI)`
                }
              >
                <span>{entry.spec}</span>
                <span class={`dot ${entry.configured ? "dot-ok" : "dot-warn"}`} />
              </button>
            )}
          </For>
          <For
            each={selectedRunners().filter(
              (r) => !(props.config?.runners ?? []).some((c) => c.spec === r),
            )}
          >
            {(spec) => (
              <button
                type="button"
                class="chip chip-active"
                onClick={() => toggleRunner(spec)}
              >
                {spec}
              </button>
            )}
          </For>
        </div>
        <div class="custom-runner-row">
          <input
            type="text"
            value={customRunner()}
            onInput={(e) => setCustomRunner(e.currentTarget.value)}
            placeholder="Add custom runner (e.g. claude:opus, openai-compat:qwen2.5-coder)"
          />
          <button type="button" class="btn btn-secondary" onClick={addCustomRunner}>
            Add Runner
          </button>
        </div>
      </div>

      <label class="field">
        <span>Reviewer Hints (one focus question per line)</span>
        <textarea
          rows={2}
          value={hintsText()}
          onInput={(e) => setHintsText(e.currentTarget.value)}
          placeholder="Check error handling around retries…"
        />
      </label>

      <Show when={props.carriedSettledIds.length > 0}>
        <label class="field-checkbox">
          <input
            type="checkbox"
            checked={includeSettled()}
            onChange={(e) => setIncludeSettled(e.currentTarget.checked)}
          />
          <span>
            Carry forward {props.carriedSettledIds.length} settled finding ID(s) from current review
          </span>
        </label>
      </Show>

      <Show when={props.error}>
        <p class="inline-error" role="alert">
          {props.error}
        </p>
      </Show>

      <div class="launcher-actions">
        <button
          type="submit"
          class="btn btn-primary"
          disabled={props.starting || selectedFacets().length === 0 || selectedRunners().length === 0}
        >
          {props.starting ? "Starting Review…" : "Run Multi-Facet Review"}
        </button>
      </div>
    </form>
  );
}
