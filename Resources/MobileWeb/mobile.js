"use strict";
const $ = id => document.getElementById(id);
const storageKey = "chop.mobile.token";
const storage = {
  get() { try { return localStorage.getItem(storageKey) || ""; } catch (_) { return ""; } },
  set(value) { try { if (value) localStorage.setItem(storageKey, value); else localStorage.removeItem(storageKey); } catch (_) { /* Private browser settings may make credentials session-only. */ } }
};
let token = storage.get();
let terminals = [], serverID = "", selected = null, connected = false, busy = false;
let streamAbort = null, connectionGeneration = 0, pendingInput = null, ended = false;
const drafts = new Map(), outputs = new Map(), groupNodes = new Map(), rowNodes = new Map();
const pairingCode = new URLSearchParams(location.hash.slice(1)).get("pair") || "";
history.replaceState(null, "", location.pathname);

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}
function pairScreen(message = "") {
  connectionGeneration++;
  streamAbort?.abort();
  connected = false;
  $("app").hidden = true;
  $("pair-screen").hidden = false;
  $("pair-error").textContent = message;
}
function forget(message) {
  token = "";
  storage.set("");
  pendingInput = null;
  pairScreen(message);
}
async function api(path, value) {
  const credential = token;
  const controller = new AbortController();
  const deadline = setTimeout(() => controller.abort(), 10000);
  try {
    const response = await fetch(path, {
      method: "POST", cache: "no-store", credentials: "omit",
      signal: controller.signal,
      headers: {"Content-Type": "application/json", ...(credential ? {Authorization: `Bearer ${credential}`} : {})},
      body: JSON.stringify(value)
    });
    const body = await response.json();
    if (!response.ok) {
      if (response.status === 401 && token === credential) forget(body.message);
      const error = new Error(body.message || "요청을 완료하지 못했어요.");
      error.confirmed = true;
      throw error;
    }
    return body;
  } finally { clearTimeout(deadline); }
}
async function pair(code) {
  $("pair-button").disabled = true;
  $("pair-error").textContent = "";
  try {
    const result = await api("/api/pair", {code: code.trim(), name: $("device-name").value});
    token = result.token;
    storage.set(token);
    $("pair-code").value = "";
    showList();
  } catch (error) {
    $("pair-error").textContent = error.confirmed ? error.message : "Mac에 연결하지 못했어요. 접속 주소와 연결 상태를 확인해주세요.";
  } finally { $("pair-button").disabled = false; }
}
$("pair-form").addEventListener("submit", event => { event.preventDefault(); pair($("pair-code").value); });
$("disconnect").addEventListener("click", async () => {
  const request = api("/api/disconnect", {});
  forget("");
  try { await request; } catch (_) { /* The browser can always forget its credential. */ }
});

