import AppKit
import SwiftUI
import WebKit

/// Draws scenes in a locked-down web view. The page itself allows no scripts and no
/// network, so generated drawings can't run code; only the controller below can.
@MainActor
final class StageController: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private var loaded = false
    private var pending: [(String, [String: Any])] = []

    private final class PassiveWebView: WKWebView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var acceptsFirstResponder: Bool { false }
    }

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        webView = PassiveWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.loadHTMLString(Self.page, baseURL: nil)
        setStill(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func show(_ scene: LessonScene, beat: Int) {
        run("stage.show(id, html, beat)", ["id": scene.id.uuidString, "html": scene.visual, "beat": beat + 1])
    }
    func setPaused(_ paused: Bool) { run("stage.setPaused(paused)", ["paused": paused]) }
    /// Shows scenes without motion.
    func setStill(_ still: Bool) { run("stage.setStill(still)", ["still": still]) }
    func clear() { run("stage.show('', '', 0)", [:]) }

    private func run(_ js: String, _ args: [String: Any]) {
        guard loaded else { pending.append((js, args)); return }
        webView.callAsyncJavaScript(js, arguments: args, in: nil, in: .defaultClient) { result in
            if case .failure(let error) = result { NSLog("Stage error: \(error)") }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        let queued = pending
        pending = []
        queued.forEach { run($0.0, $0.1) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
    }

    private static let page = """
    <!DOCTYPE html><html><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
    <style>html,body{margin:0;height:100%;overflow:hidden;background:#10141f}#host{position:fixed;inset:0}</style>
    </head><body><div id="host"></div></body></html>
    """

    private static let script = #"""
    const stage = (() => {
      const host = document.getElementById('host');
      const root = host.attachShadow({mode: 'open'});
      const css = `
        :host{--ink:#f2f4fa;--muted:#9aa5bd;--panel:#1c2436;--line:#3b4762;--blue:#69aaff;--amber:#ffc15e;
          --green:#62d6a0;--rose:#ff8096;color:var(--ink)}
        #scene{position:absolute;inset:0;animation:in .5s ease both}
        @keyframes in{from{opacity:0}}
        svg{width:100%;height:100%;display:block;font-family:-apple-system,"SF Pro Rounded",system-ui,sans-serif}
        text{fill:var(--ink)}
        [data-beat]{opacity:0!important;transition:opacity .6s ease,translate .6s ease}
        [data-beat].on{opacity:1!important}
        [data-until]{transition:opacity .6s ease}
        [data-until].gone{opacity:0!important}
        .part{opacity:0;transition:opacity .5s ease var(--d,0s),translate .6s cubic-bezier(.2,.9,.3,1.2) var(--d,0s)}
        .part:not(.trace){translate:0 22px}
        .on .part,.on.part{opacity:1;translate:0 0}
        .trace{stroke-dasharray:1;stroke-dashoffset:1;transition:stroke-dashoffset 1.1s ease var(--d,0s),opacity .2s var(--d,0s)!important}
        .on .trace,.on.trace{stroke-dashoffset:0}
        [data-grow]{transform-box:fill-box;transition:scale .9s cubic-bezier(.2,.8,.2,1) var(--d,0s),opacity .2s var(--d,0s)!important}
        [data-grow=x]{transform-origin:0 50%;scale:0 1}
        [data-grow=y]{transform-origin:50% 100%;scale:1 0}
        [data-grow].grown{scale:1 1}
        .mover{transition:translate 1.2s cubic-bezier(.5,0,.2,1)}
        [data-flow]{stroke-dasharray:14 12;animation:flow .9s linear infinite}
        @keyframes flow{to{stroke-dashoffset:-26}}
        [data-loop]{transform-box:fill-box;transform-origin:center}
        [data-loop=pulse]{animation:pulse 1.6s ease-in-out infinite}
        [data-loop=spin]{animation:spin 5s linear infinite}
        [data-loop=bob]{animation:bob 2.4s ease-in-out infinite}
        @keyframes pulse{50%{scale:1.07;filter:brightness(1.25)}}
        @keyframes spin{to{rotate:360deg}}
        @keyframes bob{50%{translate:0 -10px}}
        [data-emph].glow{filter:drop-shadow(0 0 10px var(--amber))}
        :host(.paused) *{animation-play-state:paused!important}
        :host(.setup) *{transition:none!important}
        :host(.still) *{animation:none!important;transition:none!important}`;
      const NS = 'http://www.w3.org/2000/svg';
      let current = null;

      function clean(node) {
        node.querySelectorAll('script,foreignObject,iframe,object,embed,link,meta,audio,video,image,img')
          .forEach(e => e.remove());
        node.querySelectorAll('*').forEach(e => {
          for (const a of [...e.attributes]) {
            const n = a.name.toLowerCase();
            if (n.startsWith('on') || (n.endsWith('href') && !a.value.startsWith('#'))) e.removeAttribute(a.name);
          }
        });
      }

      // Shrink any label that would run off the canvas.
      function fitText(svg) {
        const s = svg.getBoundingClientRect(), m = s.width * 0.015;
        svg.querySelectorAll('text').forEach(t => {
          const r = t.getBoundingClientRect();
          if (!r.width || (r.left >= s.left + m && r.right <= s.right - m)) return;
          const style = getComputedStyle(t), mid = (r.left + r.right) / 2;
          const room = style.textAnchor === 'middle' ? 2 * Math.min(mid - s.left - m, s.right - m - mid)
            : style.textAnchor === 'end' ? r.right - s.left - m : s.right - m - r.left;
          const ratio = room / r.width;
          if (ratio > 0.4 && ratio < 1) t.style.fontSize = parseFloat(style.fontSize) * ratio + 'px';
        });
      }

      const strokes = 'path,line,polyline,polygon,circle,ellipse,rect';
      const own = e => e.hasAttribute('data-loop') || e.hasAttribute('data-flow') || e.hasAttribute('data-grow')
        || e.querySelector(':scope > animateMotion, :scope > animateTransform');

      // Outlines trace themselves; anything else slides in.
      function enter(e, delay) {
        e.style.setProperty('--d', delay + 's');
        if (own(e)) return;
        const s = getComputedStyle(e);
        const line = e.matches(strokes) && s.stroke !== 'none' && s.strokeDasharray === 'none'
          && (s.fill === 'none' || e.matches('line')) && s.markerEnd === 'none' && s.markerStart === 'none';
        if (line) { e.setAttribute('pathLength', '1'); e.classList.add('trace'); }
        e.classList.add('part');
      }

      function wrap(e, name) {
        const g = document.createElementNS(NS, 'g');
        g.setAttribute('class', name);
        e.replaceWith(g);
        g.append(e);
        return g;
      }

      // Must run before the drawing is on the page, or the new start times are ignored.
      function startRoutes(svg) {
        // A dot waiting for its turn on a route would sit in the corner, so start it partway along instead.
        svg.querySelectorAll('animateMotion[repeatCount=indefinite]').forEach(a => {
          const wait = (a.getAttribute('begin') || '').match(/^\s*\+?([\d.]+)(m?s)?\s*$/);
          if (wait && +wait[1]) a.setAttribute('begin', '-' + wait[1] + (wait[2] || 's'));
        });
      }

      function choreograph(svg) {
        svg.querySelectorAll('[data-beat]').forEach(e => {
          const kids = e.tagName === 'g' ? [...e.children].filter(k => !k.matches('defs,style,title,desc')) : [];
          if (kids.length > 1) {
            const step = Math.min(0.16, 2 / kids.length);
            kids.forEach((k, i) => { if (!k.hasAttribute('data-beat')) enter(k, +(i * step).toFixed(2)); });
          } else enter(e, 0);
        });
        // Wrappers keep these movements separate from the element's own position and entrance.
        svg.querySelectorAll('[data-move]').forEach(e => {
          const steps = e.dataset.move.split(';').map(s => {
            const m = s.match(/^\s*(\d+)\s*:\s*(-?[\d.]+)\s*,\s*(-?[\d.]+)\s*$/);
            return m && {beat: +m[1], to: `${m[2]}px ${m[3]}px`};
          }).filter(Boolean).sort((a, b) => a.beat - b.beat);
          wrap(e, 'mover').steps = steps;
        });
      }

      function setBeat(n) {
        // One-off SMIL animations wait for the part they belong to.
        root.querySelectorAll('[begin=indefinite]').forEach(a => {
          const from = +(a.closest('[data-beat]')?.dataset.beat || 1);
          if (n >= from && !a.started) { a.started = true; a.beginElement(); }
          else if (n < from && a.started) { a.started = false; a.endElement(); }
        });
        root.querySelectorAll('.mover').forEach(e => {
          e.style.translate = e.steps.filter(s => s.beat <= n).pop()?.to || '0px 0px';
        });
        root.querySelectorAll('[data-grow]').forEach(e => {
          const from = e.closest('[data-beat]');
          e.classList.toggle('grown', !from || +from.dataset.beat <= n);
        });
        root.querySelectorAll('[data-beat]').forEach(e => e.classList.toggle('on', +e.dataset.beat <= n));
        root.querySelectorAll('[data-until]').forEach(e => e.classList.toggle('gone', +e.dataset.until < n));
        root.querySelectorAll('[data-emph]').forEach(e => e.classList.toggle('glow', +e.dataset.emph === n));
      }

      return {
        show(id, html, beat) {
          if (id !== current) {
            current = id;
            const box = document.createElement('div');
            box.id = 'scene';
            box.innerHTML = html;
            clean(box);
            startRoutes(box);
            const style = document.createElement('style');
            style.textContent = css;
            // Put everything in its starting state without animating it there.
            host.classList.add('setup');
            root.replaceChildren(style, box);
            const svg = box.querySelector('svg');
            if (svg) { svg.removeAttribute('width'); svg.removeAttribute('height'); fitText(svg); choreograph(svg); }
            box.getBoundingClientRect();
            host.classList.remove('setup');
          }
          setBeat(beat);
        },
        setStill(s) { host.classList.toggle('still', s); },
        setPaused(p) {
          host.classList.toggle('paused', p);
          root.querySelectorAll('svg').forEach(s => p ? s.pauseAnimations() : s.unpauseAnimations());
        },
      };
    })();
    """#
}

struct StageView: NSViewRepresentable {
    let controller: StageController
    func makeNSView(context: Context) -> NSView {
        let box = NSView()
        attach(to: box)
        return box
    }
    func updateNSView(_ box: NSView, context: Context) {
        if controller.webView.superview !== box { attach(to: box) }
    }
    private func attach(to box: NSView) {
        controller.webView.frame = box.bounds
        controller.webView.autoresizingMask = [.width, .height]
        box.addSubview(controller.webView)
    }
}
