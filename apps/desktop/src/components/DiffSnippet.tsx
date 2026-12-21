import { For, Show } from "solid-js";
import type { CodeSnippet } from "../types";

interface DiffSnippetProps {
  snippet: CodeSnippet | undefined;
  fallbackPath: string;
  startLine: number;
  endLine: number;
}

export function DiffSnippet(props: DiffSnippetProps) {
  return (
    <section class="snippet-box" aria-label="Referenced code snippet">
      <header class="snippet-header">
        <span class="snippet-path">
          {props.snippet?.path ?? props.fallbackPath}
        </span>
        <span class="snippet-range">
          L{props.snippet?.start_line ?? props.startLine}–
          {props.snippet?.end_line ?? props.endLine}
        </span>
      </header>
      <Show
        when={props.snippet && props.snippet.lines.length > 0}
        fallback={
          <p class="snippet-empty">
            No matching diff hunk was found for this location (file may be unchanged or outside the diff context).
          </p>
        }
      >
        <div class="snippet-scroll">
          <table class="diff-table">
            <tbody>
              <For each={props.snippet!.lines}>
                {(line) => {
                  const marker =
                    line.kind === "added"
                      ? "+"
                      : line.kind === "removed"
                        ? "-"
                        : " ";
                  return (
                    <tr class={`diff-row diff-${line.kind}`}>
                      <td class="diff-ln">{line.old_line ?? ""}</td>
                      <td class="diff-ln">{line.new_line ?? ""}</td>
                      <td class="diff-marker">{marker}</td>
                      <td class="diff-code">{line.content}</td>
                    </tr>
                  );
                }}
              </For>
            </tbody>
          </table>
        </div>
      </Show>
    </section>
  );
}
