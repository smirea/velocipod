import { describe, expect, test } from "bun:test";
import { parseAdDetectionOutput, parseAgyModels, parseGrokModels } from "./harnesses";

describe("harness parsers", () => {
  test("extracts ad spans from wrapped CLI JSON, fenced markdown, and NDJSON output", () => {
    const wrapped = JSON.stringify({
      type: "result",
      structured_output: {
        segments: [{ startIndex: 2, endIndex: 5, kind: "sponsor", label: "Acme", confidence: 0.95 }],
      },
    });
    expect(parseAdDetectionOutput(wrapped)).toEqual([
      { startIndex: 2, endIndex: 5, kind: "sponsor", label: "Acme", confidence: 0.95 },
    ]);

    const fenced = "Here is the JSON:\n```json\n{\"segments\":[{\"startIndex\":10,\"endIndex\":14,\"kind\":\"ad\",\"label\":\"Midroll\",\"confidence\":0.9}]}\n```";
    expect(parseAdDetectionOutput(fenced)).toEqual([
      { startIndex: 10, endIndex: 14, kind: "ad", label: "Midroll", confidence: 0.9 },
    ]);

    const ndjson = [
      JSON.stringify({ type: "progress", message: "thinking" }),
      JSON.stringify({ type: "message", text: "{\"segments\":[]}" }),
    ].join("\n");
    expect(parseAdDetectionOutput(ndjson)).toEqual([]);
  });

  test("parses grok and agy model catalogs with reasoning efforts", () => {
    const grok = parseGrokModels(
      "Logged in via grok.com\nDefault model: grok-4.7\n* grok-4.7 (recommended)\n- grok-4.6\n",
    );
    expect(grok.loggedIn).toBe(true);
    expect(grok.defaultModel).toBe("grok-4.7");
    expect(grok.models.map((m) => m.id)).toEqual(["grok-4.7", "grok-4.6"]);
    expect(grok.models[0]!.reasoningEfforts).toContain("medium");

    const agy = parseAgyModels(
      "gemini-4-neon-low\tGemini 4 Neon (Low)\ngemini-4-neon-high\tGemini 4 Neon (High)\n",
    );
    expect(agy).toEqual([
      {
        id: "gemini-4-neon",
        label: "Gemini 4 Neon",
        reasoningEfforts: ["low", "high"],
        defaultEffort: "low",
      },
    ]);
  });
});
