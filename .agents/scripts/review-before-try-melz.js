#!/usr/bin/env node
"use strict";

const fs = require("fs");
const os = require("os");

function expandHome(p) {
  if (!p) return "";
  if (p.startsWith("~/")) return os.homedir() + p.slice(1);
  return p;
}

function getLastAssistantText(transcriptPath) {
  const resolved = expandHome(transcriptPath);
  if (!resolved || !fs.existsSync(resolved)) return "";
  const raw = fs.readFileSync(resolved, "utf8");
  const lines = raw.split(/\r?\n/);
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i].trim();
    if (!line) continue;
    try {
      const obj = JSON.parse(line);
      const isModel =
        obj.source === "MODEL" ||
        obj.type === "PLANNER_RESPONSE" ||
        obj.role === "assistant";
      if (isModel && typeof obj.content === "string" && obj.content.trim().length > 0) {
        return obj.content;
      }
    } catch (_) {
      // ignore malformed lines
    }
  }
  return "";
}

function asksUserToTryMelz(text) {
  if (!text) return false;
  const direct =
    /\b(try|test|launch|launching|run|spin)\s+(?:out\s+)?[`"']?melz[`"']?\b/i.test(text) ||
    /\bgive\s+[`"']?melz[`"']?\s+(?:a|another)\s+(?:try|spin|shot|go)\b/i.test(text);
  if (direct) return true;

  const mentionsMelz = /\bmelz\b/i.test(text);
  const invitesTry = /\bgive\s+it\s+(?:a|another)\s+(?:try|spin|shot|go)\b|\btry\s+it\s+(?:now|again)\b/i.test(text);
  return mentionsMelz && invitesTry;
}

function main() {
  let input = "";
  try {
    input = fs.readFileSync(0, "utf8");
  } catch (_) {
    process.stdout.write("{}");
    return;
  }

  let payload = {};
  try {
    payload = JSON.parse(input || "{}");
  } catch (_) {
    process.stdout.write("{}");
    return;
  }

  // Prevent infinite loops on continuation turns or non-idle stops
  if (payload.continuationActive || payload.fullyIdle === false) {
    process.stdout.write("{}");
    return;
  }
  if (payload.terminationReason && payload.terminationReason !== "NO_TOOL_CALL") {
    process.stdout.write("{}");
    return;
  }

  const lastText = getLastAssistantText(payload.transcriptPath);
  if (asksUserToTryMelz(lastText)) {
    process.stdout.write(
      JSON.stringify({
        decision: "continue",
        reason:
          "Before asking the user to try melz again, run the /thermo-nuclear-code-quality-review skill (/home/dev/.gemini/config/skills/thermo-nuclear-code-quality-review/SKILL.md) on your changes, fix any blockers or structural issues found, verify with `odin check src -vet` and tests, and only then hand back to the user.",
      })
    );
    return;
  }

  process.stdout.write("{}");
}

main();
