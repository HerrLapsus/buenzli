import { For, Show, createEffect, createSignal, on } from "solid-js";
import type { ConfigResponse, QualityBar, StartReviewPayload } from "../types";

interface ReviewLauncherProps {
  config: ConfigResponse;
  starting: boolean;
  error: string | null;
  carriedSettledIds: string[];
  onStart: (payload: StartReviewPayload) => Promise<void>;
  onClose: () => void;
}

const BAR_DESCRIPTIONS: Record<QualityBar, string> = {
  lenient: "lenient (block critical)",
  standard: "standard (block critical + major)",
  strict: "strict (block critical + major + minor)",
};

export function ReviewLauncher(props: ReviewLauncherProps) {
  const [baseRef, setBaseRef] = createSignal("main");
  const [prRef, setPrRef] = createSignal("");
  const [committedOnly, setCommittedOnly] = createSignal(false);
  const [bar, setBar] = createSignal<QualityBar>(props.config.default_bar);
  const [selectedFacets, setSelectedFacets] = createSignal<string[]>([
    ...props.config.default_facets,
  ]);
  const [selectedRunners, setSelectedRunners] = createSignal<string[]>([
    props.config.runners[0]?.spec ?? "claude",
  ]);
  const [customRunner, setCustomRunner] = createSignal("");
  const [extraHintsText, setExtraHintsText] = createSignal("");
  const [includeSettled, setIncludeSettled] = createSignal(true);

  // Sync launcher defaults whenever the active repository changes
  createEffect(
    on(
      () => props.config.repo_dir ?? props.config.repo,
      () => {
        setBar(props.config.default_bar);
        setSelectedFacets([...props.config.default_facets]);
      },
      { defer: true },
    ),
  );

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
    if (props.starting) return;
    const extraHints = extraHintsText()
      .split("\n")
      .map((line) => line.trim())
      .filter((line) => line.length > 0);
    const pr = prRef().trim();
    await props.onStart({
      base_ref: baseRef().trim() || "main",
      ...(pr ? { pr } : {}),
      committed_only: committedOnly(),
      facets: selectedFacets(),
      runners: selectedRunners(),
      hints: extraHints,
      bar: bar(),
      settled_ids: includeSettled() ? props.carriedSettledIds : [],
    });
  };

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
            disabled={prRef().trim().length > 0}
            required={prRef().trim().length === 0}
          />
        </label>

        <label class="field">
          <span>GitHub PR (optional, via gh CLI)</span>
          <input
            type="text"
            value={prRef()}
            onInput={(e) => setPrRef(e.currentTarget.value)}
            placeholder="#14 or https://github.com/..."
          />
        </label>

        <label class="field">
          <span>Quality Bar</span>
          <select
            value={bar()}
            onChange={(e) => setBar(e.currentTarget.value as QualityBar)}
          >
            <For each={props.config.quality_bars}>
              {(level) => (
                <option value={level} selected={level === bar()}>
                  {BAR_DESCRIPTIONS[level] ?? level}
                </option>
              )}
            </For>
          </select>
        </label>

        <label class="field field-checkbox">
          <input
            type="checkbox"
            checked={committedOnly()}
            disabled={prRef().trim().length > 0}
            onChange={(e) => setCommittedOnly(e.currentTarget.checked)}
          />
          <span>Committed only (base...HEAD)</span>
        </label>
      </div>

      <div class="launcher-section">
        <div class="section-label">
          Specialist Facets ({selectedFacets().length})
        </div>
        <div class="chip-row">
          <For each={props.config.available_facets}>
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
          <For each={props.config.runners}>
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
              (r) => !props.config.runners.some((c) => c.spec === r),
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
            onKeyDown={(e) => {
              if (e.key === "Enter") {
                e.preventDefault();
                addCustomRunner();
              }
            }}
            placeholder="Add custom runner (e.g. claude:opus, openai-compat:qwen2.5-coder)"
          />
          <button
            type="button"
            class="btn btn-secondary"
            onClick={addCustomRunner}
          >
            Add Runner
          </button>
        </div>
      </div>

      <Show when={props.config.default_hints.length > 0}>
        <div class="standing-hints">
          <div class="section-label">
            Standing repo hints (applied automatically from .buenzli.yml)
          </div>
          <ul>
            <For each={props.config.default_hints}>{(h) => <li>{h}</li>}</For>
          </ul>
        </div>
      </Show>

      <label class="field">
        <span>Extra Per-Run Hints (one focus question per line)</span>
        <textarea
          rows={2}
          value={extraHintsText()}
          onInput={(e) => setExtraHintsText(e.currentTarget.value)}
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
          disabled={
            props.starting ||
            selectedFacets().length === 0 ||
            selectedRunners().length === 0
          }
        >
          {props.starting ? "Starting Review…" : "Run Multi-Facet Review"}
        </button>
      </div>
    </form>
  );
}
