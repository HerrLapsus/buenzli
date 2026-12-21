import { For, Show, createEffect, createMemo, createSignal, on } from "solid-js";
import type { ChatTurn, RunnerCatalogEntry } from "../types";

interface FindingChatProps {
  findingId: string;
  messages: ChatTurn[];
  runners: RunnerCatalogEntry[];
  reviewRunners: string[];
  busy: boolean;
  error: string | null;
  onSend: (message: string, runnerOverride?: string) => Promise<void>;
}

export function FindingChat(props: FindingChatProps) {
  const [draft, setDraft] = createSignal("");
  const [selectedRunner, setSelectedRunner] = createSignal("");
  let selectRef: HTMLSelectElement | undefined;

  const findingId = createMemo(() => props.findingId);
  createEffect(
    on(
      findingId,
      () => {
        setDraft("");
      },
      { defer: true },
    ),
  );

  const runnerOptions = createMemo(() => {
    const merged = new Set<string>(props.reviewRunners);
    for (const entry of props.runners) {
      merged.add(entry.spec);
    }
    return Array.from(merged);
  });

  createEffect(() => {
    const options = runnerOptions();
    const current = selectedRunner();
    if (current && !options.includes(current)) {
      setSelectedRunner("");
    }
    if (selectRef) {
      selectRef.value = selectedRunner();
    }
  });

  const handleSubmit = async (e?: Event) => {
    e?.preventDefault();
    const text = draft().trim();
    if (!text || props.busy) return;
    const override = selectedRunner().trim() || undefined;
    try {
      await props.onSend(text, override);
      setDraft("");
    } catch {
      // Error is surfaced by parent props.error
    }
  };

  return (
    <section class="chat-panel" aria-label="Finding discussion">
      <header class="chat-header">
        <h3>Ask Agent About This Finding</h3>
        <label class="chat-runner-picker">
          <span>Runner</span>
          <select
            ref={selectRef}
            value={selectedRunner()}
            onChange={(e) => setSelectedRunner(e.currentTarget.value)}
            disabled={props.busy}
          >
            <option value="">Finding default</option>
            <For each={runnerOptions()}>
              {(spec) => (
                <option value={spec} selected={spec === selectedRunner()}>
                  {spec}
                </option>
              )}
            </For>
          </select>
        </label>
      </header>

      <div class="chat-history">
        <Show
          when={props.messages.length > 0}
          fallback={
            <p class="chat-placeholder">
              Ask a follow-up question anchored to this finding and its referenced diff snippet — or switch runners above for a second opinion.
            </p>
          }
        >
          <For each={props.messages}>
            {(turn) => (
              <article
                class={`chat-turn ${turn.role === "assistant" ? "chat-assistant" : "chat-user"}`}
              >
                <div class="chat-role">
                  {turn.role === "assistant" ? "Reviewer" : "You"}
                </div>
                <pre class="chat-body">{turn.content}</pre>
              </article>
            )}
          </For>
        </Show>
      </div>

      <Show when={props.error}>
        <p class="inline-error" role="alert">
          {props.error}
        </p>
      </Show>

      <form class="chat-form" onSubmit={handleSubmit}>
        <textarea
          rows={2}
          placeholder="Ask why this matters, verify a false positive, or request a smaller fix… (Ctrl/Cmd+Enter to send)"
          value={draft()}
          onInput={(e) => setDraft(e.currentTarget.value)}
          onKeyDown={(e) => {
            if ((e.ctrlKey || e.metaKey) && e.key === "Enter") {
              e.preventDefault();
              void handleSubmit();
            }
          }}
          disabled={props.busy}
        />
        <button
          type="submit"
          class="btn btn-primary"
          disabled={props.busy || draft().trim().length === 0}
        >
          {props.busy ? "Asking…" : "Send"}
        </button>
      </form>
    </section>
  );
}
