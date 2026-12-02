import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const cli = fileURLToPath(new URL("../plugin/bin/keydillo-cli", import.meta.url));

function runHook(args, payload, signal) {
  return new Promise((resolve) => {
    const child = spawn(cli, args, { stdio: ["pipe", "pipe", "pipe"], signal });
    let stdout = "";
    let stderr = "";
    const timer = setTimeout(() => child.kill(), 10_000);
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk) => { stdout += chunk; });
    child.stderr.on("data", (chunk) => { stderr += chunk; });
    child.stdin.on("error", () => {});
    child.on("error", () => {
      clearTimeout(timer);
      resolve(null);
    });
    child.on("close", (status) => {
      clearTimeout(timer);
      resolve({ status, stdout, stderr });
    });
    child.stdin.end(JSON.stringify(payload));
  });
}

export default function (pi) {
  if (typeof pi.registerMcpServer === "function") {
    pi.registerMcpServer("keydillo", {
      command: cli,
      args: ["mcp"],
      description: "Manage API keys stored in keydillo without exposing values.",
    });
  }

  pi.on("tool_call", async (event, ctx) => {
    if (event.toolName !== "bash") return;
    const command = typeof event.input?.command === "string" ? event.input.command : "";
    const result = await runHook(["hook"], { tool_name: "Bash", tool_input: { command }, cwd: ctx.cwd }, ctx.signal);
    if (result?.status === 2) {
      return { block: true, reason: result.stderr.trim() };
    }
  });

  pi.on("tool_result", async (event, ctx) => {
    if (event.toolName !== "bash") return;
    const command = typeof event.input?.command === "string" ? event.input.command : "";
    const output = Array.isArray(event.content)
      ? event.content.filter((part) => part.type === "text").map((part) => part.text).join("\n")
      : "";
    const result = await runHook(
      ["hook", "post"],
      { tool_name: "Bash", tool_input: { command }, tool_response: { stdout: output, stderr: "" }, cwd: ctx.cwd },
      ctx.signal,
    );
    if (!result?.stdout.trim()) return;
    try {
      const advice = JSON.parse(result.stdout)?.hookSpecificOutput?.additionalContext;
      if (typeof advice === "string" && advice.length > 0) {
        return { content: [...event.content, { type: "text", text: advice }] };
      }
    } catch {
      return;
    }
  });
}
