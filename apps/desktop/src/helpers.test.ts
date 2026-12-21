import assert from "node:assert/strict";
import test from "node:test";
import {
  DEFAULT_API_BASE,
  formatFindingForAgent,
  isConsensusFinding,
  resolveApiBase,
  safeFence,
  uniqueModelKeys,
} from "./helpers.ts";

test("resolveApiBase allows loopback HTTP only and rejects remote/userinfo URLs", () => {
  assert.equal(resolveApiBase(undefined), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://127.0.0.1:4899/ignored"), "http://127.0.0.1:4899");
  assert.equal(resolveApiBase("http://localhost:5000"), "http://localhost:5000");
  assert.equal(resolveApiBase("https://evil.example"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://evil.example:4800"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("http://user:pass@127.0.0.1:4800"), DEFAULT_API_BASE);
  assert.equal(resolveApiBase("not a url"), DEFAULT_API_BASE);
});

test("uniqueModelKeys and isConsensusFinding distinguish multi-model agreement", () => {
  const singleModel = [
    { runner: "claude", model: "default", facet: "security" },
    { runner: "claude", model: "default", facet: "performance" },
  ];
  assert.deepEqual(uniqueModelKeys(singleModel), ["claude/default"]);
  assert.equal(isConsensusFinding({ sources: singleModel }), false);

  const multiModel = [
    { runner: "claude", model: "default", facet: "security" },
    { runner: "openai", model: "gpt-4.1", facet: "security" },
  ];
  assert.deepEqual(uniqueModelKeys(multiModel), ["claude/default", "openai/gpt-4.1"]);
  assert.equal(isConsensusFinding({ sources: multiModel }), true);
});

test("formatFindingForAgent renders targeted hunk and dynamic backtick fences", () => {
  assert.equal(safeFence("plain code"), "```");
  assert.equal(safeFence("has ``` inside"), "````");

  const prompt = formatFindingForAgent(
    {
      id: "src/auth.gleam:2:security:token-leak",
      path: "src/auth.gleam",
      start_line: 2,
      end_line: 3,
      facet: "security",
      severity: "major",
      impact: "high",
      likelihood: "medium",
      title: "Token leak",
      rationale: "Do not log raw tokens.",
      suggestion: "```gleam\nredact(token)\n```",
      sources: [{ runner: "claude", model: "default", facet: "security" }],
    },
    {
      path: "src/auth.gleam",
      start_line: 2,
      end_line: 3,
      lines: [{ kind: "added", content: "io.println(token)" }],
    },
  );
  assert.match(prompt, /MAJOR \(security\)/);
  assert.match(prompt, /\+io\.println\(token\)/);
  assert.match(prompt, /````\n```gleam/);
});
