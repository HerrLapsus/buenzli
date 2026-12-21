export interface RunnerSourceLike {
  runner: string;
  model: string;
  facet: string;
}

export interface FindingLike {
  id: string;
  path: string;
  start_line: number;
  end_line: number;
  facet: string;
  severity: string;
  impact: string;
  likelihood: string;
  title: string;
  rationale: string;
  suggestion: string | null;
  sources: RunnerSourceLike[];
}

export interface DiffLineLike {
  kind: "added" | "removed" | "context";
  content: string;
}

export interface CodeSnippetLike {
  path: string;
  start_line: number;
  end_line: number;
  lines: DiffLineLike[];
}

export const DEFAULT_API_BASE = "http://127.0.0.1:4800";

export function resolveApiBase(configured?: string): string {
  if (!configured || !configured.trim()) {
    return DEFAULT_API_BASE;
  }
  try {
    const parsed = new URL(configured.trim());
    const host = parsed.hostname.toLowerCase();
    const isLoopback =
      host === "127.0.0.1" ||
      host === "localhost" ||
      host === "::1" ||
      host === "[::1]";
    if (
      parsed.protocol === "http:" &&
      isLoopback &&
      !parsed.username &&
      !parsed.password
    ) {
      return `${parsed.protocol}//${parsed.host}`;
    }
  } catch {
    // Fall back to default loopback endpoint if value is malformed
  }
  return DEFAULT_API_BASE;
}

export function sourceModelKey(source: RunnerSourceLike): string {
  return `${source.runner}/${source.model}`;
}

export function uniqueModelKeys(sources: RunnerSourceLike[]): string[] {
  const seen = new Set<string>();
  for (const s of sources) {
    seen.add(sourceModelKey(s));
  }
  return Array.from(seen);
}

export function isConsensusFinding(finding: Pick<FindingLike, "sources">): boolean {
  return uniqueModelKeys(finding.sources).length > 1;
}

export function safeFence(content: string): string {
  let maxRun = 0;
  let current = 0;
  for (let i = 0; i < content.length; i += 1) {
    if (content[i] === "`") {
      current += 1;
      if (current > maxRun) maxRun = current;
    } else {
      current = 0;
    }
  }
  return "`".repeat(Math.max(3, maxRun + 1));
}

export function formatFindingForAgent(
  finding: FindingLike,
  snippet?: CodeSnippetLike,
): string {
  const models = uniqueModelKeys(finding.sources).join(", ");
  const lines: string[] = [
    `Please review and fix this ${finding.severity.toUpperCase()} (${finding.facet}) finding from buenzli:`,
    "",
    `- Title: ${finding.title}`,
    `- Location: ${finding.path}:${finding.start_line}-${finding.end_line}`,
    `- Impact: ${finding.impact} | Likelihood: ${finding.likelihood}`,
    `- Reported by: ${models}`,
    `- Finding ID: ${finding.id}`,
  ];
  if (finding.rationale) {
    lines.push("", "Rationale:", finding.rationale);
  }
  if (snippet && snippet.lines.length > 0) {
    const hunk = snippet.lines
      .map((l) => {
        const prefix =
          l.kind === "added" ? "+" : l.kind === "removed" ? "-" : " ";
        return `${prefix}${l.content}`;
      })
      .join("\n");
    const fence = safeFence(hunk);
    lines.push(
      "",
      `Referenced diff (${snippet.path}:${snippet.start_line}-${snippet.end_line}):`,
      `${fence}diff`,
      hunk,
      fence,
    );
  }
  if (finding.suggestion) {
    const fence = safeFence(finding.suggestion);
    lines.push("", "Suggested fix:", fence, finding.suggestion, fence);
  }
  return lines.join("\n");
}
