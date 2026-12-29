// A page just large enough for the card (MCPTaskCard.swift): elements, timers and a host that only records. The test plays T3 and
// moves the clock. Runs in JavaScriptCore, without a browser.
"use strict";
var page = (() => {
  class Node {
    constructor(type, tag) { this.nodeType = type; this.tag = tag; this.childNodes = []; this.parentNode = null; this.attributes = new Map(); this.value = ""; this.scrollTop = 0; this.scrollHeight = 0; this.clientHeight = 0; this.style = {setProperty: (name, value) => { this.attributes.set("style " + name, value); }}; }
    get nodeValue() { return this.value; }
    set nodeValue(text) { this.value = String(text); }
    get textContent() { return this.nodeType === 3 ? this.value : this.childNodes.map(node => node.textContent).join(""); }
    set textContent(text) { const node = new Node(3); node.value = String(text); this.childNodes = [node]; node.parentNode = this; changes.push(String(text)); }
    appendChild(node) { node.parentNode = this; this.childNodes.push(node); return node; }
    replaceChild(node, old) { this.childNodes[this.childNodes.indexOf(old)] = node; node.parentNode = this; old.parentNode = null; }
    removeChild(node) { this.childNodes.splice(this.childNodes.indexOf(node), 1); node.parentNode = null; }
    setAttribute(name, value) { this.attributes.set(name, String(value)); }
    getAttribute(name) { return this.attributes.has(name) ? this.attributes.get(name) : null; }
    removeAttribute(name) { this.attributes.delete(name); }
    cloneNode() { const node = new Node(1, this.tag); this.attributes.forEach((value, name) => node.attributes.set(name, value)); return node; }
    contains(node) { for (let n = node; n; n = n.parentNode) if (n === this) return true; return false; }
    getBoundingClientRect() { return {width: 360, height: this.height || 380}; }
    focus() { document.activeElement = this; }
    all() { return this.childNodes.flatMap(node => [node, ...node.all()]); }
  }

  let now = 1800000000000, nextTimer = 0, listener = null;
  const timers = new Map(), sent = [], changes = [], byID = new Map();
  Date.now = () => now;
  const add = (run, delay, repeats) => { timers.set(++nextTimer, {run, due: now + delay, every: repeats ? delay : 0}); return nextTimer; };
  globalThis.setTimeout = (run, delay) => add(run, delay, false);
  globalThis.setInterval = (run, delay) => add(run, delay, true);
  globalThis.clearTimeout = globalThis.clearInterval = id => { timers.delete(id); };
  globalThis.navigator = {language: "en-US"};
  const parent = {postMessage: message => sent.push(JSON.parse(JSON.stringify(message)))};
  globalThis.window = {parent, addEventListener: (_, run) => { listener = run; }, matchMedia: () => ({matches: false})};
  const body = new Node(1, "body"), root = new Node(1, "html");
  root.appendChild(body);
  globalThis.document = {
    documentElement: root, body, activeElement: body,
    createElement: tag => new Node(1, tag),
    createTextNode: text => { const node = new Node(3); node.value = String(text); return node; },
    getElementById: id => byID.get(id) || null,
  };
  const known = id => { const node = new Node(1, id.startsWith("i-") ? "svg" : "div"); node.setAttribute("id", id); byID.set(id, node); body.appendChild(node); };

  const card = () => byID.get("card");
  const buttons = () => card().all().filter(node => node.tag === "button");
  return {
    begin: ids => ids.forEach(known),
    receive: (message, isFromElsewhere) => listener({source: isFromElsewhere ? {} : parent, data: message}),
    /// Runs one timer that is due by `until`, and says whether there was one. One at a time, so that promises run in between.
    step: until => {
      const next = [...timers].filter(([, timer]) => timer.due <= until).sort((a, b) => a[1].due - b[1].due || a[0] - b[0])[0];
      if (!next) { now = Math.max(now, until); return false; }
      const [id, timer] = next;
      now = Math.max(now, timer.due);
      if (timer.every) timer.due = now + timer.every; else timers.delete(id);
      timer.run();
      return true;
    },
    now: () => now,
    /// The phone stops the page: the time goes on, and no timer runs.
    sleep: ms => { now += ms; },
    sent,
    changes,
    text: () => card().textContent,
    /// Without what is shown twice for the wide card.
    parts: name => card().all().filter(node => node.tag === name || (node.getAttribute && (node.getAttribute("class") || "").split(" ").includes(name))).map(node => node.textContent),
    has: (name, attribute) => card().all().some(node => (node.tag === name || (node.getAttribute("class") || "").split(" ").includes(name)) && node.getAttribute(attribute) !== null),
    tags: () => [...new Set(card().all().filter(node => node.nodeType === 1).map(node => node.tag))].sort(),
    attributes: () => card().all().flatMap(node => [...node.attributes].map(([name, value]) => name + "=" + value)),
    buttons: () => buttons().map(node => node.textContent),
    isOff: label => buttons().some(node => node.textContent === label && node.getAttribute("aria-disabled") === "true"),
    click: label => { const node = buttons().find(node => node.textContent === label); if (!node) return false; node.focus(); node.onclick(); return true; },
    focused: () => document.activeElement.textContent,
    status: () => byID.get("status").textContent,
    attribute: name => root.getAttribute(name),
    middle: () => { const node = card().all().find(node => (node.getAttribute("class") || "") === "middle"); return node; },
  };
})();
