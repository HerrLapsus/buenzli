import assert from "node:assert/strict";
import test from "node:test";
import {
  DEFAULT_API_BASE,
  formatFindingForAgent,
  isConsensusFinding,
  resolveApiBase,
  safeFence,
  sourceModelKey,
  uniqueModelKeys,
} from "./helpers.ts";

test("resolveApiBase allows loopback HTTP only and rejects remote/HTTPS/lookalike/userinfo URLs", () => {
  assert.equal(resolveApiBase(undefined), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("   "), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://127.0.0.1:4899/ignored"), "http://127.0.0.1:4899");
  assert.equal(resolveApiBase("http://localhost:5000"), "http://localhost:5000");
  assert.equal(resolveApiBase("http://[::1]:4800"), "http://[::1]:4800");
  assert.equal(resolveApiBase("https://127.0.0.1:4800"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("https://evil.example"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://evil.example:4800"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://127.0.0.1.evil.example:4800"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://localhost.evil.example:4800"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://user:pass@127.0.0.1:4800"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("not a url"), DEFAULT_API_BASE);
});

test("sourceModelKey, uniqueModelKeys, and isConsensusFinding distinguish multi-model agreement", () => {
  assert.equal(
    sourceModelKey({ runner: "openai", model: "gpt-4.1" }),
    "openai/gpt-4.1",
  );

  const singleModel = [
    { kind: "cli", runner: "claude", model: "default", facet: "security" },
    { kind: "cli", runner: "claude", model: "default", facet: "performance" },
  ];
  assert.deepEqual(uniqueModelKeys(singleModel), ["claude/default"]);
  assert.equal(isConsensusFinding({ sources: singleModel }), false);

  const multiModel = [
    { kind: "cli", runner: "claude", model: "default", facet: "security" },
    { kind: "http_api", runner: "openai", model: "gpt-4.1", facet: "security" },
  ];
  assert.deepEqual(uniqueModelKeys(multiModel), ["claude/default", "openai/gpt-4.1"]);
  assert.equal(isConsensusFinding({ sources: multiModel }), true);
});

test("safeFence adapts to backtick runs of any length", () => {
  assert.equal(safeFence("plain code"), "```");
  assert.equal(safeFence("inline `code` and ``pair``"), "```");
  assert.equal(safeFence("has ``` inside"), "````");
  assert.equal(safeFence("has ```` four ticks"), "`````");
});

test("formatFindingForAgent renders hunks, prefixes, fences, and handles omitted fields", () => {
  const fullPrompt = formatFindingForAgent(
    {
      id: "src/auth.gleam:2:security:token-leak",
      path: "src/auth.gleam",
      start_line: 2,
      end_line: 4,
      facet: "security",
      severity: "major",
      impact: "high",
      likelihood: "medium",
      title: "Token leak",
      rationale: "Do not log raw tokens.",
      suggestion: "```gleam\nredact(token)\n```",
      status: "open",
      sources: [{ kind: "cli", runner: "claude", model: "default", facet: "security" }],
    },
    {
      path: "src/auth.gleam",
      start_line: 2,
      end_line: 4,
      lines: [
        { kind: "context", old_line: 1, new_line: 1, content: "fn log() {" },
        { kind: "removed", old_line: 2, new_line: null, content: "old_log(token)" },
        { kind: "added", old_line: null, new_line: 2, content: "io.println(\"```\" <> token)" },
      ],
    },
  );
  assert.match(fullPrompt, /MAJOR \(security\)/);
  assert.match(fullPrompt, /````diff\n fn log\(\) \{\n-old_log\(token\)\n\+io\.println/);
  assert.match(fullPrompt, /````\n```gleam/);

  const minimalPrompt = formatFindingForAgent({
    id: "src/x.gleam:1:nit:tiny",
    path: "src/x.gleam",
    start_line: 1,
    end_line: 1,
    facet: "sloppiness",
    severity: "nit",
    impact: "low",
    likelihood: "low",
    title: "Unused import",
    rationale: "",
    suggestion: null,
    status: "open",
    sources: [{ kind: "cli", runner: "claude", model: "default", facet: "sloppiness" }],
  });
  assert.doesNotMatch(minimalPrompt, /Rationale:/);
  assert.doesNotMatch(minimalPrompt, /Referenced diff/);
  assert.doesNotMatch(minimalPrompt, /Suggested fix:/);
});
