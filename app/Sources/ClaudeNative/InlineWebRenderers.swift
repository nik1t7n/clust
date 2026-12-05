import AppKit
import SwiftUI
import WebKit

/// Reverse-engineered 1:1 Anthropic Imagine Design System CSS & JS Host Runtime
/// (exact tokens resolved dynamically from `DT.C.*`, extracted from Claude.app).
enum ImagineHostRuntime {
    /// Serializes a dynamic `DT.C.*NS` colour for the requested appearance into a CSS colour string.
    private static func css(_ color: NSColor, dark: Bool) -> String {
        var out = "transparent"
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            guard let s = color.usingColorSpace(.sRGB) else { return }
            let r = Int((s.redComponent * 255).rounded())
            let g = Int((s.greenComponent * 255).rounded())
            let b = Int((s.blueComponent * 255).rounded())
            if s.alphaComponent >= 0.999 {
                out = String(format: "#%02x%02x%02x", r, g, b)
            } else {
                out = String(format: "rgba(%d, %d, %d, %.3f)", r, g, b, s.alphaComponent)
            }
        }
        return out
    }
    static func wrapWidgetHTML(widgetCode: String, isDark: Bool) -> String {
        let themeAttr = isDark ? "dark" : "light"
        return """
        <!DOCTYPE html>
        <html lang="en" data-theme="\(themeAttr)" class="\(themeAttr)">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/@tabler/icons-webfont@latest/dist/tabler-icons.min.css">
        <style>
        \(designSystemCSS(isDark: isDark))
        </style>
        </head>
        <body>
        <div id="imagine-root">\(widgetCode)</div>
        <script>
        \(hostBridgeJS)
        </script>
        </body>
        </html>
        """
    }

    static func wrapMermaidHTML(source: String, isDark: Bool) -> String {
        let escaped = escapeHTML(source)
        let themeName = isDark ? "dark" : "default"
        let fg = css(DT.C.cdsTextPrimaryNS, dark: isDark)
        return """
        <!DOCTYPE html>
        <html lang="en" data-theme="\(isDark ? "dark" : "light")">
        <head>
        <meta charset="utf-8">
        <style>
        * { box-sizing: border-box; }
        html, body {
            margin: 0; padding: 0; background: transparent; color: \(fg);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
            overflow: hidden;
        }
        #wrap { padding: 14px 10px; display: flex; justify-content: center; }
        .mermaid svg { max-width: 100%; height: auto; }
        </style>
        </head>
        <body>
        <div id="wrap"><div class="mermaid">\(escaped)</div></div>
        <script src="https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js"></script>
        <script>
        \(hostBridgeJS)
        if (window.mermaid) {
            mermaid.initialize({
                startOnLoad: false,
                theme: "\(themeName)",
                securityLevel: "loose",
                fontFamily: '-apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif'
            });
            mermaid.run({ querySelector: '.mermaid' }).then(() => {
                setTimeout(window.__claudeReportHeight, 40);
                setTimeout(window.__claudeReportHeight, 200);
            }).catch(() => {
                window.__claudeReportHeight();
            });
        }
        </script>
        </body>
        </html>
        """
    }

    static func wrapMathProseHTML(markdownText: String, isDark: Bool) -> String {
        let fg = css(DT.C.cdsTextPrimaryNS, dark: isDark)
        let headFg = css(DT.C.cdsTextPrimaryNS, dark: isDark)
        let mutedFg = css(DT.C.cdsTextMutedNS, dark: isDark)
        let codeBg = css(DT.C.cdsBgNeutralNS, dark: isDark)
        let codeFg = css(DT.C.cdsTextAccentNS, dark: isDark)
        let linkFg = css(DT.C.cdsTextTintBlueNS, dark: isDark)
        let accentFg = css(DT.C.cdsClayNS, dark: isDark)
        let jsonText = (try? JSONSerialization.data(withJSONObject: [markdownText]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"

        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <link rel="stylesheet" href="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.css">
        <style>
        * { box-sizing: border-box; }
        html, body {
            margin: 0; padding: 0; background: transparent; color: \(fg);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
            font-size: 15px; line-height: 1.62; -webkit-font-smoothing: antialiased;
            overflow: hidden;
        }
        #prose { padding: 2px 2px 4px 2px; }
        #prose p { margin: 0 0 10px 0; }
        #prose p:last-child { margin-bottom: 0; }
        #prose h1, #prose h2, #prose h3 { color: \(headFg); font-weight: 600; margin: 14px 0 6px 0; line-height: 1.35; }
        #prose h1 { font-size: 20px; }
        #prose h2 { font-size: 17px; }
        #prose h3 { font-size: 15.5px; }
        #prose ul, #prose ol { margin: 6px 0 10px 0; padding-left: 22px; }
        #prose li { margin: 4px 0; }
        #prose strong { font-weight: 600; color: \(headFg); }
        #prose code {
            font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: 13px;
            background: \(codeBg); color: \(codeFg); padding: 1.5px 5px; border-radius: 5px;
        }
        #prose blockquote {
            margin: 8px 0; padding: 2px 0 2px 12px; border-left: 2.5px solid \(accentFg);
            color: \(mutedFg); font-style: italic;
        }
        #prose a { color: \(linkFg); text-decoration: none; }
        #prose a:hover { text-decoration: underline; }
        .katex { font-size: 1.08em; }
        .katex-display { margin: 10px 0; overflow-x: auto; overflow-y: hidden; }
        </style>
        </head>
        <body>
        <div id="prose"></div>
        <script src="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/katex.min.js"></script>
        <script src="https://cdn.jsdelivr.net/npm/katex@0.16.11/dist/contrib/auto-render.min.js"></script>
        <script>
        \(hostBridgeJS)
        (function() {
            const raw = (\(jsonText))[0] || "";
            function esc(s) {
                return s.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");
            }
            // Protect math expressions before markdown inline formatting
            const mathTokens = [];
            function holdMath(m) {
                const idx = mathTokens.length;
                mathTokens.push(m);
                return "@@MATH_" + idx + "@@";
            }
            let safe = raw
                .replace(/\\$\\$[\\s\\S]+?\\$\\$/g, holdMath)
                .replace(/\\\\\\[[\\s\\S]+?\\\\\\]/g, holdMath)
                .replace(/\\\\\\([\\s\\S]+?\\\\\\)/g, holdMath)
                .replace(/(^|[^\\\\$])\\$([^\\n$]+?)\\$/g, (all, pre, body) => pre + holdMath("$" + body + "$"));

            function inlineMd(s) {
                let h = esc(s);
                h = h.replace(/`([^`]+)`/g, "<code>$1</code>");
                h = h.replace(/\\*\\*([^*]+)\\*\\*/g, "<strong>$1</strong>");
                h = h.replace(/\\*([^*]+)\\*/g, "<em>$1</em>");
                h = h.replace(/\\[([^\\]]+)\\]\\((https?:\\/\\/[^)]+)\\)/g, '<a href="$2">$1</a>');
                return h;
            }

            const lines = safe.split("\\n");
            let html = "";
            let listType = null;
            function closeList() {
                if (listType) { html += "</" + listType + ">"; listType = null; }
            }
            for (const line of lines) {
                const t = line.trim();
                if (!t) { closeList(); continue; }
                const ol = t.match(/^(\\d+)\\.\\s+(.*)$/);
                const ul = t.match(/^[-*]\\s+(.*)$/);
                if (ol) {
                    if (listType !== "ol") { closeList(); html += '<ol start="' + ol[1] + '">'; listType = "ol"; }
                    html += "<li>" + inlineMd(ol[2]) + "</li>";
                } else if (ul) {
                    if (listType !== "ul") { closeList(); html += "<ul>"; listType = "ul"; }
                    html += "<li>" + inlineMd(ul[1]) + "</li>";
                } else {
                    closeList();
                    if (t.startsWith("### ")) html += "<h3>" + inlineMd(t.slice(4)) + "</h3>";
                    else if (t.startsWith("## ")) html += "<h2>" + inlineMd(t.slice(3)) + "</h2>";
                    else if (t.startsWith("# ")) html += "<h1>" + inlineMd(t.slice(2)) + "</h1>";
                    else if (t.startsWith("> ")) html += "<blockquote>" + inlineMd(t.slice(2)) + "</blockquote>";
                    else html += "<p>" + inlineMd(line) + "</p>";
                }
            }
            closeList();
            html = html.replace(/@@MATH_(\\d+)@@/g, (_, i) => esc(mathTokens[Number(i)] || ""));
            const el = document.getElementById("prose");
            el.innerHTML = html;
            if (window.renderMathInElement) {
                try {
                    renderMathInElement(el, {
                        delimiters: [
                            { left: "$$", right: "$$", display: true },
                            { left: "\\\\[", right: "\\\\]", display: true },
                            { left: "\\\\(", right: "\\\\)", display: false },
                            { left: "$", right: "$", display: false }
                        ],
                        throwOnError: false,
                        strict: false
                    });
                } catch (e) {}
            }
            window.__claudeReportHeight();
            setTimeout(window.__claudeReportHeight, 120);
            setTimeout(window.__claudeReportHeight, 400);
        })();
        </script>
        </body>
        </html>
        """
    }

    private static let hostBridgeJS = """
    (function() {
        window.sendPrompt = function(text) {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeHost) {
                window.webkit.messageHandlers.claudeHost.postMessage({ type: "sendPrompt", text: String(text || "") });
            }
        };
        window.openLink = function(url) {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeHost) {
                window.webkit.messageHandlers.claudeHost.postMessage({ type: "openLink", url: String(url || "") });
            }
        };
        document.addEventListener("click", function(e) {
            const a = e.target && e.target.closest ? e.target.closest("a[href]") : null;
            if (a && a.href && !a.href.startsWith("javascript:") && !a.getAttribute("href").startsWith("#")) {
                e.preventDefault();
                window.openLink(a.href);
            }
        }, true);
        let lastH = 0;
        window.__claudeReportHeight = function() {
            const root = document.getElementById("imagine-root") || document.getElementById("prose") || document.getElementById("wrap") || document.body;
            const h = Math.ceil(Math.max(root ? root.scrollHeight : 0, document.body.scrollHeight));
            if (h > 10 && Math.abs(h - lastH) > 1) {
                lastH = h;
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeHost) {
                    window.webkit.messageHandlers.claudeHost.postMessage({ type: "resize", height: h });
                }
            }
        };
        if (typeof ResizeObserver !== "undefined") {
            const ro = new ResizeObserver(() => window.__claudeReportHeight());
            ro.observe(document.documentElement);
            if (document.body) ro.observe(document.body);
        }
        window.addEventListener("load", () => {
            window.__claudeReportHeight();
            setTimeout(window.__claudeReportHeight, 150);
            setTimeout(window.__claudeReportHeight, 500);
        });
        setTimeout(window.__claudeReportHeight, 30);
    })();
    """

    private static func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func designSystemCSS(isDark: Bool) -> String {
        func c(_ token: NSColor) -> String { css(token, dark: isDark) }
        return """
        :root {
            --surface-0: \(c(DT.C.cdsSurface0NS));
            --surface-1: \(c(DT.C.cdsSurface1NS));
            --surface-2: \(c(DT.C.cdsSurface2NS));
            --surface-3: \(c(DT.C.cdsSurface3NS));
            --page-bg: \(c(DT.C.cdsSurface1NS));
            --bg-neutral: \(c(DT.C.cdsBgNeutralNS));
            --bg-accent: \(c(DT.C.cdsBgAccentNS));
            --bg-danger: \(c(DT.C.cdsBgDangerNS));
            --bg-success: \(c(DT.C.cdsBgSuccessNS));
            --bg-warning: \(c(DT.C.cdsBgWarningNS));
            --bg-pro: \(c(DT.C.cdsBgProNS));
            --bg-tint-red: \(c(DT.C.cdsBgTintRedNS));
            --bg-tint-red-opaque: \(c(DT.C.cdsBgTintRedOpaqueNS));
            --bg-tint-orange: \(c(DT.C.cdsBgTintOrangeNS));
            --bg-tint-orange-opaque: \(c(DT.C.cdsBgTintOrangeOpaqueNS));
            --bg-tint-yellow: \(c(DT.C.cdsBgTintYellowNS));
            --bg-tint-yellow-opaque: \(c(DT.C.cdsBgTintYellowOpaqueNS));
            --bg-tint-green: \(c(DT.C.cdsBgTintGreenNS));
            --bg-tint-green-opaque: \(c(DT.C.cdsBgTintGreenOpaqueNS));
            --bg-tint-aqua: \(c(DT.C.cdsBgTintAquaNS));
            --bg-tint-aqua-opaque: \(c(DT.C.cdsBgTintAquaOpaqueNS));
            --bg-tint-blue: \(c(DT.C.cdsBgTintBlueNS));
            --bg-tint-blue-opaque: \(c(DT.C.cdsBgTintBlueOpaqueNS));
            --bg-tint-violet: \(c(DT.C.cdsBgTintVioletNS));
            --bg-tint-violet-opaque: \(c(DT.C.cdsBgTintVioletOpaqueNS));
            --bg-tint-magenta: \(c(DT.C.cdsBgTintMagentaNS));
            --bg-tint-magenta-opaque: \(c(DT.C.cdsBgTintMagentaOpaqueNS));
            --text-primary: \(c(DT.C.cdsTextPrimaryNS));
            --text-secondary: \(c(DT.C.cdsTextSecondaryNS));
            --text-muted: \(c(DT.C.cdsTextMutedNS));
            --text-accent: \(c(DT.C.cdsTextAccentNS));
            --text-danger: \(c(DT.C.cdsTextDangerNS));
            --text-success: \(c(DT.C.cdsTextSuccessNS));
            --text-warning: \(c(DT.C.cdsTextWarningNS));
            --text-tint-red: \(c(DT.C.cdsTextTintRedNS));
            --text-tint-orange: \(c(DT.C.cdsTextTintOrangeNS));
            --text-tint-yellow: \(c(DT.C.cdsTextTintYellowNS));
            --text-tint-green: \(c(DT.C.cdsTextTintGreenNS));
            --text-tint-aqua: \(c(DT.C.cdsTextTintAquaNS));
            --text-tint-blue: \(c(DT.C.cdsTextTintBlueNS));
            --text-tint-violet: \(c(DT.C.cdsTextTintVioletNS));
            --text-tint-magenta: \(c(DT.C.cdsTextTintMagentaNS));
            --border: \(c(DT.C.cdsBorderNS));
            --border-strong: \(c(DT.C.cdsBorderStrongNS));
            --border-stronger: \(c(DT.C.cdsBorderStrongerNS));
            --border-accent: \(c(DT.C.cdsBorderAccentNS));
            --border-danger: \(c(DT.C.cdsBorderDangerNS));
            --border-success: \(c(DT.C.cdsBorderSuccessNS));
            --border-warning: \(c(DT.C.cdsBorderWarningNS));
            --fill-primary: \(c(DT.C.cdsFillPrimaryNS));
            --fill-secondary: \(c(DT.C.cdsFillSecondaryNS));
            --fill-ghost-hover: \(c(DT.C.cdsFillGhostHoverNS));
            --fill-accent: \(c(DT.C.cdsFillAccentNS));
            --chart-categorical-1: \(c(DT.C.cdsChartCategorical1NS));
            --chart-categorical-2: \(c(DT.C.cdsChartCategorical2NS));
            --chart-categorical-3: \(c(DT.C.cdsChartCategorical3NS));
            --chart-categorical-4: \(c(DT.C.cdsChartCategorical4NS));
            --chart-categorical-5: \(c(DT.C.cdsChartCategorical5NS));
            --chart-categorical-6: \(c(DT.C.cdsChartCategorical6NS));
            --chart-categorical-7: \(c(DT.C.cdsChartCategorical7NS));
            --chart-categorical-8: \(c(DT.C.cdsChartCategorical8NS));
            --color-text-primary: var(--text-primary);
            --color-text-secondary: var(--text-secondary);
            --color-text-tertiary: var(--text-muted);
            --color-background-primary: var(--surface-2);
            --color-background-secondary: \(isDark ? "var(--surface-3)" : "var(--surface-0)");
            --color-background-tertiary: \(isDark ? "var(--surface-0)" : "var(--surface-1)");
            --color-border-primary: var(--border-strong);
            --color-border-secondary: var(--border);
            --color-border-tertiary: var(--border);
            --font-sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
            --font-voice: Georgia, "New York", serif;
            --font-mono: ui-monospace, "SF Mono", Menlo, monospace;
            --radius: 8px;
            --border-radius-md: 8px;
            --border-radius-lg: 12px;
            --pad-sm: 8px; --pad-md: 12px; --pad-lg: 16px; --pad-xl: 20px;
            --gap-xs: 4px; --gap-sm: 8px; --gap-md: 12px; --gap-lg: 16px; --gap-xl: 20px;
        }
        \(sharedImagineBaseCSS(isDark: isDark))
        """
    }

    private static func sharedImagineBaseCSS(isDark: Bool) -> String {
        // Imagine SVG diagram color ramps from Anthropic's mcp__visualize__read_me specification (not CSS tokens).
        let ramps: [(String, String, String, String, String, String, String, String)] = [
            // name, 50, 100, 200, 400, 600, 800, 900
            ("purple", "#EEEDFE", "#CECBF6", "#AFA9EC", "#7F77DD", "#534AB7", "#3C3489", "#26215C"), // color:raw
            ("teal",   "#E1F5EE", "#9FE1CB", "#5DCAA5", "#1D9E75", "#0F6E56", "#085041", "#04342C"), // color:raw
            ("coral",  "#FAECE7", "#F5C4B3", "#F0997B", "#D85A30", "#993C1D", "#712B13", "#4A1B0C"), // color:raw
            ("pink",   "#FBEAF0", "#F4C0D1", "#ED93B1", "#D4537E", "#993556", "#72243E", "#4B1528"), // color:raw
            ("gray",   "#F1EFE8", "#D3D1C7", "#B4B2A9", "#888780", "#5F5E5A", "#444441", "#2C2C2A"), // color:raw
            ("blue",   "#E6F1FB", "#B5D4F4", "#85B7EB", "#378ADD", "#185FA5", "#0C447C", "#042C53"), // color:raw
            ("green",  "#EAF3DE", "#C0DD97", "#97C459", "#639922", "#3B6D11", "#27500A", "#173404"), // color:raw
            ("amber",  "#FAEEDA", "#FAC775", "#EF9F27", "#BA7517", "#854F0B", "#633806", "#412402"), // color:raw
            ("red",    "#FCEBEB", "#F7C1C1", "#F09595", "#E24B4A", "#A32D2D", "#791F1F", "#501313"), // color:raw
        ]
        var rampCSS = ""
        for (name, c50, c100, c200, c400, c600, c800, _) in ramps {
            let fill = isDark ? c800 : c50
            let stroke = isDark ? c400 : c600
            let titleFg = isDark ? c100 : c800
            let subFg = isDark ? c200 : c600
            rampCSS += """
            .c-\(name) rect, .c-\(name) circle, .c-\(name) ellipse, .c-\(name) polygon, .c-\(name) path.box { fill: \(fill); stroke: \(stroke); }
            .c-\(name) .th, .c-\(name) .t { fill: \(titleFg); }
            .c-\(name) .ts { fill: \(subFg); }
            """
        }

        return """
        * { box-sizing: border-box; }
        html, body {
            margin: 0; padding: 0; background: transparent; color: var(--text-primary);
            font-family: var(--font-sans); font-size: 14px; line-height: 1.55;
            -webkit-font-smoothing: antialiased; overflow: hidden;
        }
        #imagine-root { width: 100%; display: block; }
        .sr-only {
            position: absolute; width: 1px; height: 1px; padding: 0; margin: -1px;
            overflow: hidden; clip: rect(0,0,0,0); white-space: nowrap; border: 0;
        }
        h1, h2, h3 { color: var(--text-primary); font-weight: 500; margin: 0 0 8px 0; }
        h1 { font-size: 22px; } h2 { font-size: 18px; } h3 { font-size: 16px; }
        button {
            font-family: var(--font-sans); font-size: 13px; font-weight: 500;
            color: var(--text-primary); background: transparent;
            border: 0.5px solid var(--border-strong); border-radius: var(--radius);
            padding: 6px 12px; cursor: pointer; transition: background 0.12s, transform 0.08s;
        }
        button:hover { background: var(--fill-ghost-hover); }
        button:active { transform: scale(0.98); }
        input[type="text"], input[type="number"], input[type="search"], select, textarea {
            font-family: var(--font-sans); font-size: 13px; color: var(--text-primary);
            background: var(--surface-2); border: 0.5px solid var(--border-strong);
            border-radius: var(--radius); padding: 7px 10px; outline: none;
        }
        input[type="range"] { accent-color: \(css(DT.C.cdsClayNS, dark: isDark)); }
        svg { max-width: 100%; height: auto; display: block; }
        svg .t { font-family: var(--font-sans); font-size: 14px; font-weight: 400; fill: var(--text-primary); }
        svg .th { font-family: var(--font-sans); font-size: 14px; font-weight: 500; fill: var(--text-primary); }
        svg .ts { font-family: var(--font-sans); font-size: 12px; font-weight: 400; fill: var(--text-secondary); }
        svg .box { fill: var(--surface-2); stroke: var(--border-strong); stroke-width: 0.75; }
        svg .arr { fill: none; stroke: var(--text-secondary); stroke-width: 1.4; }
        svg .leader { fill: none; stroke: var(--border-strong); stroke-width: 0.8; stroke-dasharray: 3 3; }
        svg .node { cursor: pointer; }
        \(rampCSS)
        """
    }
}

/// Heights web blocks measured, by their cache key. The lazy feed drops a row that scrolls out of
/// reach and builds it again on the way back; with the height in the row's own state it came back
/// at the placeholder height and grew once the page measured itself, moving everything below and,
/// above the viewport, the text being read. Now a rebuilt block starts at its measured height.
@MainActor enum WebHeightMemory {
    private static var heights: [String: CGFloat] = [:]
    static func get(_ key: String, _ fallback: CGFloat) -> CGFloat { heights[key] ?? fallback }
    static func set(_ key: String, _ h: CGFloat) {
        if heights.count > 2000 { heights.removeAll(keepingCapacity: true) }
        heights[key] = h
    }
}

/// Auto-sizing transparent WKWebView with `sendPrompt` & `openLink` JS bridge.
struct AutoSizingWebView: NSViewRepresentable {
    let html: String
    let cacheKey: String
    @Binding var measuredHeight: CGFloat
    var onSendPrompt: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(measuredHeight: $measuredHeight, onSendPrompt: onSendPrompt)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(context.coordinator, name: "claudeHost")
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let webView = NonScrollingWKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.pageZoom = UIZoom.factor  // CSS px follow the app zoom, rendered natively
        context.coordinator.lastKey = cacheKey
        webView.loadHTMLString(html, baseURL: URL(string: "https://claude.local/"))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onSendPrompt = onSendPrompt
        if context.coordinator.lastKey != cacheKey {
            context.coordinator.lastKey = cacheKey
            webView.loadHTMLString(html, baseURL: URL(string: "https://claude.local/"))
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.configuration.userContentController.removeScriptMessageHandler(forName: "claudeHost")
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var measuredHeight: Binding<CGFloat>
        var onSendPrompt: ((String) -> Void)?
        var lastKey: String = ""

        init(measuredHeight: Binding<CGFloat>, onSendPrompt: ((String) -> Void)?) {
            self.measuredHeight = measuredHeight
            self.onSendPrompt = onSendPrompt
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            switch type {
            case "resize":
                if let h = body["height"] as? Double {
                    // the page reports CSS px; the frame is in points at the current zoom
                    let clamped = max(36, min(2600, CGFloat(h))) * UIZoom.factor
                    WebHeightMemory.set(lastKey, clamped)
                    if abs(measuredHeight.wrappedValue - clamped) > 2 {
                        measuredHeight.wrappedValue = clamped
                    }
                }
            case "sendPrompt":
                if let text = body["text"] as? String, !text.isEmpty {
                    onSendPrompt?(text)
                }
            case "openLink":
                if let urlStr = body["url"] as? String,
                   let url = URL(string: urlStr),
                   ["http", "https", "mailto", "file"].contains(url.scheme?.lowercased() ?? "") {
                    NSWorkspace.shared.open(url)
                }
            default:
                break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                if ["http", "https", "mailto", "file"].contains(url.scheme?.lowercased() ?? "") {
                    NSWorkspace.shared.open(url)
                }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}

/// Passes scroll wheel events through to the parent SwiftUI chat ScrollView so inline widgets never trap scrolling!
final class NonScrollingWKWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

/// Inline interactive HTML/SVG/Chart widget (1:1 `mcp__visualize__show_widget`).
struct InlineWidgetCardView: View {
    let id: String
    let title: String
    let widgetCode: String
    let isDark: Bool
    var onSendPrompt: ((String) -> Void)? = nil

    @State private var height: CGFloat
    @State private var showCode = false

    init(id: String, title: String, widgetCode: String, isDark: Bool, onSendPrompt: ((String) -> Void)? = nil) {
        self.id = id; self.title = title; self.widgetCode = widgetCode; self.isDark = isDark; self.onSendPrompt = onSendPrompt
        _height = State(initialValue: WebHeightMemory.get(Self.key(id, isDark, widgetCode), 220.z))
    }
    static func key(_ id: String, _ isDark: Bool, _ code: String) -> String { "w-\(id)-\(isDark ? "d" : "l")-\(code.count)" }
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6.z) {
            if showCode {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(title.isEmpty ? "Widget source" : title)
                            .font(.claude(.caption, weight: .medium, mono: true))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                        Spacer()
                        Button("Copy HTML") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(widgetCode, forType: .string)
                        }
                        .buttonStyle(.claudeGhost)
                        .font(.claude(.caption))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        Button("Preview") { showCode = false }
                            .buttonStyle(.claudeGhost)
                            .font(.claude(.caption, weight: .medium))
                            .foregroundStyle(ClaudeTheme.accent)
                            .padding(.leading, 10.z)
                    }
                    .padding(.horizontal, 12.z)
                    .frame(height: 30.z)
                    .background(Color(nsColor: ClaudeTheme.bgCodeHeaderNS))

                    ScrollView([.vertical, .horizontal]) {
                        Text(widgetCode)
                            .font(.claude(.caption, mono: true))
                            .foregroundStyle(ClaudeTheme.textBody)
                            .textSelection(.enabled)
                            .padding(12.z)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 280.z)
                }
                .background(ClaudeTheme.bgCode)
                .clipShape(RoundedRectangle(cornerRadius: 10.z))
                .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
            } else {
                ZStack(alignment: .topTrailing) {
                    AutoSizingWebView(
                        html: ImagineHostRuntime.wrapWidgetHTML(widgetCode: widgetCode, isDark: isDark),
                        cacheKey: Self.key(id, isDark, widgetCode),
                        measuredHeight: $height,
                        onSendPrompt: onSendPrompt
                    )
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 12.z))

                    if hovering {
                        Button(action: { showCode = true }) {
                            ClaudeSymbol("chevron.left.forwardslash.chevron.right", px: 12)
                                .font(.claude(.caption, weight: .medium))
                                .foregroundStyle(ClaudeTheme.textSecondary)
                                .padding(6.z)
                                .background(ClaudeTheme.bgSurface.opacity(0.9))
                                .clipShape(RoundedRectangle(cornerRadius: 6.z))
                                .overlay(RoundedRectangle(cornerRadius: 6.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
                        }
                        .buttonStyle(.claudeGhost)
                        .padding(8.z)
                        .claudeTooltip("View widget source")
                    }
                }
            }
        }
        .padding(.vertical, 6.z)
        .claudeOnHover { hovering = $0 }
    }
}

/// Inline Mermaid Diagram Card (auto-rendered via Mermaid.js with source toggle).
struct InlineMermaidCardView: View {
    let id: String
    let source: String
    let isDark: Bool

    @State private var height: CGFloat
    @State private var showSource = false

    init(id: String, source: String, isDark: Bool) {
        self.id = id; self.source = source; self.isDark = isDark
        _height = State(initialValue: WebHeightMemory.get(Self.key(id, isDark, source), 180.z))
    }
    static func key(_ id: String, _ isDark: Bool, _ source: String) -> String { "m-\(id)-\(isDark ? "d" : "l")-\(source.count)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                HStack(spacing: 6.z) {
                    ClaudeSymbol("point.3.connected.trianglepath.dotted", px: 12)
                        .font(.claude(.caption))
                        .foregroundStyle(ClaudeTheme.accent)
                    Text("Mermaid diagram")
                        .font(.claude(.caption, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer()
                Button(showSource ? "Diagram" : "Source") {
                    showSource.toggle()
                }
                .buttonStyle(.claudeGhost)
                .font(.claude(.caption, weight: .medium))
                .foregroundStyle(ClaudeTheme.textSecondary)

                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source, forType: .string)
                }
                .buttonStyle(.claudeGhost)
                .font(.claude(.caption))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .padding(.leading, 10.z)
            }
            .padding(.horizontal, 12.z)
            .frame(height: 30.z)
            .background(Color(nsColor: ClaudeTheme.bgCodeHeaderNS))

            if showSource {
                ScrollView(.horizontal) {
                    Text(source)
                        .font(.claude(.code, mono: true))
                        .foregroundStyle(ClaudeTheme.textBody)
                        .textSelection(.enabled)
                        .padding(12.z)
                }
            } else {
                AutoSizingWebView(
                    html: ImagineHostRuntime.wrapMermaidHTML(source: source, isDark: isDark),
                    cacheKey: Self.key(id, isDark, source),
                    measuredHeight: $height
                )
                .frame(height: height)
            }
        }
        .background(ClaudeTheme.bgCode)
        .clipShape(RoundedRectangle(cornerRadius: 10.z))
        .overlay(RoundedRectangle(cornerRadius: 10.z).stroke(ClaudeTheme.borderSubtle, lineWidth: 1))
        .padding(.vertical, 6.z)
    }
}

/// Inline KaTeX Math-enabled Prose View (renders fractions, matrices, quadratic forms, Greek symbols cleanly!).
struct InlineMathProseView: View {
    let id: String
    let text: String
    let isDark: Bool

    @State private var height: CGFloat

    init(id: String, text: String, isDark: Bool) {
        self.id = id; self.text = text; self.isDark = isDark
        _height = State(initialValue: WebHeightMemory.get(Self.key(id, isDark, text), 44.z))
    }
    static func key(_ id: String, _ isDark: Bool, _ text: String) -> String { "math-\(id)-\(isDark ? "d" : "l")-\(text.count)" }

    var body: some View {
        AutoSizingWebView(
            html: ImagineHostRuntime.wrapMathProseHTML(markdownText: text, isDark: isDark),
            cacheKey: Self.key(id, isDark, text),
            measuredHeight: $height
        )
        .frame(height: height)
    }
}

/// Clickable Artifact Card inline in chat (1:1 Claude.app `Artifact` tool call).
struct InlineArtifactCardView: View {
    let title: String
    let subtitle: String
    let filePath: String
    let icon: String
    let onOpen: () -> Void

    @State private var hovering = false

    private var sfSymbol: String {
        switch icon.lowercased() {
        case "chart", "graph": return "chart.bar.xaxis"
        case "code": return "chevron.left.forwardslash.chevron.right"
        case "slides", "deck": return "rectangle.stack"
        case "table", "sheet": return "tablecells"
        default: return "doc.richtext"
        }
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12.z) {
                ClaudeSymbol(sfSymbol, px: 16)
                    .font(.claude(.prose, weight: .medium))
                    .foregroundStyle(ClaudeTheme.accent)
                    .frame(width: 34.z, height: 34.z)
                    .background(ClaudeTheme.accent.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8.z))

                VStack(alignment: .leading, spacing: 2.z) {
                    Text(title)
                        .font(.claude(.body, weight: .medium))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.claude(.footnote))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8.z)
                Text("Open")
                    .font(.claude(.footnote, weight: .medium))
                    .foregroundStyle(ClaudeTheme.textPrimary)
                    .padding(.horizontal, 10.z)
                    .padding(.vertical, 5.z)
                    .background(ClaudeTheme.bgHover)
                    .clipShape(RoundedRectangle(cornerRadius: 7.z))
            }
            .padding(.horizontal, 14.z)
            .padding(.vertical, 11.z)
            .background(
                RoundedRectangle(cornerRadius: 12.z)
                    .fill(hovering ? ClaudeTheme.bgSurface : ClaudeTheme.bgSurface.opacity(0.65))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12.z)
                    .stroke(hovering ? ClaudeTheme.borderMedium : ClaudeTheme.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
        .claudeOnHover { hovering = $0 }
        .padding(.vertical, 5.z)
    }
}

/// One reply of a wrap-up: the chip's label and the message it sends (`message`, else the label).
struct WrapUpAction: Equatable {
    let label: String
    let message: String
}

/// Wrap-up boxes the user closed with X, by tool call id (Claude.app keeps them closed for the turn).
@MainActor
final class WrapUpDismissals: ObservableObject {
    static let shared = WrapUpDismissals()
    @Published private(set) var ids: Set<String> = []
    func dismiss(_ id: String) { ids.insert(id) }
}

/// The newest turn's wrap-up, under its closing message (Claude.app turn box: `Xs` / `qs` / `Ms` in
/// `ion/cc43287c9`). Box: `mt-[--chat-turn-gap] rounded-card shadow-[inset_0_0_0_1px_--cds-ring-color]
/// p-4 text-body`, no fill. Inside `flex flex-col gap-md`: the recap (`text-body text-secondary`), the
/// question (`text-body text-primary`), X on the first line (`$d` in `ion/c9a7cd7a4`: ghost sm icon
/// button, secondary, hover primary), then the replies (`Si` in `ion/ccc416cfd`: Buttons in a wrapping
/// row, `gap-sm`, at most four; the first is `primary` when there is a question, the rest
/// `secondary`). A reply is sent as the user's next message.
struct WrapUpBoxView: View {
    let id: String
    let ask: String
    let recap: String
    let actions: [WrapUpAction]
    let onSend: (String) -> Void
    @ObservedObject private var dismissals = WrapUpDismissals.shared

    var body: some View {
        if !dismissals.ids.contains(id) {
            VStack(alignment: .leading, spacing: DT.L.cdsGapMd) {
                if !recap.isEmpty { line(recap, color: ClaudeTheme.textSecondary, dismiss: true) }
                if !ask.isEmpty { line(ask, color: ClaudeTheme.textPrimary, dismiss: recap.isEmpty) }
                if !actions.isEmpty {
                    HStack(alignment: .top, spacing: DT.L.cdsGapSm) {
                        WrapUpChipRow(spacing: DT.L.cdsGapSm) {
                            ForEach(Array(actions.prefix(4).enumerated()), id: \.offset) { i, a in
                                Button(a.label) { onSend(a.message) }
                                    .lineLimit(1)
                                    .buttonStyle(ClaudeButtonStyle(i == 0 && !ask.isEmpty ? .primary : .secondary))
                            }
                        }
                        if recap.isEmpty && ask.isEmpty { dismissButton }
                    }
                }
            }
            .padding(DT.L.cdsPadLg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: DT.L.radiusCard, style: .continuous)
                .strokeBorder(DT.C.cdsRingColor, lineWidth: 1))
            .padding(.top, DT.L.cdsGapSm)
        }
    }

    private func line(_ text: String, color: Color, dismiss: Bool) -> some View {
        HStack(alignment: .top, spacing: DT.L.cdsGapSm) {
            Text(text)
                .font(.claude(.body))
                .foregroundStyle(color)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if dismiss { dismissButton }
        }
    }

    private var dismissButton: some View {
        Button { withAnimation(ClaudeMotion.reveal) { dismissals.dismiss(id) } } label: {
            ClaudeIcon(glyph: .x, px: 16, fallback: "xmark")
        }
        .buttonStyle(ClaudeIconButtonStyle(size: DT.L.cdsHControlXs))
        .frame(height: 18.z)
        .claudeTooltip("Dismiss")
    }
}

/// An older turn's wrap-up (`yKe` in `ion/c1c1ec7b9`): the question as a line of prose with a caret
/// that opens the recap and the replies that were offered, in secondary text.
struct WrapUpSettledRow: View {
    let ask: String
    let recap: String
    let actions: [WrapUpAction]
    @State private var open = false

    var body: some View {
        if !ask.isEmpty {
            VStack(alignment: .leading, spacing: DT.L.cdsGapXs) {
                Button { withAnimation(ClaudeMotion.reveal) { open.toggle() } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 4.z) {
                        Text(ask)
                            .font(.claude(.prose))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        ClaudeIcon(glyph: open ? .caretDown : .caretRight, px: 12, fallback: open ? "chevron.down" : "chevron.right")
                            .foregroundStyle(ClaudeTheme.textSecondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.claudeBare)
                if open {
                    VStack(alignment: .leading, spacing: DT.L.cdsGapXs) {
                        if !recap.isEmpty { Text(recap) }
                        ForEach(Array(actions.enumerated()), id: \.offset) { _, a in Text("\u{2022} \(a.label)") }
                    }
                    .font(.claude(.body))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.leading, 4.z)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Replies wrap onto the next line when they do not fit (`flex-wrap gap-sm`).
private struct WrapUpChipRow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let r = arrange(width: proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width ?? r.width, height: r.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = arrange(width: bounds.width, subviews)
        for (i, p) in r.points.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], width: CGFloat, height: CGFloat) {
        var pts: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, maxX: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > width { x = 0; y += line + spacing; line = 0 }
            pts.append(CGPoint(x: x, y: y))
            x += s.width + spacing
            line = max(line, s.height)
            maxX = max(maxX, x - spacing)
        }
        return (pts, maxX, y + line)
    }
}
