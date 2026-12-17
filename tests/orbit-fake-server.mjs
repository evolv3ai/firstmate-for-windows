#!/usr/bin/env node
// A loopback stand-in for Orbit's MCP endpoint, for tests/fm-procevent-orbit.test.sh.
//
// Usage: orbit-fake-server.mjs <directory>
//
// <directory>/db.json holds the tasks, comments, statuses, labels and docs, and is
// read again on every request, so a test edits it between cycles.
// <directory>/mode, when present, names one fault to act out:
//   down           answer every request with HTTP 503
//   refuse-reply   refuse create_comment
//   lost-reply     store the comment, then answer HTTP 500
//   refuse-move    refuse update_task
// <directory>/calls.log gets one line per tool call: <token> <tool> <arguments>.
// <directory>/port gets the listening port once the server is ready.
// Answers are sent as an event stream when db.json sets "sse".

import { appendFileSync, existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import http from "node:http";
import path from "node:path";

const directory = process.argv[2];
const at = (name) => path.join(directory, name);
const load = () => JSON.parse(readFileSync(at("db.json"), "utf8"));
const save = (db) => writeFileSync(at("db.json"), JSON.stringify(db, null, 2));

class Refusal extends Error {}

function runTool(db, mode, name, args) {
  const task = () => {
    const found = db.tasks[args.task_id];
    if (!found) throw new Refusal("not found");
    return found;
  };
  switch (name) {
    case "get_task":
      return task();
    case "list_comments": {
      // Two per page, so every reader has to follow the cursor, and newest
      // first, so none may rely on the order.
      const all = [...(task(), db.comments[args.task_id] ?? [])].reverse();
      const start = Number(args.cursor ?? 0);
      return { items: all.slice(start, start + 2), next_cursor: start + 2 < all.length ? String(start + 2) : null };
    }
    case "list_task_statuses":
      return { items: db.statuses, next_cursor: null };
    case "list_labels":
      return { items: db.labels, next_cursor: null };
    case "create_comment": {
      if (mode === "refuse-reply") throw new Refusal("comments are closed");
      task();
      const list = (db.comments[args.task_id] ??= []);
      list.push({
        id: `reply-${args.task_id}-${list.length}`,
        author_id: "user-captain",
        author_service_account: { id: "svc-1", name: "fleet" },
        body: args.body,
        created_at: new Date(Date.UTC(2026, 0, 1, 0, 0, list.length)).toISOString(),
      });
      save(db);
      return { id: "posted" };
    }
    case "update_task": {
      if (mode === "refuse-move") throw new Refusal("version conflict");
      const found = task();
      if (args.expected_version !== found.version) throw new Refusal("version conflict");
      found.status_id = args.status_id;
      found.version += 1;
      save(db);
      return found;
    }
    case "get_doc":
      if (!db.docs[args.page_id]) throw new Refusal("not found");
      return db.docs[args.page_id];
    case "update_doc": {
      const doc = db.docs[args.page_id];
      if (args.expected_version !== doc.version) throw new Refusal("version conflict");
      doc.markdown = args.markdown;
      doc.version += 1;
      save(db);
      return doc;
    }
    default:
      throw new Refusal(`unknown tool ${name}`);
  }
}

const server = http.createServer(async (request, response) => {
  let body = "";
  for await (const chunk of request) body += chunk;
  const message = JSON.parse(body);
  const mode = existsSync(at("mode")) ? readFileSync(at("mode"), "utf8").trim() : "";
  const token = (request.headers.authorization ?? "").replace(/^Bearer /, "");
  if (mode === "down") return response.writeHead(503).end("token was " + token);
  const db = load();
  if (!db.tokens.includes(token)) return response.writeHead(401).end();
  if (message.id === undefined) return response.writeHead(202).end();
  let reply;
  if (message.method === "initialize") {
    reply = { result: { protocolVersion: "2025-06-18", capabilities: {}, serverInfo: { name: "fake", version: "0" } } };
  } else {
    const { name, arguments: args } = message.params;
    appendFileSync(at("calls.log"), `${token} ${name} ${JSON.stringify(args)}\n`);
    try {
      const value = runTool(db, mode, name, args);
      if (mode === "lost-reply" && name === "create_comment") return response.writeHead(500).end();
      reply = { result: { content: [{ type: "text", text: JSON.stringify(value) }] } };
    } catch (error) {
      if (!(error instanceof Refusal)) throw error;
      reply = { result: { isError: true, content: [{ type: "text", text: `${error.message} (${token})` }] } };
    }
  }
  const text = JSON.stringify({ jsonrpc: "2.0", id: message.id, ...reply });
  response.setHeader("mcp-session-id", "session-1");
  if (db.sse) {
    // Left open on purpose: a reader must stop at its own answer.
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.write(`: hello\n\nevent: message\ndata: ${text}\n\n`);
    return undefined;
  }
  return response.writeHead(200, { "content-type": "application/json" }).end(text);
});

server.listen(0, "127.0.0.1", () => {
  writeFileSync(at("port.tmp"), String(server.address().port));
  renameSync(at("port.tmp"), at("port"));
});