function connectionState(value) {
  connected = value;
  $("connection").textContent = value ? "연결됨" : "연결 중";
  $("connection").classList.toggle("online", value);
  $("connection-error").hidden = value;
  $("connection-error").textContent = "Mac과 다시 연결하고 있어요. 연결이 이어지지 않으면 Mac의 모바일 연결 주소를 확인해주세요.";
  updateControls();
}
function updateControls() {
  const disabled = !connected || busy || ended || !selected;
  $("message").disabled = ended || !selected;
  $("send").disabled = disabled || !$("message").value.trim();
  for (const button of $("keys").querySelectorAll("button")) button.disabled = disabled;
}
function text(node, value) { if (node.textContent !== value) node.textContent = value; }
function reconcile(parent, children) {
  children.forEach((child, index) => {
    if (parent.children[index] !== child) parent.insertBefore(child, parent.children[index] || null);
  });
  while (parent.children.length > children.length) parent.lastElementChild.remove();
}
function renderList() {
  const query = $("search").value.trim().normalize("NFC").toLocaleLowerCase();
  const state = $("state-filter").value;
  const filtered = terminals.filter(item => (state === "all" || item.state === state) &&
    [item.project, item.projectDirectory, item.name, item.directory, item.title, item.detail, item.status].join(" ").normalize("NFC").toLocaleLowerCase().includes(query));
  $("terminal-count").textContent = filtered.length === terminals.length ? `${terminals.length}개` : `${filtered.length} / ${terminals.length}개`;
  const groups = new Map();
  for (const item of filtered) {
    if (!groups.has(item.projectDirectory)) groups.set(item.projectDirectory, []);
    groups.get(item.projectDirectory).push(item);
  }
  const sections = [];
  for (const [path, items] of groups) {
    let group = groupNodes.get(path);
    if (!group) {
      const node = element("section", "project"), heading = element("div", "project-heading");
      const name = element("h2"), directory = element("p", "secondary", path);
      heading.append(name, directory); node.append(heading);
      group = {node, heading, name}; groupNodes.set(path, group);
    }
    text(group.name, items[0].project || "/");
    const children = [group.heading];
    for (const item of items) {
      let row = rowNodes.get(item.id);
      if (!row) {
        const node = element("button", "terminal-row"), line = element("div", "row-heading");
        const name = element("span", "row-name"), status = element("span", "status");
        const detail = element("p", "row-detail"), directory = element("p", "row-directory");
        line.append(name, status); node.append(line, detail, directory);
        node.addEventListener("click", () => openTerminal(item.id));
        row = {node, name, status, detail, directory}; rowNodes.set(item.id, row);
      }
      text(row.name, item.name); text(row.status, item.status); row.status.dataset.state = item.state;
      text(row.detail, item.detail || item.title); row.detail.hidden = !row.detail.textContent;
      const directory = item.directory.startsWith(`${path}/`) ? item.directory.slice(path.length + 1) : item.directory;
      text(row.directory, directory); row.directory.hidden = item.directory === path;
      children.push(row.node);
    }
    reconcile(group.node, children); sections.push(group.node);
  }
  reconcile($("terminal-list"), sections);
  const ids = new Set(terminals.map(item => item.id)), paths = new Set(terminals.map(item => item.projectDirectory));
  for (const id of rowNodes.keys()) if (!ids.has(id)) rowNodes.delete(id);
  for (const path of groupNodes.keys()) if (!paths.has(path)) groupNodes.delete(path);
  $("empty").hidden = filtered.length !== 0;
  const searching = !!query || state !== "all";
  $("empty-title").textContent = searching ? "찾는 터미널이 없어요" : "열린 터미널이 없어요";
  $("empty-description").textContent = searching ? "이름이나 검색 조건을 바꿔보세요." : "Mac에서 터미널을 열면 여기에 표시돼요.";
  $("clear-search").hidden = !searching;
}
function renderInformation() {
  const item = terminals.find(item => item.id === selected);
  if (!item) return;
  $("terminal-name").textContent = item.name;
  $("terminal-status").textContent = item.status;
  $("terminal-status").dataset.state = item.state;
  const fragment = document.createDocumentFragment();
  for (const [label, value] of [["프로젝트", item.project], ["폴더", item.directory], ["상태", item.status], ["작업", item.detail || item.title]]) {
    if (value) fragment.append(element("dt", "", label), element("dd", "", value));
  }
  $("info-fields").replaceChildren(fragment);
}
function showList() {
  if (selected) drafts.set(selected, $("message").value);
  selected = null;
  ended = false;
  $("pair-screen").hidden = true;
  $("app").hidden = false;
  $("list-screen").hidden = false;
  $("terminal-screen").hidden = true;
  document.title = "Chop · 터미널";
  renderList();
  connect();
}
function openTerminal(id) {
  selected = id;
  ended = false;
  $("list-screen").hidden = true;
  $("terminal-screen").hidden = false;
  $("terminal-info").open = false;
  $("terminal-error").hidden = true;
  $("message").value = drafts.get(id) || "";
  $("output").textContent = outputs.get(id) || "";
  renderInformation();
  document.title = `${$("terminal-name").textContent} · Chop`;
  connect();
}
$("back").addEventListener("click", showList);
$("search").addEventListener("input", renderList);
$("state-filter").addEventListener("change", renderList);
$("clear-search").addEventListener("click", () => { $("search").value = ""; $("state-filter").value = "all"; renderList(); $("search").focus(); });

