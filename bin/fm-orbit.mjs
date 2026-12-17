#!/usr/bin/env node
// fm-orbit.mjs - everything bin/fm-procevent-orbit.sh does that touches Orbit
// or this home's Orbit record: reading decision comments, choosing which of
// them are the captain's answers, replying and moving the Orbit task, and
// rewriting the Fleet Bearings pages.
//
// It never touches the backlog. The adapter runs bin/fm-captain-hold.sh itself
// and reports each result back through `intake-result`, so that script stays
// the only owner of what an answer means.
//
// Usage (every command takes --config <orbit.json> --state <directory>):
//   fm-orbit.mjs validate
//     Exit 0 when the configuration is usable; otherwise name the first fault.
//   fm-orbit.mjs check
//     Read-only live check: obtain each token, read every mapped decision task,
//     its comments and its target status, and read every bearings page. A task
//     that Orbit shows without status Ready for Human, label Decision or the
//     captain as assignee fails; it is never changed here.
//     Writes nothing to Orbit and nothing to the state directory.
//   fm-orbit.mjs collect
//     Read the comments of every mapped decision task, freeze each new captain
//     answer in the state record, and print one line per answer still waiting
//     for the intake: <key> TAB <answer|release|defer> TAB <fleet task>
//     TAB <deferral date, or ->. answers/<key>.txt holds the exact words.
//   fm-orbit.mjs intake-result --key <key> --status <n> --detail-file <path>
//     Record what the intake did. 0 is recorded, 1 or 2 is refused, and any
//     other status is a fault worth retrying on the next cycle.
//   fm-orbit.mjs settle
//     Reply on and move the Orbit task of every recorded answer. Prints
//     `pages` when a workspace has a bearings page configured.
//   fm-orbit.mjs pages --snapshot <file>
//     Rewrite each configured bearings page from fm-bearings-snapshot.sh
//     --json --fields projects output.
//   fm-orbit.mjs snapshot-failed --status <n>
//     Count one failed snapshot toward the failure budget.
//   fm-orbit.mjs report
//     Print the pending notifications as one result document, or nothing.
//   fm-orbit.mjs confirm --result <file>
//     Forget the notifications a durably captured result document carries.
//
// Exit 0 on success, 1 on an unusable configuration or failed check, 2 on
// invalid use, 3 when the state record cannot be read or written. Orbit faults
// are not exit codes: they are counted in the state record and become one
// notification per episode.
//
// Whose comment counts. A comment made by a service account carries the user id
// of the person who owns that account in author_id, so author_id alone would
// read firstmate's own replies as the captain's answers. Only a comment whose
// author_service_account is null as well is the captain's. One signed
// "Written by ..." was posted by an agent holding the captain's own key, so it
// is handed to firstmate instead of recorded. So is everything new on a task
// when one of those comments contains a question mark, is only `reconcile`, or
// says `later` without one clear future date.
//
// Applied once. A comment id enters the state record in the same atomic write
// that freezes its answer, before the intake runs. A retry after a crash
// therefore replays the identical words, which the intake treats as a no-op,
// and never reads the comment as new.
//
// Tokens come from the configured command at run time. They are held in memory
// only, are removed from every message, and travel only in the Authorization
// header to the configured endpoint; redirects are refused. The docs token is
// the captain's own key, so its client can call nothing but get_doc and
// update_doc.

import { spawnSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";

const SIGNATURE = "Written by firstmate.";
const STATE_SCHEMA = "fm-orbit-state.v1";
const CONFIG_SCHEMA = "fm-orbit.v1";
const TASK_TOOLS = ["get_task", "list_comments", "list_task_statuses", "list_labels", "create_comment", "update_task"];
const DOC_TOOLS = ["get_doc", "update_doc"];
const OPEN_STATUS = "Ready for Human";
const DECISION_LABEL = "Decision";
const TARGET_STATUS = { done: "Done", release: "Ready for Agent" };
// A fault is announced on its second consecutive cycle, so one dropped request
// is not news.
const FAILURE_BUDGET = 2;
const REQUEST_TIMEOUT_MS = Number(process.env.FM_ORBIT_REQUEST_TIMEOUT_MS) || 30_000;
const TOKEN_TIMEOUT_MS = 60_000;
// An unchanged page is still rewritten this often, so its time shows it is alive.
const PAGE_REFRESH_SECONDS = 3600;
const MAX_WORDS_IN_EVENT = 4000;

class Fault extends Error {}
// The whole workspace is unreachable, not just one task in it.
class AccessFault extends Fault {}
class StateFault extends Error {}

const now = () => Math.floor(Date.now() / 1000);
const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const isText = (value) => typeof value === "string" && value.trim() !== "";
const oneLine = (value, max = 300) => {
  const text = String(value).replace(/[\u0000-\u001f\u007f]+/g, " ").trim();
  return text.length > max ? `${text.slice(0, max - 3)}...` : text;
};

// --- configuration -----------------------------------------------------------

function loadConfig(file) {
  let config;
  try {
    config = JSON.parse(readFileSync(file, "utf8"));
  } catch (error) {
    throw new Fault(`configuration is not readable JSON: ${oneLine(error.message)}`);
  }
  const need = (ok, what) => {
    if (!ok) throw new Fault(`configuration: ${what}`);
  };
  const command = (value) => Array.isArray(value) && value.length > 0 && value.every((part) => typeof part === "string") && isText(value[0]);
  need(isObject(config) && config.schema === CONFIG_SCHEMA, `schema must be ${CONFIG_SCHEMA}`);
  let endpoint;
  try {
    endpoint = new URL(config.endpoint);
  } catch {
    need(false, "endpoint must be a URL");
  }
  const loopback = ["127.0.0.1", "localhost", "[::1]"].includes(endpoint.hostname);
  need(endpoint.protocol === "https:" || (endpoint.protocol === "http:" && loopback), "endpoint must be https");
  need(Array.isArray(config.workspaces) && config.workspaces.length > 0, "workspaces must be a non-empty list");
  const names = new Set();
  for (const workspace of config.workspaces) {
    need(isObject(workspace) && /^[A-Za-z0-9_-]+$/.test(workspace.name ?? ""), "each workspace needs a name of letters, digits, _ or -");
    const at = `workspace ${workspace.name}`;
    need(!names.has(workspace.name), `${at} is listed twice`);
    names.add(workspace.name);
    workspace.decisions ??= [];
    need(Array.isArray(workspace.decisions), `${at}: decisions must be a list`);
    if (workspace.decisions.length > 0) {
      need(isText(workspace.captain_user_id), `${at}: captain_user_id is required`);
      need(command(workspace.token_command), `${at}: token_command must be a list of strings`);
    }
    const tasks = new Set();
    for (const decision of workspace.decisions) {
      need(isObject(decision) && /^[A-Za-z0-9-]+$/.test(decision.task ?? ""), `${at}: each decision needs an Orbit task`);
      need(!tasks.has(decision.task), `${at}: ${decision.task} is mapped twice`);
      tasks.add(decision.task);
      need(/^[A-Za-z0-9._-]+$/.test(decision.fleet_task ?? ""), `${at}: ${decision.task} needs a fleet_task id`);
      need(Object.hasOwn(TARGET_STATUS, decision.on_answer ?? ""), `${at}: ${decision.task} needs on_answer done or release`);
    }
    const page = workspace.bearings;
    if (page === undefined) continue;
    need(isObject(page) && isText(page.page_id), `${at}: bearings needs a page_id`);
    need(command(page.token_command), `${at}: bearings.token_command must be a list of strings`);
    need(
      isObject(page.projects) && Object.values(page.projects).every((value) => value === "show" || value === "hide"),
      `${at}: bearings.projects must map each project to show or hide`,
    );
    page.labels ??= {};
    need(isObject(page.labels) && Object.values(page.labels).every(isText), `${at}: bearings.labels must map item ids to titles`);
  }
  return config;
}

// --- state record ------------------------------------------------------------

// A leftover file is harmless, so failing to delete one never stops a cycle.
function discard(file) {
  try {
    rmSync(file, { force: true });
  } catch {
    // Windows refuses while a virus scanner holds the file.
  }
}

class Store {
  constructor(directory) {
    this.directory = directory;
    this.file = path.join(directory, "state.json");
    try {
      mkdirSync(path.join(directory, "answers"), { recursive: true, mode: 0o700 });
      this.data = existsSync(this.file)
        ? JSON.parse(readFileSync(this.file, "utf8"))
        : { schema: STATE_SCHEMA, comments: {}, items: {}, answered: {}, failures: {}, events: [], pages: {} };
    } catch (error) {
      throw new StateFault(`cannot read ${this.file}: ${oneLine(error.message)}`);
    }
    const { data } = this;
    const maps = ["comments", "items", "answered", "failures", "pages"];
    if (!isObject(data) || data.schema !== STATE_SCHEMA || !maps.every((name) => isObject(data[name])) || !Array.isArray(data.events)) {
      throw new StateFault(`${this.file} is not a ${STATE_SCHEMA} record`);
    }
  }

  save() {
    const staged = `${this.file}.${process.pid}.tmp`;
    try {
      writeFileSync(staged, `${JSON.stringify(this.data, null, 2)}\n`, { mode: 0o600 });
      // Windows refuses the rename while a virus scanner holds either file.
      for (let attempt = 1; ; attempt += 1) {
        try {
          renameSync(staged, this.file);
          return;
        } catch (error) {
          if (attempt === 20 || !["EPERM", "EACCES", "EBUSY"].includes(error.code)) throw error;
          Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
        }
      }
    } catch (error) {
      discard(staged);
      throw new StateFault(`cannot write ${this.file}: ${oneLine(error.message)}`);
    }
  }

  wordsFile(key) {
    return path.join(this.directory, "answers", `${key}.txt`);
  }

  event(kind, fields) {
    if (fields.words && fields.words.length > MAX_WORDS_IN_EVENT) {
      fields.words = `${fields.words.slice(0, MAX_WORDS_IN_EVENT)} [cut here; read the rest in Orbit]`;
    }
    this.data.events.push({ id: randomUUID(), at: now(), kind, ...fields });
  }

  // One notification per episode: counted until the budget, then silent until
  // `recovered` ends the episode.
  failed(scope, detail) {
    const failure = (this.data.failures[scope] ??= { count: 0, announced: false });
    failure.count += 1;
    failure.detail = detail;
    if (failure.count >= FAILURE_BUDGET && !failure.announced) {
      failure.announced = true;
      this.event("failure", { scope, detail });
    }
  }

  recovered(scope) {
    delete this.data.failures[scope];
  }
}

// --- Orbit client ------------------------------------------------------------

function obtainToken(argv, what) {
  const run = spawnSync(argv[0], argv.slice(1), {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"],
    timeout: TOKEN_TIMEOUT_MS,
    windowsHide: true,
  });
  // Nothing the command printed may reach a message: it could be the secret.
  if (run.error) throw new AccessFault(`the ${what} token command could not run (${run.error.code ?? "unknown error"})`);
  if (run.status !== 0) throw new AccessFault(`the ${what} token command failed (exit ${run.status ?? run.signal})`);
  const token = run.stdout.trim();
  if (!/^[\x21-\x7e]+$/.test(token)) throw new AccessFault(`the ${what} token command printed no usable token`);
  return token;
}

class Orbit {
  static async connect(endpoint, argv, what, tools) {
    const client = new Orbit();
    client.endpoint = endpoint;
    client.token = obtainToken(argv, what);
    client.tools = tools;
    client.next = 1;
    client.headers = {};
    const hello = await client.request("initialize", {
      protocolVersion: "2025-06-18",
      capabilities: {},
      clientInfo: { name: "firstmate", version: "1" },
    });
    if (isText(hello?.protocolVersion)) client.headers["mcp-protocol-version"] = hello.protocolVersion;
    await client.request("notifications/initialized");
    return client;
  }

  scrub(text) {
    return oneLine(String(text).split(this.token).join("[token]"));
  }

  async request(method, params) {
    const id = method.startsWith("notifications/") ? undefined : this.next++;
    const abort = AbortSignal.timeout(REQUEST_TIMEOUT_MS);
    let response;
    let message;
    try {
      response = await fetch(this.endpoint, {
        method: "POST",
        redirect: "error",
        signal: abort,
        headers: {
          authorization: `Bearer ${this.token}`,
          "content-type": "application/json",
          accept: "application/json, text/event-stream",
          ...this.headers,
        },
        body: JSON.stringify({ jsonrpc: "2.0", ...(id === undefined ? {} : { id }), method, ...(params ? { params } : {}) }),
      });
      if (!response.ok) {
        await response.body?.cancel();
      } else if (id === undefined) {
        await response.body?.cancel();
        return undefined;
      } else {
        message = await readMessage(response, id);
      }
    } catch (error) {
      throw new AccessFault(`Orbit did not answer ${method}: ${this.scrub(error.cause?.code ?? error.message)}`);
    }
    if (!response.ok) throw new AccessFault(`Orbit answered ${method} with HTTP ${response.status}`);
    const session = response.headers.get("mcp-session-id");
    if (session) this.headers["mcp-session-id"] = session;
    if (!isObject(message)) throw new AccessFault(`Orbit sent no readable answer to ${method}`);
    if (message.error) throw new Fault(`Orbit refused ${params?.name ?? method}: ${this.scrub(message.error.message ?? "no reason given")}`);
    return message.result;
  }

  async call(name, args) {
    if (!this.tools.includes(name)) throw new Fault(`${name} is not allowed with this token`);
    const result = await this.request("tools/call", { name, arguments: args });
    const text = result?.content?.find?.((part) => part.type === "text")?.text;
    if (result?.isError) throw new Fault(`Orbit refused ${name}: ${this.scrub(text ?? "no reason given")}`);
    let value = result?.structuredContent;
    if (value === undefined || value === null) {
      try {
        value = JSON.parse(text);
      } catch {
        value = undefined;
      }
    }
    if (!isObject(value)) throw new Fault(`Orbit sent an unreadable ${name} result`);
    return value;
  }

  async list(name, args) {
    const items = [];
    let cursor;
    for (let page = 0; page < 50; page += 1) {
      const result = await this.call(name, { ...args, limit: 100, ...(cursor ? { cursor } : {}) });
      if (!Array.isArray(result.items)) throw new Fault(`Orbit sent an unreadable ${name} result`);
      items.push(...result.items);
      cursor = result.next_cursor;
      if (!cursor) return items;
    }
    throw new Fault(`Orbit never finished listing ${name}`);
  }

  async comments(task) {
    const comments = await this.list("list_comments", { task_id: task });
    for (const comment of comments) {
      // A missing author_service_account must stop the read rather than pass as
      // null: guessing here is how a machine's comment would become an answer.
      const known =
        isObject(comment) &&
        /^[A-Za-z0-9-]{1,64}$/.test(comment.id ?? "") &&
        typeof comment.body === "string" &&
        "author_id" in comment &&
        "author_service_account" in comment;
      if (!known) throw new Fault("Orbit sent a comment without the author fields this intake needs");
    }
    // Oldest first, whatever order Orbit lists them in: the order decides how
    // several comments read as one answer and what counts as after it.
    const at = (comment) => Date.parse(comment.created_at) || 0;
    return comments.sort((a, b) => at(a) - at(b));
  }

  async moveTask(task, statusName) {
    const current = await this.call("get_task", { task_id: task });
    const statuses = await this.list("list_task_statuses", { project_id: current.project_id });
    const target = statuses.find((status) => status.name === statusName);
    if (!target) throw new Fault(`the project of ${task} has no status named ${statusName}`);
    if (current.status_id === target.id) return;
    await this.call("update_task", { task_id: task, expected_version: current.version, status_id: target.id });
  }
}

// A streamable-HTTP server answers with plain JSON or with an event stream, and
// may keep that stream open after the answer.
async function readMessage(response, id) {
  if (!(response.headers.get("content-type") ?? "").includes("text/event-stream")) return response.json();
  const decoder = new TextDecoder();
  let buffer = "";
  for await (const chunk of response.body) {
    buffer += decoder.decode(chunk, { stream: true });
    const events = buffer.split(/\r?\n\r?\n/);
    buffer = events.pop();
    for (const event of events) {
      const data = event
        .split(/\r?\n/)
        .filter((line) => line.startsWith("data:"))
        .map((line) => line.slice(5).replace(/^ /, ""))
        .join("\n");
      if (!data) continue;
      const message = JSON.parse(data);
      if (message.id === id) return message;
    }
  }
  return undefined;
}

// --- decision answers --------------------------------------------------------

const localDay = () => {
  const today = new Date();
  const two = (number) => String(number).padStart(2, "0");
  return `${today.getFullYear()}-${two(today.getMonth() + 1)}-${two(today.getDate())}`;
};

// `later YYYY-MM-DD` is the one deferral with a single meaning. Returns the
// date, or null for anything else.
function deferralDate(text) {
  const day = /^later\s+(?:until\s+)?(\d{4}-\d{2}-\d{2})\.?$/i.exec(text.trim())?.[1];
  if (!day) return null;
  const parsed = new Date(`${day}T00:00:00Z`);
  const real = !Number.isNaN(parsed.getTime()) && parsed.toISOString().startsWith(day);
  return real && day > localDay() ? day : null;
}

const machineSigned = (body) => /(^|\n)[ \t]*Written by [^\n]+\s*$/i.test(body);

function readAnswers(store, workspace, decision, comments) {
  const { data } = store;
  const taskKey = `${workspace.name}/${decision.task}`;
  const where = { workspace: workspace.name, task: decision.task, fleet_task: decision.fleet_task };
  const fresh = comments.filter(
    (comment) =>
      comment.author_service_account === null && comment.author_id === workspace.captain_user_id && !Object.hasOwn(data.comments, comment.id),
  );
  if (fresh.length === 0) return;
  const handOver = (list, detail) => {
    for (const comment of list) data.comments[comment.id] = "handed-over";
    store.event("needs-handling", { ...where, detail, words: list.map((comment) => comment.body).join("\n\n") });
  };
  const signed = fresh.filter((comment) => machineSigned(comment.body));
  if (signed.length > 0) handOver(signed, "posted with the captain's own key but signed by an agent, so not recorded as an answer");
  const words = fresh.filter((comment) => !machineSigned(comment.body));
  if (words.length === 0) return;
  if (data.answered[taskKey]) {
    handOver(words, "the captain commented again after this decision was recorded");
    return;
  }
  if (words.some((comment) => comment.body.trim().toLowerCase() === "reconcile")) {
    handOver(words, "asks for a re-check of the facts, which is not an answer");
    return;
  }
  if (words.some((comment) => comment.body.includes("?"))) {
    handOver(words, "contains a question, so not recorded as an answer");
    return;
  }
  const until = words.length === 1 ? deferralDate(words[0].body) : null;
  if (!until && words.some((comment) => /^\s*later\b/i.test(comment.body))) {
    handOver(words, "asks for later without one clear future date");
    return;
  }
  const key = words[0].id;
  const text = words.map((comment) => comment.body).join("\n\n");
  // The words file is written first: an item in the record always has one.
  try {
    writeFileSync(store.wordsFile(key), text, { mode: 0o600 });
  } catch (error) {
    throw new StateFault(`cannot write ${store.wordsFile(key)}: ${oneLine(error.message)}`);
  }
  for (const comment of words) data.comments[comment.id] = key;
  data.items[key] = {
    ...where,
    action: until ? "defer" : decision.on_answer,
    until,
    last_comment: words.at(-1).id,
    stage: "intake",
  };
}

async function collect(store, config) {
  const { data } = store;
  const live = new Set(config.workspaces.flatMap(({ name, decisions }) => decisions.map(({ task }) => `task:${name}/${task}`)));
  for (const scope of Object.keys(data.failures)) {
    if (scope.startsWith("task:") && !live.has(scope)) store.recovered(scope);
  }
  for (const workspace of config.workspaces) {
    if (workspace.decisions.length === 0) continue;
    const scope = `workspace:${workspace.name}`;
    try {
      const orbit = await Orbit.connect(config.endpoint, workspace.token_command, `${workspace.name} tasks`, TASK_TOOLS);
      for (const decision of workspace.decisions) {
        const taskScope = `task:${workspace.name}/${decision.task}`;
        // One answer at a time per task: a newer comment waits in Orbit until
        // the one in hand is settled.
        if (Object.values(data.items).some((item) => item.workspace === workspace.name && item.task === decision.task)) continue;
        try {
          readAnswers(store, workspace, decision, await orbit.comments(decision.task));
          store.recovered(taskScope);
        } catch (error) {
          if (!(error instanceof Fault) || error instanceof AccessFault) throw error;
          store.failed(taskScope, error.message);
        }
        store.save();
      }
      store.recovered(scope);
    } catch (error) {
      if (!(error instanceof Fault)) throw error;
      store.failed(scope, error.message);
    }
    store.save();
  }
}

function printIntakeWork(store) {
  for (const [key, item] of Object.entries(store.data.items)) {
    if (item.stage !== "intake") continue;
    const verb = item.action === "done" ? "answer" : item.action;
    process.stdout.write(`${[key, verb, item.fleet_task, item.until ?? "-"].join("\t")}\n`);
  }
}

function wordsOf(store, key) {
  try {
    return readFileSync(store.wordsFile(key), "utf8");
  } catch {
    return "";
  }
}

function forgetItem(store, key) {
  delete store.data.items[key];
  store.save();
  discard(store.wordsFile(key));
}

function intakeResult(store, key, status, detail) {
  const item = store.data.items[key];
  if (!item || item.stage !== "intake") return;
  const { workspace, task, fleet_task } = item;
  const where = { workspace, task, fleet_task };
  const scope = `intake:${key}`;
  if (status === 0) {
    item.stage = "settle";
    if (item.action === "defer") {
      store.event("answer-deferred", { ...where, until: item.until, words: wordsOf(store, key) });
    } else {
      store.data.answered[`${workspace}/${task}`] = true;
      store.event("answer-recorded", { ...where, mode: item.action, words: wordsOf(store, key) });
    }
    store.recovered(scope);
    store.save();
  } else if (status === 1 || status === 2) {
    store.event("needs-handling", { ...where, detail: `the answer was refused: ${detail}`, words: wordsOf(store, key) });
    store.recovered(scope);
    forgetItem(store, key);
  } else {
    store.failed(scope, `recording the answer on ${fleet_task} did not finish (exit ${status}): ${detail}`);
    store.save();
  }
}

function replyText(item) {
  const text = {
    done: "Answer recorded. This decision is closed.",
    release: "Answer recorded. The work that was waiting for it can go on.",
    defer: `Parked until ${item.until}. Comment here at any time to answer sooner.`,
  }[item.action];
  return `${text}\n\n${SIGNATURE}`;
}

const squash = (text) => text.replace(/\s+/g, " ").trim();

async function settleItem(store, orbit, item) {
  const reply = replyText(item);
  if (!item.replied) {
    let posted = false;
    if (item.replying) {
      // An earlier attempt may have posted before it was cut off.
      const comments = await orbit.comments(item.task);
      const after = comments.slice(comments.findIndex((comment) => comment.id === item.last_comment) + 1);
      posted = after.some((comment) => comment.author_service_account !== null && squash(comment.body) === squash(reply));
    }
    if (!posted) {
      item.replying = true;
      store.save();
      await orbit.call("create_comment", { task_id: item.task, body: reply });
    }
    item.replied = true;
    store.save();
  }
  // A parked decision stays where the captain looks for open ones.
  if (item.action !== "defer") await orbit.moveTask(item.task, TARGET_STATUS[item.action]);
}

async function settle(store, config) {
  const clients = new Map();
  for (const [key, item] of Object.entries(store.data.items)) {
    if (item.stage !== "settle") continue;
    const scope = `settle:${item.workspace}/${item.task}`;
    const workspace = config.workspaces.find(({ name }) => name === item.workspace);
    try {
      if (!workspace?.token_command) throw new Fault(`workspace ${item.workspace} is no longer configured`);
      if (!clients.has(workspace.name)) {
        clients.set(workspace.name, await Orbit.connect(config.endpoint, workspace.token_command, `${workspace.name} tasks`, TASK_TOOLS));
      }
      await settleItem(store, clients.get(workspace.name), item);
      store.recovered(scope);
      forgetItem(store, key);
    } catch (error) {
      if (!(error instanceof Fault)) throw error;
      store.failed(scope, `the answer is recorded, but ${item.task} could not be replied to and moved: ${error.message}`);
      store.save();
    }
  }
}

// --- bearings pages ----------------------------------------------------------

const markdownText = (text) => oneLine(text, 160).replace(/[\\`*_[\]<>|#]/g, "\\$&");

// Every row is attributed to a project before it is shown, and a row of a
// project this page does not list is only counted. So the page cannot leak a
// project nobody put on it, including one added later.
function renderPage(model, workspace) {
  const page = workspace.bearings;
  const bareId = (row) => (row.owner !== "(main)" && row.id.startsWith(`${row.owner}/`) ? row.id.slice(row.owner.length + 1) : row.id);
  const ownerOf = (row) => row.owner ?? (row.id.includes("/") ? row.id.slice(0, row.id.indexOf("/")) : "(main)");
  const facts = new Map(model.projects.map((row) => [`${row.owner}\n${row.id}`, row]));
  const joined = (list) =>
    (list ?? [])
      // The snapshot's own notices, such as (return-catchup), are not work.
      .filter((row) => !row.id.startsWith("("))
      .map((raw) => {
        const row = { ...raw, owner: ownerOf(raw) };
        const id = bareId(row);
        return { row, id, fact: facts.get(`${row.owner}\n${id}`) };
      });
  // A mapping names a task of this home, never a secondmate's.
  const decisionTask = ({ row, id }) =>
    row.owner === "(main)" ? workspace.decisions.find((decision) => decision.fleet_task === id)?.task : undefined;
  // Growing old does not answer a question the captain can still answer here.
  const agedDecision = (item) => item.fact?.hold_bucket === "aged" && decisionTask(item) !== undefined;
  const gates = joined(model.gates);
  let elsewhere = 0;
  const rows = (items, render) => {
    const lines = [];
    for (const item of items) {
      const { row, id, fact } = item;
      const project = (row.repo ?? fact?.repo)?.split(/[\\/]/).filter(Boolean).at(-1);
      const policy = project && Object.hasOwn(page.projects, project) ? page.projects[project] : undefined;
      if (!policy) {
        elsewhere += 1;
        continue;
      }
      const labelKey = row.owner === "(main)" ? id : `${row.owner}/${id}`;
      const label = Object.hasOwn(page.labels, labelKey) ? page.labels[labelKey] : undefined;
      const shown = fact?.title ?? row.name ?? row.title ?? row.what;
      // The snapshot names a task without a title by its id.
      const titled = isText(shown) && shown !== id && shown !== `${row.owner}/${id}`;
      const title = label ?? (policy === "show" && titled ? shown : "(title withheld)");
      lines.push(`- **${markdownText(project)}** - ${markdownText(title)}${render(item, policy)}`);
    }
    return lines.length > 0 ? lines : ["Nothing right now."];
  };
  const section = (title, lines) => [`## ${title}`, "", ...lines, ""];
  const body = [
    ...section(
      "Waiting for a decision",
      rows([...joined(model.decisions_open), ...gates.filter(agedDecision)], (item) =>
        decisionTask(item) ? ` - answer by commenting on ${decisionTask(item)}` : "",
      ),
    ),
    ...section("In progress", rows(joined(model.in_flight), ({ row }) => (isText(row.state) ? ` - ${markdownText(row.state)}` : ""))),
    ...section("Up next", rows(gates.filter((item) => !agedDecision(item)), () => "")),
    ...section(
      "Recently finished",
      rows(joined(model.landed), ({ row }, policy) =>
        policy === "show" && /^https:\/\/[^\s()<>]+$/.test(row.artifact ?? "") ? ` - ${row.artifact}` : "",
      ),
    ),
  ];
  if (elsewhere > 0) body.push(`${elsewhere} more ${elsewhere === 1 ? "item belongs" : "items belong"} to projects this page does not list.`, "");
  return body.join("\n");
}

async function pages(store, config, snapshotFile) {
  let model;
  try {
    model = JSON.parse(readFileSync(snapshotFile, "utf8"));
    if (model.schema !== "fm-bearings.v1" || !Array.isArray(model.projects)) throw new Error("unexpected snapshot shape");
    store.recovered("snapshot");
  } catch (error) {
    store.failed("snapshot", `the fleet snapshot could not be read: ${oneLine(error.message)}`);
    store.save();
    return;
  }
  for (const workspace of config.workspaces) {
    if (!workspace.bearings) continue;
    const scope = `page:${workspace.name}`;
    try {
      const body = renderPage(model, workspace);
      const hash = createHash("sha256").update(`${workspace.bearings.page_id}\n${body}`).digest("hex");
      const last = store.data.pages[workspace.name];
      if (last?.hash === hash && now() - last.written_at < PAGE_REFRESH_SECONDS) {
        store.recovered(scope);
        continue;
      }
      const stamp = `${new Date().toISOString().slice(0, 16).replace("T", " ")} UTC`;
      const intro = `State of the fleet at ${stamp}. Firstmate rewrites this page; changes made here are lost.`;
      const docs = await Orbit.connect(config.endpoint, workspace.bearings.token_command, `${workspace.name} docs`, DOC_TOOLS);
      const current = await docs.call("get_doc", { page_id: workspace.bearings.page_id });
      await docs.call("update_doc", {
        page_id: workspace.bearings.page_id,
        expected_version: current.version,
        markdown: `${intro}\n\n${body}\n${SIGNATURE}\n`,
      });
      store.data.pages[workspace.name] = { hash, written_at: now() };
      store.recovered(scope);
    } catch (error) {
      if (!(error instanceof Fault)) throw error;
      store.failed(scope, `the Fleet Bearings page was not updated: ${error.message}`);
    }
    store.save();
  }
  store.save();
}

// --- notifications -----------------------------------------------------------

function report(store) {
  const events = store.data.events.slice(0, 50);
  if (events.length === 0) return;
  const recorded = events.filter((event) => event.kind === "answer-recorded" || event.kind === "answer-deferred").length;
  const rest = events.length - recorded;
  process.stdout.write(
    [
      "orbit: orbit",
      `status: ${rest === 0 ? "answers" : "attention"}`,
      `detail: ${recorded} captain answer(s) recorded, ${rest} item(s) need firstmate`,
      "output:",
      ...events.map((event) => JSON.stringify(event)),
      "",
    ].join("\n"),
  );
}

function confirm(store, file) {
  const lines = readFileSync(file, "utf8").split(/\r?\n/);
  const captured = new Set();
  for (const line of lines.slice(lines.indexOf("output:") + 1)) {
    try {
      captured.add(JSON.parse(line).id);
    } catch {
      // A line cut off by the capture bound was not delivered; keep its event.
    }
  }
  store.data.events = store.data.events.filter((event) => !captured.has(event.id));
  store.save();
}

// --- read-only live check ----------------------------------------------------

async function check(config) {
  let failures = 0;
  const step = async (what, run) => {
    try {
      process.stdout.write(`ok   ${what}: ${await run()}\n`);
    } catch (error) {
      if (!(error instanceof Fault)) throw error;
      failures += 1;
      process.stdout.write(`FAIL ${what}: ${error.message}\n`);
    }
  };
  for (const workspace of config.workspaces) {
    if (workspace.decisions.length > 0) {
      let orbit;
      await step(`${workspace.name} tasks`, async () => {
        orbit = await Orbit.connect(config.endpoint, workspace.token_command, `${workspace.name} tasks`, TASK_TOOLS);
        return "connected";
      });
      for (const decision of orbit ? workspace.decisions : []) {
        await step(`${workspace.name} ${decision.task}`, async () => {
          const task = await orbit.call("get_task", { task_id: decision.task });
          const comments = await orbit.comments(decision.task);
          const statuses = await orbit.list("list_task_statuses", { project_id: task.project_id });
          const target = TARGET_STATUS[decision.on_answer];
          if (!statuses.some((status) => status.name === target)) throw new Fault(`its project has no status named ${target}`);
          const wrong = [];
          const status = statuses.find(({ id }) => id === task.status_id)?.name;
          if (isText(status) && status !== OPEN_STATUS) wrong.push(`its status is ${oneLine(status)}, not ${OPEN_STATUS}`);
          if (Array.isArray(task.label_ids)) {
            const labels = await orbit.list("list_labels", { project_id: task.project_id });
            if (!labels.some(({ id, name }) => name === DECISION_LABEL && task.label_ids.includes(id))) {
              wrong.push(`it does not have the label ${DECISION_LABEL}`);
            }
          }
          if (Array.isArray(task.assignee_ids) && !task.assignee_ids.includes(workspace.captain_user_id)) {
            wrong.push("it is not assigned to the captain");
          }
          if (wrong.length > 0) throw new Fault(wrong.join("; "));
          const mine = comments.filter((comment) => comment.author_service_account === null && comment.author_id === workspace.captain_user_id);
          return `${comments.length} comment(s), ${mine.length} by the captain, moves to ${target}`;
        });
      }
    }
    if (workspace.bearings) {
      await step(`${workspace.name} bearings page`, async () => {
        const docs = await Orbit.connect(config.endpoint, workspace.bearings.token_command, `${workspace.name} docs`, DOC_TOOLS);
        const page = await docs.call("get_doc", { page_id: workspace.bearings.page_id });
        if (!Number.isInteger(page.version)) throw new Fault("the page has no version to update against");
        return "readable";
      });
    }
  }
  return failures === 0;
}

// --- entry -------------------------------------------------------------------

function parseOptions(argv) {
  const options = {};
  for (let index = 0; index < argv.length; index += 2) {
    const name = /^--([a-z-]+)$/.exec(argv[index])?.[1];
    if (!name || argv[index + 1] === undefined) usage();
    options[name] = argv[index + 1];
  }
  return options;
}

function usage() {
  process.stderr.write("usage: fm-orbit.mjs <command> --config <orbit.json> --state <directory> [options]; the file header lists the commands\n");
  process.exit(2);
}

async function main() {
  const [command, ...rest] = process.argv.slice(2);
  const options = parseOptions(rest);
  const want = (...names) => names.forEach((name) => options[name] === undefined && usage());
  want("config", "state");
  if (command === "validate") {
    loadConfig(options.config);
    return;
  }
  if (command === "check") {
    if (!(await check(loadConfig(options.config)))) process.exitCode = 1;
    return;
  }
  const store = new Store(options.state);
  // A configuration fault stops the Orbit work, not the notifications about it.
  const withConfig = async (run) => {
    let config;
    try {
      config = loadConfig(options.config);
    } catch (error) {
      if (!(error instanceof Fault)) throw error;
      if (command === "collect") {
        store.failed("config", error.message);
        store.save();
      }
      return;
    }
    if (command === "collect") store.recovered("config");
    await run(config);
  };
  switch (command) {
    case "collect":
      await withConfig((config) => collect(store, config));
      printIntakeWork(store);
      break;
    case "intake-result":
      want("key", "status", "detail-file");
      if (!/^\d+$/.test(options.status)) usage();
      intakeResult(store, options.key, Number(options.status), oneLine(readFileSync(options["detail-file"], "utf8")) || "no reason given");
      break;
    case "settle":
      await withConfig(async (config) => {
        await settle(store, config);
        if (config.workspaces.some((workspace) => workspace.bearings)) process.stdout.write("pages\n");
      });
      break;
    case "pages":
      want("snapshot");
      await withConfig((config) => pages(store, config, options.snapshot));
      break;
    case "snapshot-failed":
      want("status");
      store.failed("snapshot", `the fleet snapshot for the Fleet Bearings page failed (exit ${oneLine(options.status)})`);
      store.save();
      break;
    case "report":
      report(store);
      break;
    case "confirm":
      want("result");
      confirm(store, options.result);
      break;
    default:
      usage();
  }
}

try {
  await main();
} catch (error) {
  if (!(error instanceof Fault) && !(error instanceof StateFault)) throw error;
  process.stderr.write(`fm-orbit: ${error.message}\n`);
  process.exitCode = error instanceof StateFault ? 3 : 1;
}
