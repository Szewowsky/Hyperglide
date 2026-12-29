import CryptoKit
import WebKit
import XCTest

/// `Fixtures/save-moment-form.html` in a web view without a window. The page comes from memory, its requests end in this
/// object, its clock only moves when a test moves it, and its file sheet is answered here, so no real sheet opens.
/// No clicks, no accessibility, no screen, no network.
@MainActor
final class SaveMomentForm: NSObject {
    struct Options {
        var variant = "existing"
        var language = "pl"
        var panel = "open"
        var film = "FILM_A"
        var panelFilm: String?
        var channel: String?
        var duplicate = false
        var preview = true
        var prefilled = false
        var views = false
        var brief = false
    }

    enum Phase { case loaded, change, leave, save }

    struct Request {
        let path: String
        let body: Data
        let phase: Phase
        /// The page's clock, in milliseconds.
        let time: Int
        let accepted: Bool
    }

    struct Read: Decodable {
        let time: Int
        let phase: String
        let failed: Bool
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static let scheme = "hgprobe"
    private(set) var requests: [Request] = []
    /// The addresses of the pages that asked for a file.
    private(set) var sheetRequests: [URL?] = []
    /// The answer to the next file sheet. Nil cancels it.
    var file: URL?
    /// The next sheets stay open until `answerSheet`, as a real one waits for the user.
    var holdsSheets = false
    /// The sheet that waits: its number, and the page that asked.
    private(set) var openSheet: (number: Int, page: URL?)?
    private var sheetAnswer: (([URL]?) -> Void)?
    var refusesSaves = false
    private(set) var time = 0
    private var phase = Phase.loaded
    private var loading: CheckedContinuation<Void, Error>?
    private var webView: WKWebView!

    override init() {
        super.init()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(self, forURLScheme: Self.scheme)
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 700, height: 900), configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    // WebKit retains its scheme handler, which is this form.
    func close() {
        // WebKit insists on an answer.
        answerSheet(nil)
        webView = nil
    }

    /// Nil cancels the open sheet.
    func answerSheet(_ file: URL?) {
        let answer = sheetAnswer
        (sheetAnswer, openSheet) = (nil, nil)
        answer?(file.map { [$0] })
    }

    /// The same, and the page has taken it.
    func answerAndSettle(_ file: URL) async throws {
        answerSheet(file)
        try await wait("the picked file") { try await self.run("return String(document.getElementById('file').files.length)") == "1" }
        try await settle()
    }