function receive(name, value) {
  if (name === "terminals") {
    serverID = value.serverID;
    terminals = value.terminals;
    connectionState(true);
    renderList();
    renderInformation();
  } else if (name === "output" && value.id === selected) {
    const pane = $("output-scroll");
    const follow = !outputs.has(selected) || pane.scrollHeight - pane.scrollTop - pane.clientHeight < 40;
    outputs.set(selected, value.text);
    $("output").textContent = value.text;
    if (follow) pane.scrollTop = pane.scrollHeight;
  } else if (name === "unavailable") unavailable(value.message);
  else if (name === "expired") forget(value.message);
  else if (name === "closed") {
    ended = true;
    $("terminal-error").textContent = value.message;
    $("terminal-error").hidden = false;
    updateControls();
    streamAbort?.abort();
  }
}
function unavailable(message) {
  ended = true;
  connectionState(false);
  $("connection").textContent = "확인 필요";
  $("connection-error").textContent = message;
  streamAbort?.abort();
}
async function connect() {
  streamAbort?.abort();
  const generation = ++connectionGeneration;
  const terminalID = selected;
  connectionState(false);
  let delay = 500;
  while (token && generation === connectionGeneration && !ended) {
    const controller = new AbortController();
    streamAbort = controller;
    try {
      const path = terminalID ? `/api/terminals/${terminalID}/events` : "/api/events";
      const response = await fetch(path, {headers: {Authorization: `Bearer ${token}`}, signal: controller.signal, cache: "no-store", credentials: "omit"});
      if (response.status === 401) { forget("Mac의 QR 코드로 다시 연결해주세요."); return; }
      if (response.status === 413) { unavailable((await response.json()).message); return; }
      if (response.status === 404 && terminalID) { receive("closed", {message: "터미널이 종료됐어요. 목록에서 다시 선택해주세요."}); return; }
      if (!response.ok || !response.body) throw new Error("stream");
      const reader = response.body.getReader(), decoder = new TextDecoder();
      let buffer = "";
      while (generation === connectionGeneration) {
        const chunk = await reader.read();
        if (chunk.done) break;
        buffer += decoder.decode(chunk.value, {stream: true});
        if (buffer.length > 262144) throw new Error("stream size");
        let boundary;
        while ((boundary = buffer.indexOf("\n\n")) !== -1) {
          const frame = buffer.slice(0, boundary); buffer = buffer.slice(boundary + 2);
          const name = frame.split("\n").find(line => line.startsWith("event: "))?.slice(7);
          const data = frame.split("\n").find(line => line.startsWith("data: "))?.slice(6);
          if (name && data && generation === connectionGeneration) receive(name, JSON.parse(data));
        }
      }
    } catch (_) { /* Reading reconnects; sending is always an explicit user action. */ }
    if (generation !== connectionGeneration || !token || ended) return;
    connectionState(false);
    await new Promise(resolve => setTimeout(resolve, delay));
    delay = Math.min(delay * 2, 5000);
  }
}
async function send(value) {
  if (busy || !connected || !selected || ended) return;
  if (value.text !== undefined && new TextEncoder().encode(value.text).length > 8192) {
    $("terminal-error").textContent = "내용이 너무 길어요. 나눠서 보내주세요.";
    $("terminal-error").hidden = false; return;
  }
  const content = {serverID, terminalID: selected, submit: false, ...value};
  const signature = JSON.stringify(content);
  const request = pendingInput?.signature === signature ? pendingInput.body : {requestID: requestID(), ...content};
  pendingInput = {signature, body: request};
  busy = true; updateControls();
  $("terminal-error").hidden = true;
  try {
    await api("/api/input", request);
    pendingInput = null;
    if (value.text !== undefined) {
      if (drafts.get(request.terminalID) === value.text) drafts.delete(request.terminalID);
      if (selected === request.terminalID && $("message").value === value.text) $("message").value = "";
    }
  } catch (error) {
    if (error.confirmed) pendingInput = null;
    if (selected === request.terminalID) {
      $("terminal-error").textContent = error.confirmed ? error.message : "전송 결과를 확인할 수 없어요. 터미널 출력을 확인한 뒤 다시 보내주세요.";
      $("terminal-error").hidden = false;
    }
  } finally { busy = false; updateControls(); }
}
function requestID() {
  // getRandomValues works on LAN HTTP origins, where randomUUID is unavailable.
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 15) | 64; bytes[8] = (bytes[8] & 63) | 128;
  const hex = Array.from(bytes, byte => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0,8)}-${hex.slice(8,12)}-${hex.slice(12,16)}-${hex.slice(16,20)}-${hex.slice(20)}`;
}
$("composer").addEventListener("submit", event => { event.preventDefault(); if ($("message").value.trim()) send({text: $("message").value, submit: true}); });
$("message").addEventListener("input", updateControls);
$("message").addEventListener("keydown", event => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing && event.keyCode !== 229) {
    event.preventDefault(); $("composer").requestSubmit();
  }
});
for (const button of $("keys").querySelectorAll("button")) button.addEventListener("click", () => send({key: button.dataset.key}));
function fitViewport() { document.documentElement.style.setProperty("--app-height", `${window.visualViewport?.height || window.innerHeight}px`); }
window.visualViewport?.addEventListener("resize", fitViewport);
window.addEventListener("resize", fitViewport); fitViewport();
if (pairingCode) { pairScreen(); $("pair-code").value = pairingCode; pair(pairingCode); }
else if (token) showList();
else pairScreen();
