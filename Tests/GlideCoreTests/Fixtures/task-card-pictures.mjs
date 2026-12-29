// Pictures of the card in the look T3 gives it, and a check of its layout: Chrome without a window, a made-up host, no T3, no network.
//   taskpolicy -b node Tests/GlideCoreTests/Fixtures/task-card-pictures.mjs <folder> [name ...]
// A name is state-size-theme-language, as in gotowe-telefon-light-pl. Without names: all of them, which takes minutes. One page at a time.
// Ends with 1 when something sticks out, can't be scrolled to, is too small to tap, or came from an answer as more than text.
import {spawn} from "node:child_process";
import {mkdirSync, mkdtempSync, readFileSync, writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";

const [out, ...wanted] = process.argv.slice(2);
if (!out) throw Error("Which folder?");
mkdirSync(out, {recursive: true});
const source = readFileSync(process.env.CARD ?? new URL("../../../Sources/GlideCore/MCP/MCPTaskCard.swift", import.meta.url), "utf8");
const card = source.split('#"""\n')[1].split('\n"""#')[0];
const policy = `<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:">`;
// A page whose minute takes three seconds, for what the card says after a minute.
const hurry = speed => `<script>{const now=Date.now,start=now(),timeout=setTimeout;Date.now=()=>start+(now()-start)*${speed};window.setTimeout=(f,ms)=>timeout(f,ms/${speed})}</script>`;

const words = {
  pl: {app: "Notatki", steps: ["Otwieram Notatki", "Klikam „YouTube”", "Przewijam w dół", "Klikam „Plan odcinka”"], answer: "Plan odcinka ma haczyk, trzy części i listę ujęć. Brakuje:\n- zakończenia,\n- tytułu,\n- daty nagrania.",
       draft: "Szkic odpowiedzi do Marty jest gotowy. Jest w nim, że będziesz o 18.", todo: "Kliknij „Wyślij” w Mailu", ask: "Marta pyta też o adres. Podać domowy czy biurowy?", wrong: "Przycisk „Eksportuj” jest nieaktywny, bo plik jest jeszcze pobierany z iCloud."},
  en: {app: "Notes", steps: ["Opening Notes", "Clicking “YouTube”", "Scrolling down", "Clicking “Episode plan”"], answer: "The episode plan has a hook, three parts and a shot list. Missing:\n- an ending,\n- a title,\n- a recording date.",
       draft: "The draft reply to Marta is ready. It says you’ll be there at 6.", todo: "Click “Send” in Mail", ask: "Marta also asks for the address. Home or office?", wrong: "The “Export” button is off because the file is still downloading from iCloud."},
};
const cancel = "Declined by the user.", asleep = "The app's thread is not running. Send a message in the thread that created it to use the app again.";
const long = w => Array(9).fill(w.answer).join("\n\n").slice(-2000), many = w => Array.from({length: 40}, (_, n) => n === 20 ? ("Klikam „" + "Bardzo długa nazwa pozycji listy ".repeat(4)).slice(0, 119) + "…" : w.steps[n % 4] + " " + n);
const bad = "<img src=x onerror=\"parent.hacked=1\"></script><script>parent.hacked=1</script> \u202Eodwrócone\u202C " + "bezspacji".repeat(40);

const retryButton = `Boolean(document.getElementById("card").contentDocument?.querySelector(".button.main"))`;
const covered = `Boolean(document.getElementById("card").contentDocument?.querySelector(".cover"))`;
// The host draws a made-up window of this size in place of the word.
const sample = "960x600", upright = "500x900";
// What each question gets; the last one is repeated. A string is an error of T3, null is no answer.
const views = {
  "laczenie": () => [null],
  "w-trakcie": w => [{steps: w.steps}],
  "w-trakcie-start": () => [{steps: [], elapsed_s: 0}],
  "w-trakcie-40": w => [{steps: many(w)}],
  "obraz": w => [{steps: w.steps, frame: sample, frame_note: null}],
  "obraz-40": w => [{steps: many(w), frame: sample, frame_note: null}],
  "obraz-waski": w => [{steps: w.steps, frame: upright, frame_note: null}],
  "obraz-stary": Object.assign(w => [{steps: w.steps, frame: sample, frame_note: null}, {steps: w.steps, frame_note: null}], {speed: 20, done: covered}),
  "obraz-bez-odpowiedzi": Object.assign(w => [{steps: w.steps, frame: sample, frame_note: null}, {error: "app_not_running"}], {speed: 20, done: covered}),
  "obraz-czeka": w => [{steps: w.steps.slice(0, 1), frame_note: null}],
  "obraz-nie-na-wierzchu": w => [{steps: w.steps, frame: sample, frame_note: null}, {steps: w.steps, frame_note: "not_in_front"}],
  "bez-obrazu-chroniona": w => [{steps: w.steps, frame_note: "protected_app"}],
  "brak-odpowiedzi": w => [{steps: w.steps}, {error: "app_not_running"}],
  "brak-odpowiedzi-koniec": Object.assign(w => [{steps: w.steps}, {error: "app_not_running"}], {speed: 20, done: retryButton}),
  "ustawienia": () => [cancel],
  "ustawienia-w-trakcie": w => [{steps: w.steps}, cancel],
  "gotowe": w => [{state: "done", answer: w.answer, steps: w.steps, elapsed_s: 31}],
  "gotowe-przekazane": Object.assign(w => [{state: "done", answer: w.answer, steps: w.steps, elapsed_s: 31}], {click: true}),
  "gotowe-bez-odpowiedzi": w => [{state: "done", steps: w.steps, elapsed_s: 31}],
  "gotowe-dlugie": w => [{state: "done", answer: long(w), steps: many(w), elapsed_s: 599}],
  "twoja-kolej": w => [{state: "your_turn", reason: "confirmation", app: "Mail", answer: w.draft + "\n" + w.todo, your_step: w.todo, steps: w.steps, elapsed_s: 48}],
  "twoja-kolej-pytanie": w => [{state: "your_turn", reason: "question", app: "Mail", answer: w.draft + "\n" + w.ask, your_step: w.ask, steps: w.steps, elapsed_s: 48}],
  "twoja-kolej-haslo": w => [{state: "your_turn", reason: "password", app: "Mail", steps: w.steps, elapsed_s: 48}],
  "przerwane": w => [{state: "interrupted", reason: "mac_locked", changed: "unknown", steps: w.steps, elapsed_s: 9}],
  "nie-udalo-sie": w => [{state: "error", reason: "not_completed", changed: "yes", app: "Keynote", answer: w.wrong, steps: w.steps, elapsed_s: 72}],
  "pokaz-wynik": () => [asleep],
  "niedostepna": () => [{error: "task_not_found"}],
  "polaczenie": Object.assign(() => [{error: "app_not_running"}], {speed: 20, done: retryButton}),
  "obcy-tekst-w-trakcie": () => [{app: bad, steps: [bad, bad]}, {error: "x"}],
  "obcy-tekst-koniec": () => [{state: "your_turn", reason: "question", app: bad, answer: bad + "\n" + bad, your_step: bad, steps: [bad]}],
};

function host(document, {lang, theme, width, answers, app}) {
  return `<!doctype html><meta charset="utf-8"><body style="margin:0;background:${theme === "dark" ? "#111113" : "#fff"}"><iframe id="card" sandbox="allow-scripts allow-same-origin" style="display:block;border:0;width:${width}px;height:320px"></iframe><script>
const frame=document.getElementById("card"),answers=${JSON.stringify(answers).replace(/</g, "\\u003c")},id="7d5c1d9e-7a5e-4a3e-8f4f-0b0a3b1c2d3e";let n=0;window.hacked=0;
function drawn(size){const c=document.createElement("canvas"),g=c.getContext("2d");[c.width,c.height]=size.split("x").map(Number);g.fillStyle="#fff";g.fillRect(0,0,c.width,c.height);g.fillStyle="#f1f1ef";g.fillRect(0,0,c.width/3,c.height);g.fillStyle="#1a1a1a";g.font="26px -apple-system";
 for(let y=60;y<c.height;y+=44){g.fillText("Lista "+y,20,y);g.fillText("Plan odcinka: część "+y+" ma dwa punkty",c.width/3+30,y)}return{jpeg:c.toDataURL("image/jpeg",.5).split(",")[1],age_ms:300}}window.heights=[];
const post=m=>frame.contentWindow.postMessage({jsonrpc:"2.0",...m},"*");
addEventListener("message",({data:m})=>{
 if(m.method==="ui/initialize")post({id:m.id,result:{hostContext:{theme:"${theme}",locale:"${lang}"}}});
 else if(m.method==="ui/notifications/initialized"){post({method:"ui/notifications/tool-input",params:{arguments:{app:${JSON.stringify(app)}}}});post({method:"ui/notifications/tool-result",params:{structuredContent:{task_id:id,state:"running"},content:[]}})}
 else if(m.method==="ui/notifications/size-changed"){const h=Math.min(m.params.height,${width} < 560 ? 420 : 2000);heights.push(m.params.height);frame.style.height=h+"px"}
 else if(m.method==="ui/message")post({id:m.id,result:{}});
 else if(m.method==="tools/call"){const a=answers[Math.min(n++,answers.length-1)];if(a===null)return;
  if(typeof a==="string")post({id:m.id,error:{code:-32000,message:a}});
  else post({id:m.id,result:{content:[],structuredContent:a.error?a:{...{task_id:id,state:"running",reason:null,changed:null,app:${JSON.stringify(app)},lang:"${lang}",elapsed_s:14,steps:[],frame:null,frame_note:"off",answer:null,your_step:null,...a},...(a.frame&&{frame:drawn(a.frame)})}}})}
});frame.srcdoc=${JSON.stringify(document).replace(/</g, "\\u003c")};</script>`;
}

// Runs in the host: what is wrong with the card in the frame.
const look = `(() => { const wrong = [], d = document.getElementById("card").contentDocument, main = d.getElementById("card"), box = main.getBoundingClientRect(), phone = box.width < 560;
 for (const x of main.querySelectorAll("*")) { if (x.closest("svg")) continue; const b = x.getBoundingClientRect(), s = d.defaultView.getComputedStyle(x);
  if (b.width && b.right > box.right + .5) wrong.push("sticks out: " + (x.className || x.tagName));
  if (x.clientWidth > 0 && s.overflowX !== "visible" && s.textOverflow !== "ellipsis" && s.display !== "-webkit-box" && x.scrollWidth > x.clientWidth + 1) wrong.push("cut off: " + (x.className || x.tagName)); }
 if (d.documentElement.scrollWidth > d.documentElement.clientWidth) wrong.push("the page scrolls sideways");
 if (phone && box.height > 420.5) wrong.push("height " + box.height);
 if (Math.abs(heights.at(-1) - box.height) > 1) wrong.push("reported " + heights.at(-1) + ", is " + box.height);
 for (const x of main.querySelectorAll("button")) { const b = x.getBoundingClientRect(); if (!b.width) continue; if (b.height < (phone ? 44 : 36) - .1) wrong.push("small button " + b.height);
  if (!x.closest(".middle") && (b.bottom > box.bottom - 4 || b.left < box.left + 4)) wrong.push("button outside: " + x.textContent); }
 const m = main.querySelector(".middle"), top = m.scrollTop;
 if (phone && m.scrollHeight > m.clientHeight + 1) { if (m.clientHeight < 100) wrong.push("middle of " + m.clientHeight); if (m.tabIndex !== 0) wrong.push("no way to scroll by keys"); m.scrollTop = 1e6; if (m.lastElementChild.getBoundingClientRect().bottom > m.getBoundingClientRect().bottom + 1) wrong.push("the end is out of reach"); m.scrollTop = top; }
 const status = d.querySelectorAll("[role=status]"); if (status.length !== 1 || /[0-9]/.test(status[0].textContent) || !status[0].textContent) wrong.push("status: " + status[0]?.textContent);
 const image = main.querySelector(".picture > img"); if (image && image.naturalWidth < 300) wrong.push("the picture doesn't show");
 if (hacked || main.querySelector("script,a,iframe") || [...main.querySelectorAll("img")].some(x => x !== image)) wrong.push("AN ANSWER BECAME MARKUP");
 return {wrong: [...new Set(wrong)], height: Math.ceil(document.getElementById("card").getBoundingClientRect().height)}; })()`;

const chrome = spawn(process.env.CHROME ?? "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", ["--headless=new", "--remote-debugging-port=0", "--user-data-dir=" + mkdtempSync(join(tmpdir(), "karta-")),
  "--no-first-run", "--hide-scrollbars", "--disable-extensions", "--disable-background-networking",
  "--disable-background-timer-throttling", "--disable-renderer-backgrounding", "--disable-backgrounding-occluded-windows", "about:blank"], {stdio: ["ignore", "ignore", "pipe"]});
const address = await new Promise((resolve, reject) => { let text = ""; chrome.stderr.on("data", data => { text += data; const found = text.match(/ws:\/\/\S+/); if (found) resolve(found[0]); }); setTimeout(() => reject(Error("Chrome is silent")), 20000).unref(); });
const socket = new WebSocket(address);
await new Promise(resolve => { socket.onopen = resolve; });
let last = 0, code = 0, count = 0;
const waiting = new Map();
socket.onmessage = ({data}) => { const m = JSON.parse(data); waiting.get(m.id)?.(m); waiting.delete(m.id); };
const ask = (method, params = {}, sessionId) => new Promise((resolve, reject) => { waiting.set(++last, m => m.error ? reject(Error(m.error.message)) : resolve(m.result)); socket.send(JSON.stringify({id: last, method, params, sessionId})); });

async function picture(name, lang, theme, width, view) {
  const w = words[lang], page = card.replace("<!doctype html>\n", "<!doctype html>\n" + policy + (view.speed ? hurry(view.speed) : ""));
  const {targetId} = await ask("Target.createTarget", {url: "about:blank"}), {sessionId} = await ask("Target.attachToTarget", {targetId, flatten: true});
  const run = async expression => { const r = await ask("Runtime.evaluate", {expression, returnByValue: true, awaitPromise: true}, sessionId); if (r.exceptionDetails) throw Error(name + ": " + r.exceptionDetails.exception?.description); return r.result.value; };
  await ask("Emulation.setDeviceMetricsOverride", {width, height: 2100, deviceScaleFactor: 2, mobile: false}, sessionId);
  const {frameTree} = await ask("Page.getFrameTree", {}, sessionId);
  await ask("Page.setDocumentContent", {frameId: frameTree.frame.id, html: host(page, {lang, theme, width, answers: view(w), app: w.app})}, sessionId);
  const until = async (done, limit) => { for (let n = 0; n < limit / 50 && !await run(done); n++) await new Promise(resolve => setTimeout(resolve, 50)); };
  await until(view.done ?? `n >= ${view(w).length}`, 8000);
  if (view.click) { await run(`document.getElementById("card").contentDocument.querySelector("footer button").click()`); await until(`document.getElementById("card").contentDocument.querySelector("footer [aria-disabled] svg") !== null`, 2000); }
  await new Promise(resolve => setTimeout(resolve, 100));
  await until(look + ".wrong.length === 0", 500); // The last answer may still be on its way through the frame.
  const {wrong, height} = await run(look);
  if (wrong.length) { code = 1; console.log(`! ${name}: ${wrong.join(" | ")}`); }
  const {data} = await ask("Page.captureScreenshot", {format: "png", clip: {x: 0, y: 0, width, height, scale: 1}}, sessionId);
  writeFileSync(join(out, name + ".png"), Buffer.from(data, "base64"));
  await ask("Target.closeTarget", {targetId});
  count += 1;
}

try {
  for (const lang of ["pl", "en"]) for (const [width, size] of [[360, "telefon"], [728, "komputer"]]) for (const theme of ["light", "dark"]) {
    for (const [name, view] of Object.entries(views).map(([state, view]) => [`${state}-${size}-${theme}-${lang}`, view])) {
      if (!wanted.length || wanted.includes(name)) await picture(name, lang, theme, width, view);
    }
  }
  console.log(`Pictures: ${count}`);
  if (wanted.length && count !== wanted.length) throw Error("Some of these names don't exist");
} catch (error) { console.error(error); code = 1; } finally { chrome.kill(); }
process.exit(code);