    func open(_ options: Options) async throws {
        var address = URLComponents()
        address.scheme = Self.scheme
        address.host = "form"
        address.path = "/video/\(options.film)/edit"
        address.queryItems = [URLQueryItem(name: "variant", value: options.variant), URLQueryItem(name: "lang", value: options.language),
                              URLQueryItem(name: "panel", value: options.panel)]
        if let film = options.panelFilm { address.queryItems?.append(URLQueryItem(name: "panelFilm", value: film)) }
        if let channel = options.channel { address.queryItems?.append(URLQueryItem(name: "channel", value: channel)) }
        if options.duplicate { address.queryItems?.append(URLQueryItem(name: "duplicate", value: "1")) }
        if !options.preview { address.queryItems?.append(URLQueryItem(name: "preview", value: "off")) }
        if options.prefilled { address.queryItems?.append(URLQueryItem(name: "prefilled", value: "1")) }
        if options.views { address.queryItems?.append(URLQueryItem(name: "views", value: "1")) }
        if options.brief { address.queryItems?.append(URLQueryItem(name: "brief", value: "1")) }
        let url = try XCTUnwrap(address.url)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            loading = continuation
            webView.load(URLRequest(url: url))
            // Only a guard against a web process that never answers. No result depends on it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.finishLoading(.failure(Failure(description: "the form did not load in 60 s")))
            }
        }
    }

    // MARK: Steps

    func view() async throws -> ProbeView {
        try JSONDecoder().decode(ProbeView.self, from: Data(try await run("return JSON.stringify(hgProbe.look())").utf8))
    }

    struct Observation: Decodable {
        let view: ProbeView
        /// What the text fields hold, in the order they stand in the look.
        let texts: [String]
        /// What came after the last call and is gone again. Every change of the page is noted, however short.
        let passed: [ProbeElement]
    }

    func observe() async throws -> Observation {
        try JSONDecoder().decode(Observation.self, from: Data(try await run("return JSON.stringify(hgProbe.observe())").utf8))
    }

    /// The same without forgetting what came and went.
    func texts() async throws -> [String] {
        try JSONDecoder().decode([String].self, from: Data(try await run("return JSON.stringify(hgProbe.texts())").utf8))
    }

    func removeTag(at index: Int) async throws {
        try await step(.change, """
            document.getElementById('tagList').children[value].dispatchEvent(new KeyboardEvent('keydown', { key: 'Delete', bubbles: true }));
            """, ["value": index])
    }

    func enterTitle(_ title: String) async throws {
        try await step(.change, """
            const field = document.getElementById('title');
            field.value = value;
            field.dispatchEvent(new Event('input', { bubbles: true }));
            """, ["value": title])
    }

    func enterTag(_ tag: String) async throws {
        try await step(.change, """
            const field = document.getElementById('tags');
            field.value = value;
            field.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true, cancelable: true }));
            """, ["value": tag])
    }

    /// Presses the thumbnail button. `file` answers the sheet the page asks for.
    func pickThumbnail() async throws {
        let asked = sheetRequests.count
        let chooses = file != nil
        try await step(.change, "document.getElementById('pick').click();")
        // The sheet and the page's `change` event travel between processes, so wait for them, not for a time.
        try await wait("the file sheet") { self.sheetRequests.count > asked }
        if chooses {
            try await wait("the picked file") { try await self.run("return String(document.getElementById('file').files.length)") == "1" }
        }
        try await settle()
    }

    /// Presses the one control with this section, role and name. False when there is none, or more than one.
    func press(section: String, role: String, type: String, name: String) async throws -> Bool {
        let answer = try await run("const ok = hgProbe.press(section, role, type, name); await hgProbe.settle(); return String(ok)",
                                   ["section": section, "role": role, "type": type, "name": name])
        return answer == "true"
    }

    func leave(_ field: ProbeField) async throws {
        guard field != .thumbnail else { return try await step(.leave, "") }
        try await step(.leave, "document.getElementById(value).dispatchEvent(new Event('blur'));", ["value": field.rawValue])
    }

    /// The page's own Save, standing in for the user's click. False when the form has none.
    func saveByHand() async throws -> Bool {
        let hasButton = try await run("return String(!!document.getElementById('save'))") == "true"
        try await step(.save, "document.getElementById('save')?.click();")
        return hasButton
    }

    func advance(seconds: Int) async throws {
        _ = try await run("await hgProbe.advance(value); return ''", ["value": seconds * 1000])
        time += seconds * 1000
    }

    /// Every time the page read the bytes of a file.
    func reads() async throws -> [Read] {
        try JSONDecoder().decode([Read].self, from: Data(try await run("return JSON.stringify(hgProbe.reads)").utf8))
    }

    /// The moment of a request or a read, from the phase it fell into.
    func moment(phase: Phase, time: Int) -> ProbeMoment {
        let start = phaseStarts[phase] ?? 0
        let seconds = Int((Double(time - start) / 1000).rounded())
        switch phase {
        case .loaded: return .notSeen
        case .change: return time == start ? .onChange : .afterChange(seconds: seconds)
        case .leave: return time == start ? .onLeave : .afterLeave(seconds: seconds)
        case .save: return .onManualSave
        }
    }

    func moment(of read: Read) -> ProbeMoment {
        moment(phase: Self.phases[read.phase] ?? .loaded, time: read.time)
    }

    func moment(of request: Request?) -> ProbeMoment {
        request.map { moment(phase: $0.phase, time: $0.time) } ?? .notSeen
    }

    // MARK: Plumbing

    private static let phases: [String: Phase] = ["change": .change, "leave": .leave, "save": .save]
    private var phaseStarts: [Phase: Int] = [:]

    private func step(_ phase: Phase, _ script: String, _ arguments: [String: Any] = [:]) async throws {
        self.phase = phase
        phaseStarts[phase] = time
        let name = Self.phases.first { $0.value == phase }?.key ?? "loaded"
        _ = try await run("hgProbe.phase = '\(name)'; \(script) await hgProbe.settle(); return ''", arguments)
    }

    private func settle() async throws {
        _ = try await run("await hgProbe.settle(); return ''")
    }

    private func wait(_ what: String, until done: () async throws -> Bool) async throws {
        for _ in 0..<3000 {
            if try await done() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw Failure(description: "no sign of \(what) in 30 s")
    }

    private func run(_ script: String, _ arguments: [String: Any] = [:]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
                continuation.resume(with: result.map { $0 as? String ?? "" })
            }
        }
    }

    private func finishLoading(_ result: Result<Void, Error>) {
        loading?.resume(with: result)
        loading = nil
    }

    /// Runs before the page: a clock that a test moves, a note of every file read, and the look from outside.
    private static let script = """
        (() => {
          let time = 0, last = 0;
          const timers = new Map(), pending = new Set();
          const track = work => { pending.add(work); work.then(() => pending.delete(work), () => pending.delete(work)); return work; };
          const tick = () => new Promise(done => { const c = new MessageChannel(); c.port1.onmessage = () => done(); c.port2.postMessage(0); });
          const probe = window.hgProbe = {
            phase: 'loaded', reads: [],
            async settle() {
              for (let quiet = 0; quiet < 3; quiet++) {
                if (pending.size) { await Promise.allSettled([...pending]); quiet = -1; }
                await tick();
              }
            },
            async advance(ms) {
              const end = time + ms;
              for (;;) {
                const next = [...timers].filter(([, timer]) => timer.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
                if (!next) break;
                timers.delete(next[0]);
                time = next[1].at;
                next[1].run();
                await probe.settle();
              }
              time = end;
            },
            press(section, role, type, name) {
              const found = probe.nodes().filter(node => probe.role(node) === role && probe.name(node) === name && probe.type(node) === type
                && probe.name(node.closest('section')) === section && !node.disabled);
              if (found.length !== 1) return false;
              found[0].click();
              return true;
            },
            look() {
              const text = node => (node.textContent || '').trim();
              const name = node => {
                if (!node) return '';
                const by = node.getAttribute('aria-labelledby');
                if (by) return text(document.getElementById(by) || document.createElement('i'));
                if (node.getAttribute('aria-label')) return node.getAttribute('aria-label');
                if (node.labels && node.labels.length) return text(node.labels[0]);
                if (node.alt) return node.alt;
                return ['BUTTON', 'H1'].includes(node.tagName) ? text(node) : '';
              };
              const roles = { BUTTON: 'button', H1: 'heading', INPUT: 'textbox', UL: 'list', IMG: 'img' };
              probe.name = name;
              probe.role = node => node.getAttribute('role') || roles[node.tagName];
              probe.type = node => node.tagName === 'INPUT' || probe.role(node) === 'tab' ? node.type : '';
              probe.nodes = () => [...document.querySelectorAll('section *')].filter(node => !node.closest('[hidden]') && probe.role(node));
              const elements = probe.nodes()
                .map(node => ({
                  section: name(node.closest('section')), role: node.getAttribute('role') || roles[node.tagName],
                  type: probe.type(node), name: name(node), enabled: !node.disabled,
                  // A text field's own value is left out: the executor checks it separately.
                  text: ['INPUT', 'BUTTON', 'IMG'].includes(node.tagName) ? '' : text(node),
                  entries: node.tagName === 'UL' ? Array.from(node.children, text) : null,
                }));
              return { scheme: location.protocol.replace(':', ''), path: location.pathname, elements };
            },
            texts: () => probe.nodes().filter(node => probe.role(node) === 'textbox').map(node => node.value),
            observe() {
              const view = probe.look(), now = new Set(view.elements.map(element => JSON.stringify(element)));
              if (!probe.seen) {
                probe.seen = new Set();
                probe.before = now;
                new MutationObserver(() => probe.look().elements.forEach(element => probe.seen.add(JSON.stringify(element))))
                  .observe(document, { subtree: true, childList: true, characterData: true, attributes: true });
              }
              const passed = [...probe.seen].filter(element => !now.has(element) && !probe.before.has(element)).map(element => JSON.parse(element));
              probe.seen.clear();
              probe.before = now;
              return { view, texts: probe.texts(), passed };
            },
          };
          window.hgClock = {
            now: () => time,
            after: (ms, run) => { timers.set(++last, { at: time + ms, run }); return last; },
            cancel: id => timers.delete(id),
          };
          const fetch = window.fetch.bind(window);
          window.fetch = (address, options = {}) =>
            track(fetch(address, { ...options, headers: { ...(options.headers || {}), 'X-Probe-Time': String(time) } }));
          const arrayBuffer = Blob.prototype.arrayBuffer;
          Blob.prototype.arrayBuffer = function () {
            const read = { time, phase: probe.phase, failed: false };
            probe.reads.push(read);
            return track(arrayBuffer.call(this).catch(error => { read.failed = true; throw error; }));
          };
        })();
        """
}

extension SaveMomentForm: WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        var status = 200
        var body = Data()
        if task.request.httpMethod == "POST" {
            let refused = refusesSaves && url.path == "/api/save"
            status = refused ? 403 : 200
            requests.append(Request(path: url.path, body: Self.body(of: task.request), phase: phase,
                                    time: Int(task.request.value(forHTTPHeaderField: "X-Probe-Time") ?? "") ?? -1, accepted: !refused))
        } else {
            body = (try? Data(contentsOf: Self.page)) ?? Data()
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store"])
        else { return task.didFailWithError(URLError(.badServerResponse)) }
        task.didReceive(response)
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    static let page = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("Fixtures/save-moment-form.html")

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        return data
    }
}

extension SaveMomentForm: WKNavigationDelegate, WKUIDelegate {
    /// The page may only be the form itself.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.scheme == Self.scheme ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishLoading(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishLoading(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(.failure(error))
    }

    /// Always answered here. Without this method WebKit would open a real file sheet.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        sheetRequests.append(frame.request.url)
        guard !holdsSheets else {
            openSheet = (sheetRequests.count, frame.request.url)
            sheetAnswer = completionHandler
            return
        }
        completionHandler(file.map { [$0] })
    }
}

extension Data {
    var probeDigest: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}
