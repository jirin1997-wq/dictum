#!/usr/bin/env node
// Dictum MCP server (stdio, JSON-RPC 2.0, newline-delimited). No dependencies.
// Exposes local meeting transcripts and usage stats to an MCP client such as Claude Desktop.
// Read-only. Nothing leaves the machine except what the MCP client itself sends to its model.

import { readdir, readFile, stat } from "node:fs/promises";
import { homedir } from "node:os";
import { join, basename } from "node:path";
import { createInterface } from "node:readline";

const APP_DIR = join(homedir(), "Library", "Application Support", "Dictum");
const MEETINGS_DIR = join(APP_DIR, "Schuzky");
const USAGE_FILE = join(APP_DIR, "usage.json");
const PROTOCOL_VERSION = "2024-11-05";

const tools = [
  {
    name: "list_meetings",
    description: "List recorded meeting transcripts, newest first.",
    inputSchema: {
      type: "object",
      properties: { limit: { type: "integer", minimum: 1, maximum: 200, default: 20 } },
    },
  },
  {
    name: "read_meeting",
    description: "Read one meeting transcript (Markdown). Use a file name returned by list_meetings.",
    inputSchema: {
      type: "object",
      properties: { file: { type: "string", description: "File name, e.g. schuzka-2026-11-08_19-52.md" } },
      required: ["file"],
    },
  },
  {
    name: "search_meetings",
    description: "Find lines containing a text in all meeting transcripts (case-insensitive).",
    inputSchema: {
      type: "object",
      properties: { query: { type: "string", minLength: 2 }, limit: { type: "integer", minimum: 1, maximum: 500, default: 50 } },
      required: ["query"],
    },
  },
  {
    name: "get_usage",
    description: "Daily usage totals: dictations, words and meeting seconds per day.",
    inputSchema: { type: "object", properties: {} },
  },
];

async function listMeetingFiles() {
  let names = [];
  try {
    names = (await readdir(MEETINGS_DIR)).filter((n) => n.endsWith(".md"));
  } catch {
    return [];
  }
  const entries = await Promise.all(
    names.map(async (name) => {
      const info = await stat(join(MEETINGS_DIR, name));
      return { file: name, modified: info.mtime.toISOString(), bytes: info.size };
    }),
  );
  return entries.sort((a, b) => (a.modified < b.modified ? 1 : -1));
}

// Only plain file names inside the meetings folder. No paths, no "..".
function safeMeetingPath(file) {
  if (typeof file !== "string" || basename(file) !== file || !file.endsWith(".md")) {
    throw new Error("Invalid file name. Use a name returned by list_meetings.");
  }
  return join(MEETINGS_DIR, file);
}

async function callTool(name, args) {
  switch (name) {
    case "list_meetings": {
      const limit = Math.min(Math.max(args.limit ?? 20, 1), 200);
      return (await listMeetingFiles()).slice(0, limit);
    }
    case "read_meeting":
      return await readFile(safeMeetingPath(args.file), "utf8");
    case "search_meetings": {
      const needle = String(args.query).toLowerCase();
      const limit = Math.min(Math.max(args.limit ?? 50, 1), 500);
      const hits = [];
      for (const { file } of await listMeetingFiles()) {
        const lines = (await readFile(join(MEETINGS_DIR, file), "utf8")).split("\n");
        for (const line of lines) {
          if (line.toLowerCase().includes(needle)) {
            hits.push({ file, line });
            if (hits.length >= limit) return hits;
          }
        }
      }
      return hits;
    }
    case "get_usage": {
      try {
        return JSON.parse(await readFile(USAGE_FILE, "utf8"));
      } catch {
        return {};
      }
    }
    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}

function send(message) {
  process.stdout.write(JSON.stringify(message) + "\n");
}

function reply(id, result) {
  send({ jsonrpc: "2.0", id, result });
}

function replyError(id, code, message) {
  send({ jsonrpc: "2.0", id, error: { code, message } });
}

async function handle(request) {
  const { id, method, params = {} } = request;
  const isNotification = id === undefined;

  switch (method) {
    case "initialize":
      return reply(id, {
        protocolVersion: PROTOCOL_VERSION,
        capabilities: { tools: {} },
        serverInfo: { name: "dictum", version: "0.1.0" },
      });
    case "notifications/initialized":
      return;
    case "ping":
      return reply(id, {});
    case "tools/list":
      return reply(id, { tools });
    case "tools/call": {
      try {
        const data = await callTool(params.name, params.arguments ?? {});
        const text = typeof data === "string" ? data : JSON.stringify(data, null, 2);
        return reply(id, { content: [{ type: "text", text }], isError: false });
      } catch (error) {
        return reply(id, { content: [{ type: "text", text: error.message }], isError: true });
      }
    }
    default:
      if (!isNotification) replyError(id, -32601, `Method not found: ${method}`);
  }
}

const rl = createInterface({ input: process.stdin });
rl.on("line", (line) => {
  if (!line.trim()) return;
  let request;
  try {
    request = JSON.parse(line);
  } catch {
    return replyError(null, -32700, "Parse error");
  }
  handle(request).catch((error) => replyError(request.id ?? null, -32603, error.message));
});
