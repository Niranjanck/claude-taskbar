// ClaudeTaskbar.swift
// An always-on-top panel that lists every Claude Code session and open claude.ai
// chat, and lets you answer Claude's questions right in the panel: permission
// prompts, multiple-choice questions, and follow-up questions.
//
// Build: swiftc -O ClaudeTaskbar.swift -o ClaudeTaskbar   (needs Xcode Command Line Tools)

import Cocoa
import ServiceManagement
import Carbon.HIToolbox
import CryptoKit

let baseDir = NSHomeDirectory() + "/.claude-taskbar"
let codeDir = baseDir + "/sessions"
let webDir = baseDir + "/web"
let questionsDir = baseDir + "/questions"
let socketPath = baseDir + "/panel.sock"
let aliveFile = baseDir + "/panel.alive"
let channelsDir = baseDir + "/channels"
let panelWidth: CGFloat = 360
let maxRows = 12
let maxCards = 3

// Fallback when a session didn't record __CFBundleIdentifier.
let termBundles: [String: String] = [
    "Apple_Terminal": "com.apple.Terminal",
    "iTerm.app": "com.googlecode.iterm2",
    "vscode": "com.microsoft.VSCode",
    "WarpTerminal": "dev.warp.Warp-Stable",
    "ghostty": "com.mitchellh.ghostty",
    "WezTerm": "com.github.wez.wezterm",
]

// MARK: - Data

struct TaskItem {
    let id: String
    let source: String      // "code" or "web"
    var state: String       // "running", "waiting", "done", "idle"
    let title: String       // the task title
    let prompt: String      // your latest prompt
    let detail: String
    let project: String
    let appBundle: String
    let term: String
    let url: String
    let last: String
    let promptCount: Int    // goes up with every prompt; brings back a removed task
    let updated: Double
    let pid: Int            // the Claude Code process
    let agents: [String]    // what each running subagent is doing
}

struct Question {
    let id: String
    /// "permission", "choice", "reply": answerable here.
    /// "permission-info", "choice-info", "reply-info": view-only, answer in Claude Code.
    let kind: String
    let source: String      // "code" or "web"
    let title: String
    let body: String
    let questions: [[String: Any]]
    let sessionId: String
    let tabId: String
    let tabURL: String
    var live = false        // synced through the channel: the terminal can answer too
    var claudePid = 0
    var summary = ""        // permission: the line Claude Code shows above the command
    var path = ""           // the card's file, for Dismiss
}

func readJSON(_ path: String) -> [String: Any]? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func writeJSON(_ obj: [String: Any], to path: String) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

func processGone(_ obj: [String: Any], key: String) -> Bool {
    guard let pid = (obj[key] as? NSNumber)?.int32Value, pid > 0 else { return false }
    return kill(pid, 0) != 0 && errno == ESRCH
}

func loadItems(dir: String, source: String, maxAge: Double) -> [TaskItem] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
    let now = Date().timeIntervalSince1970
    var out: [TaskItem] = []
    for name in names where name.hasSuffix(".json") {
        let path = dir + "/" + name
        guard let obj = readJSON(path) else { continue }
        let updated = (obj["updated"] as? NSNumber)?.doubleValue ?? 0
        // Drop entries that are too old, or whose Claude Code process exited
        // without sending SessionEnd (closed terminal window, crash, etc.).
        if now - updated > maxAge || processGone(obj, key: "pid") {
            try? fm.removeItem(atPath: path)
            try? fm.removeItem(atPath: String(path.dropLast(5)) + ".lock")
            continue
        }
        let agentInfo = (obj["agents"] as? [String: [String: Any]]) ?? [:]
        let agents = agentInfo.values
            .sorted { (($0["seen"] as? NSNumber)?.doubleValue ?? 0) < (($1["seen"] as? NSNumber)?.doubleValue ?? 0) }
            .map { ($0["desc"] as? String) ?? (($0["type"] as? String) ?? "Subagent") }
        let str: (String) -> String = { (obj[$0] as? String) ?? "" }
        let state = str("state")
        out.append(TaskItem(
            id: str("id"), source: source, state: state.isEmpty ? "idle" : state,
            title: str("title"), prompt: str("prompt"), detail: str("detail"), project: str("project"),
            appBundle: str("app_bundle"), term: str("term"), url: str("url"),
            last: str("last"), promptCount: (obj["prompt_count"] as? NSNumber)?.intValue ?? 0,
            updated: updated, pid: (obj["pid"] as? NSNumber)?.intValue ?? 0, agents: agents))
    }
    return out
}

func loadCodeQuestions() -> [Question] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: questionsDir) else { return [] }
    var found: [(Double, Question)] = []
    for name in names where name.hasSuffix(".json") {
        let path = questionsDir + "/" + name
        guard let obj = readJSON(path) else { continue }
        // The hook was cancelled, or the Claude Code session is gone.
        if processGone(obj, key: "hook_pid") || processGone(obj, key: "claude_pid") {
            try? fm.removeItem(atPath: path)
            continue
        }
        let str: (String) -> String = { (obj[$0] as? String) ?? "" }
        var q = Question(id: str("id"), kind: str("kind"), source: "code", title: str("title"),
                         body: str("body"), questions: (obj["questions"] as? [[String: Any]]) ?? [],
                         sessionId: str("session_id"), tabId: "", tabURL: "")
        q.live = (obj["live"] as? Bool) ?? false
        q.claudePid = (obj["claude_pid"] as? NSNumber)?.intValue ?? 0
        q.summary = str("description")
        q.path = path
        found.append(((obj["created"] as? NSNumber)?.doubleValue ?? 0, q))
    }
    return found.sorted { $0.0 < $1.0 }.map { $0.1 }
}

/// True when the last non-empty line of Claude's message ends with a question mark.
func endsWithQuestion(_ text: String) -> Bool {
    let lines = text.split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    guard let last = lines.last else { return false }
    return last.trimmingCharacters(in: CharacterSet(charactersIn: "*_`) ")).hasSuffix("?")
}

func rank(_ state: String) -> Int {
    switch state {
    case "waiting": return 0
    case "running": return 1
    case "done": return 2
    default: return 3
    }
}

func stateColor(_ state: String) -> NSColor {
    switch state {
    case "running": return .systemBlue
    case "waiting": return .systemOrange
    case "done": return .systemGreen
    default: return .tertiaryLabelColor
    }
}

func stateText(_ state: String) -> String {
    switch state {
    case "running": return "Working"
    case "waiting": return "Needs you"
    case "done": return "Finished"
    default: return "Idle"
    }
}

func ageText(_ t: Double) -> String {
    let d = max(0, Int(Date().timeIntervalSince1970 - t))
    if d < 60 { return "now" }
    if d < 3600 { return "\(d / 60)m" }
    return "\(d / 3600)h"
}

func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
               color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.maximumNumberOfLines = 1
    l.translatesAutoresizingMaskIntoConstraints = false
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}

func makeWrappingLabel(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                       color: NSColor = .labelColor, width: CGFloat, maxLines: Int = 0,
                       monospaced: Bool = false) -> NSTextField {
    let l = NSTextField(wrappingLabelWithString: text)
    l.font = monospaced ? .monospacedSystemFont(ofSize: size, weight: weight)
                        : .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.preferredMaxLayoutWidth = width
    l.maximumNumberOfLines = maxLines
    l.lineBreakMode = .byWordWrapping
    l.cell?.truncatesLastVisibleLine = true
    l.isSelectable = false
    l.translatesAutoresizingMaskIntoConstraints = false
    l.widthAnchor.constraint(equalToConstant: width).isActive = true
    return l
}

/// Claude's replies are Markdown: show bold, italics and code as formatting, not symbols.
func styledText(_ text: String, font: NSFont, color: NSColor, markdown: Bool) -> NSAttributedString {
    let plain = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    guard markdown, #available(macOS 12.0, *) else { return plain }
    // Inline parsing keeps line breaks; drop heading marks it would leave behind.
    let source = text.components(separatedBy: "\n").map { line -> String in
        let t = line.drop { $0 == "#" }
        return t.count < line.count && t.hasPrefix(" ") ? String(t.dropFirst()) : line
    }.joined(separator: "\n")
    let opts = AttributedString.MarkdownParsingOptions(
        allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
        failurePolicy: .returnPartiallyParsedIfPossible)
    guard let out = try? NSMutableAttributedString(markdown: source, options: opts, baseURL: nil) else { return plain }
    let all = NSRange(location: 0, length: out.length)
    out.removeAttribute(.link, range: all)
    out.addAttributes([.font: font, .foregroundColor: color], range: all)
    out.enumerateAttribute(.inlinePresentationIntent, in: all) { value, range, _ in
        guard let raw = (value as? NSNumber)?.uintValue else { return }
        let intent = InlinePresentationIntent(rawValue: raw)
        if intent.contains(.code) {
            out.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: font.pointSize - 0.5, weight: .regular), range: range)
        } else if intent.contains(.stronglyEmphasized) {
            out.addAttribute(.font, value: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold), range: range)
        } else if intent.contains(.emphasized) {
            out.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask), range: range)
        }
    }
    return out
}

/// Shows the top of a scroll view's content (AppKit can start a little scrolled).
func scrollToTop(_ scroll: NSScrollView) {
    scroll.automaticallyAdjustsContentInsets = false
    scroll.contentInsets = NSEdgeInsetsZero
    let top = { scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView) }
    top()
    DispatchQueue.main.async(execute: top)   // again after Auto Layout sizes it
}

/// The complete text in a box at most `maxHeight` tall; scroll inside it to read the rest.
func makeScrollingText(_ text: String, size: CGFloat, color: NSColor = .labelColor, width: CGFloat,
                       maxHeight: CGFloat, monospaced: Bool = false, markdown: Bool = false,
                       attributed: NSAttributedString? = nil) -> NSView {
    let font: NSFont = monospaced ? .monospacedSystemFont(ofSize: size, weight: .regular)
                                  : .systemFont(ofSize: size)
    let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
    tv.isEditable = false
    tv.isSelectable = false          // the panel only takes the keyboard for text fields
    tv.drawsBackground = false
    tv.textContainerInset = .zero
    tv.textContainer?.lineFragmentPadding = 0
    tv.textContainer?.widthTracksTextView = true
    tv.isVerticallyResizable = true
    tv.isHorizontallyResizable = false
    tv.autoresizingMask = [.width]
    tv.textStorage?.setAttributedString(attributed ?? styledText(text, font: font, color: color, markdown: markdown))

    func height(at w: CGFloat) -> CGFloat {
        tv.setFrameSize(NSSize(width: w, height: 10))
        tv.textContainer?.containerSize = NSSize(width: w, height: .greatestFiniteMagnitude)
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return 0 }
        lm.ensureLayout(for: tc)
        return ceil(lm.usedRect(for: tc).height)
    }

    let scroll = NSScrollView()
    scroll.drawsBackground = false
    scroll.borderType = .noBorder
    scroll.translatesAutoresizingMaskIntoConstraints = false
    var h = height(at: width)
    let overflows = h > maxHeight
    if overflows {
        // A permanent scroller shows there's more; the text wraps beside it.
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .legacy
        scroll.autohidesScrollers = false
        h = height(at: width - NSScroller.scrollerWidth(for: .small, scrollerStyle: .legacy) - 4)
        scroll.verticalScroller?.controlSize = .small
    }
    tv.setFrameSize(NSSize(width: tv.frame.width, height: max(h, 1)))
    scroll.documentView = tv
    scrollToTop(scroll)
    NSLayoutConstraint.activate([
        scroll.widthAnchor.constraint(equalToConstant: width),
        scroll.heightAnchor.constraint(equalToConstant: max(1, min(h, maxHeight))),
    ])
    return scroll
}

/// A command or diff with its own line breaks, on a dark box like Claude Code's.
/// Long lines wrap; tall content scrolls up and down.
func makeCodeBox(_ text: String, width: CGFloat, maxHeight: CGFloat) -> NSView {
    let pad: CGFloat = 8
    let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    // Diff lines get the terminal's colors.
    let styled = NSMutableAttributedString()
    let lines = text.components(separatedBy: "\n")
    for (i, line) in lines.enumerated() {
        var color = NSColor.labelColor
        if line.hasPrefix("+ ") { color = .systemGreen } else if line.hasPrefix("- ") { color = .systemRed }
        styled.append(NSAttributedString(string: line + (i < lines.count - 1 ? "\n" : ""),
                                         attributes: [.font: font, .foregroundColor: color]))
    }
    let scroll = makeScrollingText("", size: 11, width: width - pad * 2, maxHeight: maxHeight,
                                   monospaced: true, attributed: styled)
    let box = NSView()
    box.wantsLayer = true
    box.layer?.cornerRadius = 6
    box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
    box.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(scroll)
    NSLayoutConstraint.activate([
        box.widthAnchor.constraint(equalToConstant: width),
        scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: pad),
        scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: pad),
        scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -pad),
    ])
    return box
}

// MARK: - Logo

/// The logo's window with its track of status dots, as a template image so macOS tints it
/// for light and dark menu bars.
func diamondGlyph(size: CGFloat = 16) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
        let u = size / 16
        let frame = NSBezierPath(roundedRect: NSRect(x: 1.5 * u, y: 2 * u, width: 13 * u, height: 12 * u),
                                 xRadius: 2.5 * u, yRadius: 2.5 * u)
        frame.lineWidth = 1.4 * u
        NSColor.black.setStroke()
        frame.stroke()
        NSColor.black.setFill()
        NSGraphicsContext.current?.saveGraphicsState()
        frame.addClip()
        NSBezierPath(rect: NSRect(x: 1.5 * u, y: 2 * u, width: 13 * u, height: 2.6 * u)).fill()   // title bar
        NSGraphicsContext.current?.restoreGraphicsState()
        for (i, y) in [7.6, 11.2].enumerated() {
            let cy = CGFloat(y) * u
            NSBezierPath(ovalIn: NSRect(x: 3.6 * u, y: cy - 1.4 * u, width: 2.8 * u, height: 2.8 * u)).fill()
            NSBezierPath(roundedRect: NSRect(x: 7.4 * u, y: cy - 0.7 * u, width: (i == 0 ? 5.2 : 4) * u, height: 1.4 * u),
                         xRadius: 0.7 * u, yRadius: 0.7 * u).fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}

/// The full app icon when running from Tracking Window.app, otherwise the menu bar glyph.
func logoImage() -> NSImage {
    if Bundle.main.bundlePath.hasSuffix(".app"), let icon = NSApp.applicationIconImage {
        return icon
    }
    return diamondGlyph()
}

// MARK: - Views

/// A panel that can take typing without pulling focus away from the app you're in.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Lays out from the top, so a scrolled stack starts at its first item.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class FirstMouseField: NSTextField {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Takes all clicks inside its frame, including the first click while another app is active.
class ClickableView: NSView {
    var onClick: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
}

final class RowView: ClickableView {
    var onRemove: (() -> Void)?
    private let age: NSTextField
    private let removeMark = makeLabel("✕", size: 11, weight: .semibold, color: .secondaryLabelColor)
    private var hovering = false

    /// Three lines: the task title, your latest prompt, and where it runs plus what Claude is doing.
    init(item: TaskItem) {
        age = makeLabel(ageText(item.updated), size: 11, color: .tertiaryLabelColor)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        toolTip = item.prompt.isEmpty ? item.title : item.prompt
        if !item.agents.isEmpty {
            toolTip = (toolTip ?? "") + "\n\nSubagents:\n" + item.agents.map { "• " + $0 }.joined(separator: "\n")
        }

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.layer?.backgroundColor = stateColor(item.state).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        if item.state == "running" {
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1.0
            pulse.toValue = 0.35
            pulse.duration = 0.9
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            dot.layer?.add(pulse, forKey: "pulse")
        }

        let fallbackTitle = item.source == "code" ? "New Claude Code session" : "New chat"
        let title = makeLabel(item.title.isEmpty ? fallbackTitle : item.title, size: 13, weight: .semibold)

        age.setContentCompressionResistancePriority(.required, for: .horizontal)
        age.setContentHuggingPriority(.required, for: .horizontal)

        // Your latest prompt, unless it's the same text the title was made from.
        let prompt = item.prompt.trimmingCharacters(in: .whitespaces)
        let titleStem = item.title.hasSuffix("…") ? String(item.title.dropLast()) : item.title
        let showPrompt = !prompt.isEmpty && (titleStem.isEmpty || !prompt.hasPrefix(titleStem))
        let subtitle = makeLabel(prompt, size: 11.5, color: .secondaryLabelColor)

        let place = item.source == "code" ? (item.project.isEmpty ? "Claude Code" : item.project) : "claude.ai"
        let what = item.detail.isEmpty ? stateText(item.state) : item.detail
        let n = item.agents.count
        let subagents = n == 0 ? "" : " · \(n) subagent\(n == 1 ? "" : "s")"
        let para = makeLabel("\(place): \(what)\(subagents)", size: 11,
                             color: item.state == "waiting" ? .systemOrange : .tertiaryLabelColor)
        para.lineBreakMode = .byTruncatingMiddle   // keep the subagent count visible

        let lines = NSStackView()
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 2
        lines.translatesAutoresizingMaskIntoConstraints = false
        lines.addArrangedSubview(title)
        if showPrompt { lines.addArrangedSubview(subtitle) }
        lines.addArrangedSubview(para)
        lines.setCustomSpacing(3, after: title)

        removeMark.isHidden = true
        removeMark.toolTip = "Remove from list"
        for v in [dot, lines, age, removeMark] { addSubview(v) }
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: title.centerYAnchor),

            lines.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 9),
            lines.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            lines.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            lines.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            title.trailingAnchor.constraint(lessThanOrEqualTo: age.leadingAnchor, constant: -8),
            para.trailingAnchor.constraint(lessThanOrEqualTo: lines.trailingAnchor),

            age.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            age.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            removeMark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            removeMark.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
        ])
        if showPrompt {
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: lines.trailingAnchor).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if hovering && removeMark.frame.insetBy(dx: -8, dy: -6).contains(p) {
            onRemove?()
        } else {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        let open = NSMenuItem(title: "Open", action: #selector(menuOpen), keyEquivalent: "")
        open.target = self
        let remove = NSMenuItem(title: "Remove from List", action: #selector(menuRemove), keyEquivalent: "")
        remove.target = self
        menu.addItem(open)
        menu.addItem(remove)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    @objc private func menuOpen() { onClick?() }
    @objc private func menuRemove() { onRemove?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) {
        hovering = true
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        age.isHidden = true
        removeMark.isHidden = false
    }
    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.backgroundColor = nil
        age.isHidden = false
        removeMark.isHidden = true
    }
}

/// Drag it to move the panel; click it to collapse or expand the task list.
final class HeaderView: ClickableView {
    let label = makeLabel("", size: 11.5, weight: .semibold, color: .secondaryLabelColor)
    let chevron = makeLabel("", size: 10, weight: .semibold, color: .tertiaryLabelColor)
    var onMinimize: (() -> Void)?
    private let logo = NSImageView()
    private let minimize = NSView()
    private var startMouse = NSPoint.zero
    private var startOrigin = NSPoint.zero
    private var dragged = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        logo.image = logoImage()
        logo.imageScaling = .scaleProportionallyUpOrDown
        logo.contentTintColor = .secondaryLabelColor   // only affects the diamond fallback
        logo.translatesAutoresizingMaskIntoConstraints = false
        chevron.setContentCompressionResistancePriority(.required, for: .horizontal)

        // A small round button that hides the whole panel.
        minimize.wantsLayer = true
        minimize.layer?.cornerRadius = 9
        minimize.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        minimize.translatesAutoresizingMaskIntoConstraints = false
        let dash = NSView()
        dash.wantsLayer = true
        dash.layer?.cornerRadius = 1
        dash.layer?.backgroundColor = NSColor.secondaryLabelColor.cgColor
        dash.translatesAutoresizingMaskIntoConstraints = false
        minimize.addSubview(dash)
        NSLayoutConstraint.activate([
            dash.widthAnchor.constraint(equalToConstant: 8),
            dash.heightAnchor.constraint(equalToConstant: 2),
            dash.centerXAnchor.constraint(equalTo: minimize.centerXAnchor),
            dash.centerYAnchor.constraint(equalTo: minimize.centerYAnchor),
        ])
        toolTip = "Click to show or hide the task list. The round button hides the panel (Control-Option-C)."

        for v in [logo, label, chevron, minimize] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            logo.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            logo.widthAnchor.constraint(equalToConstant: 18),
            logo.heightAnchor.constraint(equalToConstant: 18),
            logo.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: logo.trailingAnchor, constant: 7),
            label.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            chevron.trailingAnchor.constraint(equalTo: minimize.leadingAnchor, constant: -10),
            chevron.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            minimize.widthAnchor.constraint(equalToConstant: 18),
            minimize.heightAnchor.constraint(equalToConstant: 18),
            minimize.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            minimize.centerYAnchor.constraint(equalTo: label.centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) {
        startMouse = NSEvent.mouseLocation
        startOrigin = window?.frame.origin ?? .zero
        dragged = false
    }
    override func mouseDragged(with event: NSEvent) {
        let p = NSEvent.mouseLocation
        let dx = p.x - startMouse.x, dy = p.y - startMouse.y
        if abs(dx) + abs(dy) > 3 { dragged = true }
        if dragged { window?.setFrameOrigin(NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy)) }
    }
    override func mouseUp(with event: NSEvent) {
        guard !dragged else { return }
        let p = convert(event.locationInWindow, from: nil)
        if minimize.frame.insetBy(dx: -6, dy: -6).contains(p) {
            onMinimize?()
        } else {
            onClick?()
        }
    }
}

// MARK: - Bitbucket repo picker

/// Checkboxes for the repos in a workspace, with a filter field. Used as an NSAlert accessory view.
final class BitbucketRepoPicker: NSObject {
    let view: NSStackView
    private let boxes: [(choice: BitbucketChoice, box: NSButton)]
    private let filter = NSSearchField()

    init(_ repos: [BitbucketChoice], selected: Set<String>) {
        let wanted = Set(selected.map { $0.lowercased() })
        boxes = repos.map { r in
            let b = NSButton(checkboxWithTitle: r.name == r.slug ? r.slug : "\(r.name)  (\(r.slug))", target: nil, action: nil)
            b.state = wanted.contains(r.slug.lowercased()) ? .on : .off
            return (r, b)
        }
        let list = NSStackView(views: boxes.map { $0.box })
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 4
        list.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        list.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(list)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = false
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: doc.topAnchor), list.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: doc.trailingAnchor), list.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        scroll.widthAnchor.constraint(equalToConstant: 340).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: CGFloat(min(260, max(80, repos.count * 22 + 12)))).isActive = true
        filter.placeholderString = "Filter repos"
        filter.widthAnchor.constraint(equalToConstant: 340).isActive = true
        let count = NSTextField(labelWithString: "\(repos.count) repos you can see")
        count.font = .systemFont(ofSize: 11)
        count.textColor = .secondaryLabelColor
        view = NSStackView(views: [filter, scroll, count])
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        super.init()
        filter.target = self
        filter.action = #selector(applyFilter)
        view.setFrameSize(view.fittingSize)
    }

    @objc private func applyFilter() {
        let q = filter.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        for (c, b) in boxes { b.isHidden = !q.isEmpty && !c.slug.lowercased().contains(q) && !c.name.lowercased().contains(q) }
    }

    /// Ticked repo slugs, in list order.
    var selected: [String] { boxes.filter { $0.box.state == .on }.map { $0.choice.slug.lowercased() } }
}

// MARK: - Bitbucket PR views

/// A clickable rounded label with optional extra views (counts, badges) after the text.
final class PillView: ClickableView {
    let label: NSTextField
    var fill: NSColor? { didSet { layer?.backgroundColor = fill?.cgColor } }

    init(_ text: String, size: CGFloat = 11.5, extras: [NSView] = [], padX: CGFloat = 8, padY: CGFloat = 3,
         radius: CGFloat = 6) {
        label = makeLabel(text, size: size, weight: .medium, color: .secondaryLabelColor)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = radius
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: [label] + extras)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        let hug = widthAnchor.constraint(equalTo: row.widthAnchor, constant: 2 * padX)
        hug.priority = .init(249)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: padX),
            row.topAnchor.constraint(equalTo: topAnchor, constant: padY),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padY),
            hug,
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}

/// A small rounded count. `nil` hides it.
final class BadgeView: NSView {
    private let label: NSTextField

    init(fill: NSColor, text: NSColor) {
        label = makeLabel("", size: 10, weight: .semibold, color: text)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.backgroundColor = fill.cgColor
        label.alignment = .center
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 14),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 14),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func set(_ n: Int?) {
        isHidden = n == nil
        label.stringValue = n.map { "\($0)" } ?? ""
    }
}

/// The Claude | PRs switch under the header. Only shown when Bitbucket is connected.
final class TabBarView: NSView {
    var onSelect: ((Bool) -> Void)?
    private let claudeCount = makeLabel("", size: 11, color: .tertiaryLabelColor)
    private let reviewBadge = BadgeView(fill: .systemOrange, text: .black)
    private let mineBadge = BadgeView(fill: .systemGray, text: .white)
    private let claude: PillView
    private let prs: PillView
    private let selectedFill = NSColor.labelColor.withAlphaComponent(0.13)

    override init(frame: NSRect) {
        claudeCount.setContentCompressionResistancePriority(.required, for: .horizontal)
        claude = PillView("Tasks", extras: [claudeCount], padY: 4)
        prs = PillView("PRs", extras: [reviewBadge, mineBadge], padY: 4)
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        let track = NSView()
        track.wantsLayer = true
        track.layer?.cornerRadius = 8
        track.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
        track.translatesAutoresizingMaskIntoConstraints = false
        addSubview(track)
        for v in [claude, prs] { track.addSubview(v) }
        NSLayoutConstraint.activate([
            track.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            track.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            track.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            track.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            claude.leadingAnchor.constraint(equalTo: track.leadingAnchor, constant: 2),
            claude.topAnchor.constraint(equalTo: track.topAnchor, constant: 2),
            claude.bottomAnchor.constraint(equalTo: track.bottomAnchor, constant: -2),
            prs.leadingAnchor.constraint(equalTo: claude.trailingAnchor, constant: 2),
            prs.trailingAnchor.constraint(equalTo: track.trailingAnchor, constant: -2),
            prs.topAnchor.constraint(equalTo: claude.topAnchor),
            prs.bottomAnchor.constraint(equalTo: claude.bottomAnchor),
            prs.widthAnchor.constraint(equalTo: claude.widthAnchor),
        ])
        claude.onClick = { [weak self] in self?.onSelect?(false) }
        prs.onClick = { [weak self] in self?.onSelect?(true) }
        claude.toolTip = "Claude tasks"
        prs.toolTip = "Bitbucket pull requests: waiting for your review (orange) and your own open PRs (grey)"
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `nil` counts hide the badges (no data yet, or the login failed).
    func update(claudeCount n: Int, review: Int?, mine: Int?, prTab: Bool) {
        claudeCount.stringValue = n > 0 ? "\(n)" : ""
        claudeCount.isHidden = n == 0
        reviewBadge.set(review)
        mineBadge.set(mine)
        claude.fill = prTab ? nil : selectedFill
        prs.fill = prTab ? selectedFill : nil
        claude.label.textColor = prTab ? .secondaryLabelColor : .labelColor
        prs.label.textColor = prTab ? .labelColor : .secondaryLabelColor
    }
}

/// The To review / Mine filter inside the PRs tab. The selected pill is filled orange.
final class PRFilterView: NSView {
    var onSelect: ((String) -> Void)?
    private let review = PillView("To review", size: 11, padX: 9, radius: 10)
    private let mine = PillView("Mine", size: 11, padX: 9, radius: 10)

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        for v in [review, mine] { addSubview(v) }
        NSLayoutConstraint.activate([
            review.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            review.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            review.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            mine.leadingAnchor.constraint(equalTo: review.trailingAnchor, constant: 6),
            mine.topAnchor.constraint(equalTo: review.topAnchor),
            mine.bottomAnchor.constraint(equalTo: review.bottomAnchor),
            mine.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
        ])
        review.onClick = { [weak self] in self?.onSelect?("review") }
        mine.onClick = { [weak self] in self?.onSelect?("mine") }
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// A nil count (no lists fetched yet) shows the name alone.
    func update(filter: String, review r: Int?, mine m: Int?) {
        review.label.stringValue = r.map { "To review \($0)" } ?? "To review"
        mine.label.stringValue = m.map { "Mine \($0)" } ?? "Mine"
        for (pill, on) in [(review, filter != "mine"), (mine, filter == "mine")] {
            pill.fill = on ? .systemOrange : NSColor.labelColor.withAlphaComponent(0.08)
            pill.label.textColor = on ? .black : .secondaryLabelColor
        }
    }
}

/// One pull request: title, then repo and author (to review) or review state (mine), age on the right.
final class PRRowView: ClickableView {
    var onRemove: (() -> Void)?
    private var hovering = false
    private let age: NSTextField
    private let removeMark = makeLabel("✕", size: 11, weight: .semibold, color: .secondaryLabelColor)

    init(pr: PullRequest, list: String) {
        age = makeLabel(ageText(pr.updated), size: 11, color: .tertiaryLabelColor)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        toolTip = pr.title

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        let color: NSColor = list == "mine" ? (pr.changesRequested ? .systemRed : .systemBlue) : .systemOrange
        dot.layer?.backgroundColor = color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false

        let title = makeLabel(pr.title.isEmpty ? "Pull request #\(pr.id)" : pr.title, size: 13, weight: .semibold)
        age.setContentCompressionResistancePriority(.required, for: .horizontal)
        age.setContentHuggingPriority(.required, for: .horizontal)

        var second = pr.repo
        var secondColor = NSColor.tertiaryLabelColor
        if list != "mine" {
            if !pr.author.isEmpty { second += " · \(pr.author)" }
        } else if pr.changesRequested {
            second += " · changes requested"
            secondColor = .systemRed
        } else if pr.approvals > 0 {
            second += " · ✓ \(pr.approvals) approved"
        }
        let detail = makeLabel(second, size: 11, color: secondColor)

        removeMark.isHidden = true
        removeMark.toolTip = "Remove from list"
        for v in [dot, title, detail, age, removeMark] { addSubview(v) }
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            dot.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 9),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            title.trailingAnchor.constraint(lessThanOrEqualTo: age.leadingAnchor, constant: -8),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            detail.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            age.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            age.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            removeMark.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            removeMark.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if hovering && removeMark.frame.insetBy(dx: -8, dy: -6).contains(p) { onRemove?() } else { onClick?() }
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        let open = NSMenuItem(title: "Open in Browser", action: #selector(menuOpen), keyEquivalent: "")
        open.target = self
        let remove = NSMenuItem(title: "Remove from List", action: #selector(menuRemove), keyEquivalent: "")
        remove.target = self
        menu.addItem(open)
        menu.addItem(remove)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    @objc private func menuOpen() { onClick?() }
    @objc private func menuRemove() { onRemove?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) {
        hovering = true
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        age.isHidden = true
        removeMark.isHidden = false
    }
    override func mouseExited(with event: NSEvent) {
        hovering = false
        layer?.backgroundColor = nil
        age.isHidden = false
        removeMark.isHidden = true
    }
}

/// The bottom of the PRs tab: when the list was updated (or what went wrong), and Refresh.
final class PRFooterView: NSView {
    var onAction: (() -> Void)?
    private let text = makeLabel("", size: 11, color: .secondaryLabelColor)
    private let action = PillView("Refresh", size: 11, padX: 4, padY: 1, radius: 4)

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        action.label.textColor = .controlAccentColor
        action.onClick = { [weak self] in self?.onAction?() }
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false
        for v in [rule, text, action] { addSubview(v) }
        NSLayoutConstraint.activate([
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            action.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 5),
            action.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            action.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            text.centerYAnchor.constraint(equalTo: action.centerYAnchor),
            text.trailingAnchor.constraint(lessThanOrEqualTo: action.leadingAnchor, constant: -8),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(text t: String, action a: String) {
        text.stringValue = t
        text.toolTip = t.isEmpty ? nil : t
        action.label.stringValue = a
    }
}

/// One of Claude's questions, answerable in place.
final class QuestionCard: NSView {
    let question: Question
    var onAction: ((Question, String, [String: Any]) -> Void)?

    private let content = NSStackView()
    private var optionButtons: [[NSButton]] = []
    private var otherFields: [NSTextField] = []
    private var replyField: NSTextField?
    private let innerWidth = panelWidth - 16 - 24

    init(question: Question) {
        self.question = question
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 9
        box.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.4).cgColor
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)

        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 7
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)

        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            box.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            box.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
        ])

        content.addArrangedSubview(makeWrappingLabel(question.title, size: 12.5, weight: .semibold,
                                                     width: innerWidth, maxLines: 2))
        switch question.kind {
        case "permission": buildPermission()
        case "choice": buildChoice()
        case "permission-info", "choice-info", "reply-info": buildInfo()
        default: buildReply()
        }
        scrollMiddleIfTall()
    }

    /// A card taller than the screen allows (several multiple-choice questions, say) keeps
    /// its title and buttons in view and scrolls everything between them.
    private func scrollMiddleIfTall() {
        let views = content.arrangedSubviews
        guard views.count > 2 else { return }
        let middle = Array(views[1..<(views.count - 1)])
        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = content.spacing
        inner.translatesAutoresizingMaskIntoConstraints = false
        for v in middle {
            content.removeArrangedSubview(v)
            v.removeFromSuperview()
            inner.addArrangedSubview(v)
        }
        let height = inner.fittingSize.height
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
        let limit = max(220, min(520, screenHeight - 320))
        guard height > limit else {
            content.insertArrangedSubview(inner, at: 1)
            return
        }
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(inner)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = doc
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            inner.topAnchor.constraint(equalTo: doc.topAnchor),
            inner.bottomAnchor.constraint(equalTo: doc.bottomAnchor, constant: -4),
            doc.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            doc.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            doc.widthAnchor.constraint(equalToConstant: innerWidth),
            scroll.widthAnchor.constraint(equalToConstant: innerWidth),
            scroll.heightAnchor.constraint(equalToConstant: limit),
        ])
        content.insertArrangedSubview(scroll, at: 1)
        let more = makeLabel("Scroll inside the card for more ↓", size: 10.5, color: .secondaryLabelColor)
        content.insertArrangedSubview(more, at: 2)
        DispatchQueue.main.async { scroll.flashScrollers() }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func button(_ title: String, _ action: Selector, primary: Bool = false) -> NSButton {
        let b = FirstMouseButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = .systemFont(ofSize: 11.5, weight: primary ? .semibold : .regular)
        if primary { b.bezelColor = .controlAccentColor }
        return b
    }

    private func buttonRow(_ buttons: [NSButton]) -> NSStackView {
        let row = NSStackView(views: buttons)
        row.orientation = .horizontal
        row.spacing = 6
        return row
    }

    private func field(_ placeholder: String) -> NSTextField {
        let f = FirstMouseField(string: "")
        f.placeholderString = placeholder
        f.font = .systemFont(ofSize: 12)
        f.controlSize = .small
        f.translatesAutoresizingMaskIntoConstraints = false
        f.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true
        return f
    }

    private func hint(_ text: String) {
        content.addArrangedSubview(makeWrappingLabel(text, size: 10.5, color: .secondaryLabelColor,
                                                     width: innerWidth, maxLines: 2))
    }

    // Permission prompt: Allow / Deny. Live cards are also open in the terminal;
    // blocking cards can be handed back to it.
    private func buildPermission() {
        addPermissionDetails()
        if question.live { hint("Also open in Claude Code. Whichever you answer first is used.") }
        content.addArrangedSubview(buttonRow([
            button("Yes", #selector(allow), primary: true),
            button("No", #selector(deny)),
            question.live ? button("Open Claude Code", #selector(openChat))
                          : button("Answer in terminal", #selector(terminal)),
        ]))
    }

    /// Laid out like Claude Code's prompt: summary, the command or change, then the question.
    private func addPermissionDetails() {
        if !question.summary.isEmpty {
            content.addArrangedSubview(makeWrappingLabel(question.summary, size: 11.5, color: .secondaryLabelColor,
                                                         width: innerWidth, maxLines: 3))
        }
        if !question.body.isEmpty {
            content.addArrangedSubview(makeCodeBox(question.body, width: innerWidth, maxHeight: 190))
        }
        content.addArrangedSubview(makeLabel("Do you want to proceed?", size: 12, weight: .medium))
    }

    // View-only: this session isn't synced (or it's a multiple-choice question, which
    // Claude Code only accepts in its own picker), so show it and offer a way there.
    private func buildInfo() {
        switch question.kind {
        case "permission-info":
            addPermissionDetails()
        case "choice-info":
            for q in question.questions {
                let text = (q["question"] as? String) ?? ""
                content.addArrangedSubview(makeWrappingLabel(text, size: 12, weight: .medium, width: innerWidth))
                let labels = ((q["options"] as? [[String: Any]]) ?? []).compactMap { $0["label"] as? String }
                if !labels.isEmpty {
                    content.addArrangedSubview(makeScrollingText(labels.map { "• " + $0 }.joined(separator: "\n"),
                                                                 size: 11.5, color: .secondaryLabelColor,
                                                                 width: innerWidth, maxHeight: 140))
                }
            }
        default:
            if !question.body.isEmpty {
                content.addArrangedSubview(makeScrollingText(question.body, size: 11.5, width: innerWidth, maxHeight: 220, markdown: true))
            }
        }
        switch question.kind {
        case "choice-info": hint("Pick your answer in Claude Code.")
        case "permission-info": hint("Answer Yes or No in Claude Code. Start sessions with tw to answer here too.")
        default: hint("Answer in Claude Code. Start sessions with tw to answer here too.")
        }
        content.addArrangedSubview(buttonRow([
            button("Open Claude Code", #selector(openChat), primary: true),
            button("Dismiss", #selector(dismiss)),
        ]))
    }

    // AskUserQuestion: options for each question, plus a typed answer.
    private func buildChoice() {
        for q in question.questions {
            let text = (q["question"] as? String) ?? ""
            let multi = (q["multiSelect"] as? Bool) ?? false
            content.addArrangedSubview(makeWrappingLabel(text, size: 12, weight: .medium, width: innerWidth))

            let group = NSStackView()
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 3
            var buttons: [NSButton] = []
            for opt in (q["options"] as? [[String: Any]]) ?? [] {
                let label = (opt["label"] as? String) ?? ""
                let b = multi
                    ? FirstMouseButton(checkboxWithTitle: label, target: nil, action: nil)
                    : FirstMouseButton(radioButtonWithTitle: label, target: self, action: #selector(radioPicked(_:)))
                b.font = .systemFont(ofSize: 12)
                group.addArrangedSubview(b)
                buttons.append(b)
                if let desc = opt["description"] as? String, !desc.isEmpty {
                    let d = makeWrappingLabel(desc, size: 10.5, color: .secondaryLabelColor,
                                              width: innerWidth - 20, maxLines: 3)
                    let indent = NSStackView(views: [d])
                    indent.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 2, right: 0)
                    group.addArrangedSubview(indent)
                }
            }
            optionButtons.append(buttons)
            content.addArrangedSubview(group)

            let other = field("Or type your own answer")
            otherFields.append(other)
            content.addArrangedSubview(other)
        }
        content.addArrangedSubview(buttonRow([
            button("Send answer", #selector(submitChoice), primary: true),
            button("Answer in terminal", #selector(terminal)),
        ]))
    }

    // Claude ended its turn with a question: reply in a text field.
    private func buildReply() {
        if !question.body.isEmpty {
            content.addArrangedSubview(makeScrollingText(question.body, size: 11.5, width: innerWidth, maxHeight: 220, markdown: true))
        }
        let f = field("Type your reply, then press Return")
        f.target = self
        f.action = #selector(sendReply)          // Return sends
        f.cell?.sendsActionOnEndEditing = false  // clicking away doesn't
        replyField = f
        content.addArrangedSubview(f)
        var buttons = [button("Send reply", #selector(sendReply), primary: true)]
        if question.source == "web" {
            buttons.append(button("Open chat", #selector(openChat)))
            buttons.append(button("Dismiss", #selector(dismiss)))
        } else if question.live {
            buttons.append(button("Open Claude Code", #selector(openChat)))
            buttons.append(button("Dismiss", #selector(dismiss)))
        } else {
            buttons.append(button("Answer in terminal", #selector(terminal)))
        }
        content.addArrangedSubview(buttonRow(buttons))
    }

    // AppKit groups radio buttons that share a superview and an action,
    // so each question's options need this shared (empty) action.
    @objc private func radioPicked(_ sender: NSButton) {}

    @objc private func allow() { onAction?(question, "allow", [:]) }
    @objc private func deny() { onAction?(question, "deny", [:]) }
    @objc private func terminal() { onAction?(question, "terminal", [:]) }
    @objc private func openChat() { onAction?(question, "open", [:]) }
    @objc private func dismiss() { onAction?(question, "dismiss", [:]) }

    @objc private func sendReply() {
        let text = (replyField?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { NSSound.beep(); return }
        onAction?(question, "reply", ["text": text])
    }

    @objc private func submitChoice() {
        var answers: [String: Any] = [:]
        for (i, q) in question.questions.enumerated() {
            let key = (q["question"] as? String) ?? ""
            let typed = otherFields[i].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let picked = optionButtons[i].filter { $0.state == .on }.map { $0.title }
            if !typed.isEmpty {
                answers[key] = typed
            } else if !picked.isEmpty {
                answers[key] = picked.joined(separator: ", ")
            } else {
                NSSound.beep()   // every question needs an answer
                return
            }
        }
        onAction?(question, "answer", ["answers": answers])
    }
}

// MARK: - Setup: first launch, Claude Code hooks, the Chrome bridge, login item

let claudeSettings = NSHomeDirectory() + "/.claude/settings.json"
let hookMarker = "/.claude-taskbar/claude_hook.py"
let python = "/usr/bin/python3"

enum Setup {
    static var resources: String { Bundle.main.resourcePath ?? "" }

    @discardableResult
    static func run(_ tool: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    /// Python 3 comes with Apple's Command Line Tools, which most Claude Code users already have.
    static func hasCommandLineTools() -> Bool {
        run("/usr/bin/xcode-select", ["-p"]).status == 0
    }

    /// Copies the hook and bridge scripts out of the app, so updating the app updates them too.
    static func installScripts() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        for name in ["claude_hook.py", "channel_server.py", "panel_link.py", "native_host.py", "statusline.py",
                     "usage_poller.py"] {
            let src = resources + "/" + name, dst = baseDir + "/" + name
            guard fm.fileExists(atPath: src) else { continue }
            try? fm.removeItem(atPath: dst)
            try? fm.copyItem(atPath: src, toPath: dst)
        }
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: baseDir + "/native_host.py")
        // Replaced by native messaging; the old localhost bridge, if one outlived an older
        // version of the app, and its folders go away.
        run("/usr/bin/pkill", ["-f", "/.claude-taskbar/web_bridge.py"])
        for old in ["web_bridge.py", "web-out", "answers"] { try? fm.removeItem(atPath: baseDir + "/" + old) }
        installNativeHost()
        installLauncher()
    }

    static let extensionID = "hdlholpbfnbghdhgbdaafdjfnnickejb"   // fixed by the key in manifest.json
    static let nativeHostName = "com.claudetaskbar.bridge"
    static let nativeHostDirs = ["Google/Chrome", "Google/Chrome Beta", "Chromium", "BraveSoftware/Brave-Browser"]

    /// Lets Chrome start native_host.py, for the Tracking Window extension only.
    static func installNativeHost() {
        let manifest: [String: Any] = [
            "name": nativeHostName,
            "description": "Tracking Window: claude.ai tab status and replies",
            "path": baseDir + "/native_host.py",
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) else { return }
        let support = NSHomeDirectory() + "/Library/Application Support/"
        for browser in nativeHostDirs where FileManager.default.fileExists(atPath: support + browser) {
            let dir = support + browser + "/NativeMessagingHosts"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: dir + "/\(nativeHostName).json"), options: .atomic)
        }
    }

    /// The app was called Claude Taskbar until 1.5.0. An old copy can no longer answer (the
    /// peer check only accepts Tracking Window), so move it to the Trash, and keep Open at
    /// Login pointing at this copy. Only a bundle with our id is touched.
    static func retireOldApp() {
        let me = Bundle.main.bundlePath
        for path in ["/Applications/Claude Taskbar.app", NSHomeDirectory() + "/Applications/Claude Taskbar.app"]
        where path != me && FileManager.default.fileExists(atPath: path) {
            guard Bundle(path: path)?.bundleIdentifier == Bundle.main.bundleIdentifier else { continue }
            NSWorkspace.shared.recycle([URL(fileURLWithPath: path)], completionHandler: nil)
        }
        if #available(macOS 13.0, *), SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            try? SMAppService.mainApp.register()
        }
    }

    static let launcherDir = baseDir + "/bin"
    static let launcher = launcherDir + "/tw"
    static let oldLauncher = launcherDir + "/claude-tb"   // kept working for people who already use it
    static let shellProfile = NSHomeDirectory() + "/.zshrc"
    // Appended, not prepended: nothing in our folder can stand in for a system command.
    static let pathLine = "export PATH=\"$PATH:$HOME/.claude-taskbar/bin\"  # Tracking Window (tw)"

    /// `tw` (formerly `claude-tb`) starts Claude Code with the Tracking Window channel, so questions can be
    /// answered in the terminal or the panel.
    static func installLauncher() {
        let fm = FileManager.default
        let config: [String: Any] = ["mcpServers": ["claude-taskbar": [
            "command": python, "args": [baseDir + "/channel_server.py"]]]]
        if let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: baseDir + "/mcp.json"), options: .atomic)
        }
        try? fm.createDirectory(atPath: launcherDir, withIntermediateDirectories: true)
        let script = """
        #!/bin/sh
        # Claude Code with two-way sync to Tracking Window. Takes the same arguments as claude.
        exec claude --mcp-config "$HOME/.claude-taskbar/mcp.json" \\
          --dangerously-load-development-channels server:claude-taskbar "$@"

        """
        for path in [launcher, oldLauncher] {
            try? script.write(toFile: path, atomically: true, encoding: .utf8)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
    }

    /// config.json "blocking": the panel takes questions through the standard PermissionRequest,
    /// PreToolUse and Stop hooks, and Claude Code waits for the answer. Separate from channels:
    /// it doesn't load or enable them. An organization that turned channels off may also want
    /// to restrict this; check with your admin (managed settings can limit hooks).
    static var blocking: Bool {
        get { (readJSON(baseDir + "/config.json")?["blocking"] as? Bool) ?? false }
        set {
            var cfg = readJSON(baseDir + "/config.json") ?? [:]
            cfg["blocking"] = newValue
            if let data = try? JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted]) {
                try? data.write(to: URL(fileURLWithPath: baseDir + "/config.json"), options: .atomic)
            }
        }
    }

    /// config.json "desktop_usage" (opt-in, off by default): the app runs usage_poller.py every
    /// 3 minutes, which reads Claude Code's own login from the Keychain and asks Anthropic's
    /// (undocumented) usage endpoint, so the usage bar works without a terminal session.
    static var desktopUsage: Bool {
        get { (readJSON(baseDir + "/config.json")?["desktop_usage"] as? Bool) ?? false }
        set {
            var cfg = readJSON(baseDir + "/config.json") ?? [:]
            cfg["desktop_usage"] = newValue
            if let data = try? JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted]) {
                try? data.write(to: URL(fileURLWithPath: baseDir + "/config.json"), options: .atomic)
            }
        }
    }

    static var launcherOnPath: Bool {
        let profile = (try? String(contentsOfFile: shellProfile, encoding: .utf8)) ?? ""
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return profile.contains(".claude-taskbar/bin") || path.contains(".claude-taskbar/bin")
    }

    static func setUpTwoWaySync() {
        installLauncher()
        let text = """
        Start Claude Code with tw instead of claude. Permission prompts and Claude's questions then show in the terminal and in the panel at the same time, and you can answer in either one. The other side clears.

        tw takes the same arguments as claude. Claude Code shows a warning about development channels each time it starts; choose "I am using this for local development".

        Sessions started with plain claude still appear in the panel, with questions shown read-only and an Open Claude Code button.

        Multiple-choice questions can only be answered in Claude Code's own picker.
        """
        if launcherOnPath {
            alert("Two-way sync with tw", text + "\n\ntw is ready. Open a new terminal window to use it.")
            return
        }
        let answer = alert("Two-way sync with tw",
                           text + "\n\nAdd tw to your PATH? This adds one line to ~/.zshrc.",
                           buttons: ["Add to PATH", "Not Now"])
        guard answer == .alertFirstButtonReturn else { return }
        var profile = (try? String(contentsOfFile: shellProfile, encoding: .utf8)) ?? ""
        if !profile.isEmpty && !profile.hasSuffix("\n") { profile += "\n" }
        profile += pathLine + "\n"
        do {
            try profile.write(toFile: shellProfile, atomically: true, encoding: .utf8)
            alert("tw is ready", "Open a new terminal window, go to your project and run tw.")
        } catch {
            alert("Couldn't update ~/.zshrc", "Add this line yourself:\n\n" + pathLine)
        }
    }

    /// Older versions ran from launchd agents made by install.sh; the app now does that itself.
    static func removeOldLaunchAgents() {
        for label in ["com.claudetaskbar.bridge", "com.claudetaskbar.widget"] {
            let plist = NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist"
            guard FileManager.default.fileExists(atPath: plist) else { continue }
            let text = (try? String(contentsOfFile: plist, encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(atPath: plist)
            // Stop the old copy, unless that old agent is what started this one.
            if let me = Bundle.main.executablePath, text.contains(me) { continue }
            run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
        }
    }

    static var hooksConnected: Bool {
        ((try? String(contentsOfFile: claudeSettings, encoding: .utf8)) ?? "").contains(hookMarker)
    }

    static var opensAtLogin: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }

    static func setOpensAtLogin(_ on: Bool) {
        guard #available(macOS 13.0, *) else { return }
        if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
    }

    // MARK: Dialogs

    @discardableResult
    static func alert(_ title: String, _ text: String, buttons: [String] = ["OK"],
                      accessory: NSView? = nil) -> NSApplication.ModalResponse {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.icon = NSApp.applicationIconImage
        a.accessoryView = accessory
        for b in buttons { a.addButton(withTitle: b) }
        return a.runModal()
    }

    static func firstRunIfNeeded() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "didFirstRun") else { return }
        d.set(true, forKey: "didFirstRun")
        if hooksConnected { return }   // already set up by an earlier version

        var login: NSButton?
        if #available(macOS 13.0, *) {
            let box = NSButton(checkboxWithTitle: "Open Tracking Window at login", target: nil, action: nil)
            box.state = .on
            login = box
        }
        let answer = alert(
            "Welcome to Tracking Window",
            "To list your Claude Code sessions and let you answer Claude's questions here, Tracking Window adds hooks to ~/.claude/settings.json. Your current settings are backed up first, and you can disconnect at any time from the menu bar icon.",
            buttons: ["Connect to Claude Code", "Not Now"], accessory: login)
        if login?.state == .on { setOpensAtLogin(true) }
        if answer == .alertFirstButtonReturn { connect() }
    }

    static func askForCommandLineTools() {
        let answer = alert(
            "Tracking Window needs Python 3",
            "Python 3 comes with Apple's Command Line Tools. Install them, then open Tracking Window again.",
            buttons: ["Install", "Cancel"])
        if answer == .alertFirstButtonReturn { run("/usr/bin/xcode-select", ["--install"]) }
    }

    static func connect() {
        guard hasCommandLineTools() else { askForCommandLineTools(); return }
        installScripts()
        let r = run(python, [resources + "/install_hooks.py"])
        guard r.status == 0 else {
            alert("Couldn't connect to Claude Code", r.output.trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        alert("Connected to Claude Code",
              "Restart any Claude Code sessions that are already open.\n\nTo answer Claude's questions from the panel as well as the terminal, choose Two-Way Sync with tw from the Tracking Window menu. To follow claude.ai chats, choose Set Up Chrome Extension.")
    }

    static func disconnect() {
        let r = run(python, [resources + "/install_hooks.py", "--remove"])
        if r.status == 0 {
            alert("Disconnected from Claude Code",
                  "Claude Code sessions you start from now on won't report to Tracking Window. Your other hooks and settings are unchanged.")
        } else {
            alert("Couldn't disconnect", r.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Chrome loads unpacked extensions from a folder, so keep one at a fixed path.
    static func setUpChromeExtension() {
        let fm = FileManager.default
        let src = resources + "/chrome-extension", dst = baseDir + "/chrome-extension"
        try? fm.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        try? fm.removeItem(atPath: dst)
        try? fm.copyItem(atPath: src, toPath: dst)
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dst)])
        if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
           let page = URL(string: "chrome://extensions") {
            NSWorkspace.shared.open([page], withApplicationAt: chrome,
                                    configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
        installNativeHost()
        alert("Set up the Chrome extension",
              "Chrome's extensions page and the extension's folder are now open.\n\n1. In Chrome, turn on Developer mode (top right).\n2. Click Load unpacked.\n3. Choose the chrome-extension folder shown in Finder.\n\nSet it up before version 1.2? Remove the old Tracking Window Bridge first (it used a local web server; this one talks to the app directly), then load the folder again.")
    }
}

/// Sends answers to whoever is waiting for them, over a Unix socket only.
///
/// Answers are never written to files: anything running as you could forge a file and
/// approve a permission prompt. The hook, the channel server and the Chrome host connect
/// to this socket and check (panel_link.py) that the peer is this app before trusting
/// what it sends.
///   client -> panel  {"wait": "<question id>"} or {"subscribe": "<id prefix>"}
///   panel -> client  {"id": "<question id>", "answer": {...}}
final class AnswerServer {
    private struct Client { var key = ""; var prefix = false; var buffer = Data(); let source: DispatchSourceRead }
    private var listenSource: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    /// Answers nobody was waiting for yet (a hook or channel reconnecting): kept briefly.
    private var queued: [(id: String, answer: [String: Any], expires: Date)] = []

    func start() {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (i, b) in bytes.enumerated() { raw[i] = b }
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 32) == 0 else { close(fd); return }
        chmod(socketPath, 0o600)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        src.setEventHandler { [weak self] in self?.accept(on: fd) }
        src.resume()
        listenSource = src
    }

    private func accept(on listenFD: Int32) {
        while true {
            let c = Darwin.accept(listenFD, nil, nil)
            guard c >= 0 else { return }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(c, F_SETFL, fcntl(c, F_GETFL) | O_NONBLOCK)
            let src = DispatchSource.makeReadSource(fileDescriptor: c, queue: .main)
            src.setEventHandler { [weak self] in self?.read(from: c) }
            src.setCancelHandler { close(c) }
            clients[c] = Client(source: src)
            src.resume()
        }
    }

    private func read(from fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &chunk, chunk.count)
        guard n > 0, var client = clients[fd] else { drop(fd); return }
        client.buffer.append(contentsOf: chunk[0..<n])
        if client.buffer.count > 65536 { drop(fd); return }
        while let nl = client.buffer.firstIndex(of: 10) {
            let line = client.buffer[client.buffer.startIndex..<nl]
            client.buffer.removeSubrange(client.buffer.startIndex...nl)
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            if let id = obj["wait"] as? String { client.key = id; client.prefix = false }
            if let pre = obj["subscribe"] as? String, !pre.isEmpty { client.key = pre; client.prefix = true }
        }
        clients[fd] = client
        flushQueued()
    }

    private func flushQueued() {
        guard !queued.isEmpty else { return }
        queued = queued.filter { !send($0.id, $0.answer) }
    }

    /// Queued answers that were never picked up; the caller tells the user.
    func expired() -> [String] {
        let now = Date()
        let gone = queued.filter { $0.expires < now }.map { $0.id }
        if !gone.isEmpty { queued.removeAll { $0.expires < now } }
        return gone
    }

    private func drop(_ fd: Int32) {
        clients.removeValue(forKey: fd)?.source.cancel()
    }

    /// Sends the answer to whoever is waiting for this id. If nobody is yet and
    /// `holdFor` > 0, keeps it that long for a client that reconnects. False if not sent now.
    @discardableResult
    func deliver(_ id: String, _ answer: [String: Any], holdFor: TimeInterval = 0) -> Bool {
        if send(id, answer) { return true }
        if holdFor > 0 { queued.append((id, answer, Date().addingTimeInterval(holdFor))) }
        return false
    }

    private func send(_ id: String, _ answer: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: ["id": id, "answer": answer]) else { return false }
        data.append(10)
        var sent = false
        for (fd, c) in clients where !c.key.isEmpty && (c.prefix ? id.hasPrefix(c.key) : id == c.key) {
            let ok = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) } == data.count
            sent = sent || ok
            if !c.prefix || !ok { drop(fd) }
        }
        return sent
    }

    func stop() {
        for fd in Array(clients.keys) { drop(fd) }
        listenSource?.cancel()
        unlink(socketPath)
    }
}

// MARK: - Plan usage footer

let usageFile = baseDir + "/usage.json"

/// A thin rounded bar; blue, then orange past 70%, red past 90%.
final class UsageBar: NSView {
    var fraction: CGFloat = 0 { didSet { needsDisplay = true } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 6) }
    override func draw(_ dirtyRect: NSRect) {
        let track = NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3)
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        track.fill()
        let f = max(0, min(1, fraction))
        guard f > 0 else { return }
        let color: NSColor = f >= 0.9 ? .systemRed : f >= 0.7 ? .systemOrange : .controlAccentColor
        color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: max(6, bounds.width * f), height: bounds.height),
                     xRadius: 3, yRadius: 3).fill()
    }
}

/// The bottom of the panel: how much of the plan's current session (5-hour) limit is used,
/// and the weekly limit. Claude Code shares these only with its status line command, which
/// statusline.py saves to usage.json.
final class UsageFooter: NSView {
    private let title = makeLabel("Current session", size: 11, weight: .medium, color: .secondaryLabelColor)
    private let value = makeLabel("", size: 11, color: .secondaryLabelColor)
    private let bar = UsageBar()
    private let week = makeLabel("", size: 10.5, color: .tertiaryLabelColor)
    private var signature = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        bar.translatesAutoresizingMaskIntoConstraints = false
        value.setContentCompressionResistancePriority(.required, for: .horizontal)
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false
        for v in [rule, title, value, bar, week] { addSubview(v) }
        NSLayoutConstraint.activate([
            rule.topAnchor.constraint(equalTo: topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            title.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 7),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            value.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            value.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            value.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 8),
            bar.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 5),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bar.heightAnchor.constraint(equalToConstant: 6),
            week.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 5),
            week.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            week.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            week.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func resetText(_ epoch: Double) -> String {
        let date = Date(timeIntervalSince1970: epoch)
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(date) ? "h:mm a"
                     : (date.timeIntervalSinceNow < 6 * 86400 ? "EEE h:mm a" : "MMM d")
        return f.string(from: date)
    }

    /// (percent used, reset time) for a window, or nil. A window past its reset counts as 0%.
    private static func window(_ limits: [String: Any], _ key: String) -> (Double, Double)? {
        guard let w = limits[key] as? [String: Any],
              let used = (w["used_percentage"] as? NSNumber)?.doubleValue else { return nil }
        let resets = (w["resets_at"] as? NSNumber)?.doubleValue ?? 0
        return (resets > 0 && resets < Date().timeIntervalSince1970) ? (0, 0) : (used, resets)
    }

    /// Makes the next update() recompute, e.g. after the PRs tab had the footer hidden.
    func reset() { signature = "" }

    /// Reads usage.json; returns true when the footer's size or visibility changed.
    func update() -> Bool {
        let limits = (readJSON(usageFile)?["rate_limits"] as? [String: Any]) ?? [:]
        let session = UsageFooter.window(limits, "five_hour")
        let weekly = UsageFooter.window(limits, "seven_day")
        let sig = "\(String(describing: session))|\(String(describing: weekly))|\(Int(Date().timeIntervalSince1970 / 60))"
        guard sig != signature else { return false }
        signature = sig
        let wasHidden = isHidden
        // The bar shows the current session; without one (not reported yet), the week.
        guard let (used, resets) = session ?? weekly else {
            isHidden = true
            return !wasHidden
        }
        isHidden = false
        title.stringValue = session != nil ? "Current session" : "This week"
        bar.fraction = CGFloat(used / 100)
        value.stringValue = resets > 0 ? "\(Int(used.rounded()))% · resets \(UsageFooter.resetText(resets))"
                                       : "\(Int(used.rounded()))%"
        value.textColor = used >= 90 ? .systemRed : used >= 70 ? .systemOrange : .secondaryLabelColor
        toolTip = "Plan usage reported by Claude Code (same as /usage). Updates whenever a Claude Code session redraws its status line, and every 3 minutes with Show Plan Usage Without a Terminal on."
        if session != nil, let (wUsed, wResets) = weekly {
            week.stringValue = "This week: \(Int(wUsed.rounded()))% used" + (wResets > 0 ? " · resets \(UsageFooter.resetText(wResets))" : "")
            week.isHidden = false
        } else {
            week.stringValue = ""
            week.isHidden = true
        }
        return wasHidden
    }
}

// MARK: - Focusing a Claude Code session

enum SessionFocus {
    /// The terminal device of a process, like /dev/ttys003.
    static func tty(of pid: Int) -> String {
        guard pid > 0 else { return "" }
        let t = Setup.run("/bin/ps", ["-o", "tty=", "-p", "\(pid)"]).output
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("tty") ? "/dev/" + t : ""
    }

    /// Selects the Terminal or iTerm2 tab whose tty is the session's. False if not found.
    static func selectTab(bundle: String, tty: String) -> Bool {
        guard !tty.isEmpty, tty.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "/" }),
              !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else { return false }
        let source: String
        switch bundle {
        case "com.apple.Terminal":
            source = """
            tell application id "com.apple.Terminal"
              repeat with w in windows
                repeat with t in tabs of w
                  if tty of t is "\(tty)" then
                    if miniaturized of w then set miniaturized of w to false
                    set selected of t to true
                    set index of w to 1
                    activate
                    return "ok"
                  end if
                end repeat
              end repeat
            end tell
            return "miss"
            """
        case "com.googlecode.iterm2":
            source = """
            tell application id "com.googlecode.iterm2"
              repeat with w in windows
                repeat with t in tabs of w
                  repeat with s in sessions of t
                    if tty of s is "\(tty)" then
                      select w
                      select t
                      select s
                      activate
                      return "ok"
                    end if
                  end repeat
                end repeat
              end repeat
            end tell
            return "miss"
            """
        default:
            return false
        }
        var error: NSDictionary?
        return NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue == "ok"
    }

    // MARK: Accessibility (Warp, VS Code, Cursor, Ghostty, ...)

    static func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func text(_ el: AXUIElement) -> String {
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { attr(el, $0) as? String }.joined(separator: " ")
    }

    /// Asks once for Accessibility permission, which window switching needs.
    static func trusted() -> Bool {
        if AXIsProcessTrusted() { return true }
        let d = UserDefaults.standard
        guard !d.bool(forKey: "askedAccessibility") else { return false }
        d.set(true, forKey: "askedAccessibility")
        let answer = Setup.alert(
            "Switch to the right window?",
            "To bring forward the exact window and tab of a Claude Code session, Tracking Window needs Accessibility access. macOS will open System Settings: turn on Tracking Window under Privacy & Security > Accessibility.\n\nWithout it, clicking a task just brings its app to the front.",
            buttons: ["Open System Settings", "Not Now"])
        if answer == .alertFirstButtonReturn {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        return false
    }

    static func raiseWindow(app: NSRunningApplication, bundle: String, item: TaskItem) {
        guard trusted() else { return }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        let windows = (attr(axApp, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        // Most specific first: the session's title, then the project folder.
        let needles = [item.title, item.project].map { $0.lowercased() }.filter { $0.count >= 3 }
        for needle in needles {
            for w in windows where (attr(w, kAXTitleAttribute) as? String ?? "").lowercased().contains(needle) {
                raise(w, app: app)
                return
            }
        }
        // Tabbed apps (Warp, Ghostty, WezTerm, VS Code, ...) title the window after the
        // active tab only; look for the session's tab inside each window.
        for w in windows {
            if let tab = findTab(in: w, needles: needles) {
                raise(w, app: app)
                AXUIElementPerformAction(tab, kAXPressAction as CFString)
                return
            }
        }
    }

    static func raise(_ w: AXUIElement, app: NSRunningApplication) {
        if (attr(w, kAXMinimizedAttribute) as? Bool) == true {
            AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(w, kAXMainAttribute as CFString, kCFBooleanTrue)
        app.activate()
    }

    /// A tab-like element (tab, radio button) whose label names the session.
    static func findTab(in root: AXUIElement, needles: [String]) -> AXUIElement? {
        var queue = [root], visited = 0
        while !queue.isEmpty && visited < 1500 {
            let el = queue.removeFirst()
            visited += 1
            let role = attr(el, kAXRoleAttribute) as? String ?? ""
            if ["AXTab", "AXRadioButton", "AXTabButton"].contains(role) || attr(el, "AXSubrole") as? String == "AXTabButton" {
                let label = text(el).lowercased()
                if needles.contains(where: { label.contains($0) }) { return el }
            }
            queue += (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
        return nil
    }
}

// MARK: - Controller

final class Controller: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let answers = AnswerServer()
    private var panelItem: NSMenuItem!
    private var hotKey: EventHotKeyRef?
    private var connectItem: NSMenuItem!
    private var bitbucketItem: NSMenuItem!
    private var disconnectBitbucketItem: NSMenuItem!
    private var bbAccount: BitbucketAccount?
    private var bbToken: String?
    private var bbTokenError: PRFetchError?
    private var bbTokenLoading = false            // a background Keychain read is under way
    private var bbTokenGeneration = 0             // a read started before a settings change is dropped
    private var loginItem: NSMenuItem!
    private var blockingItem: NSMenuItem!
    private var panel: KeyablePanel!
    private let stack = NSStackView()
    private let header = HeaderView(frame: .zero)
    private let cardsStack = NSStackView()
    private let rowsStack = NSStackView()
    private let usageFooter = UsageFooter(frame: .zero)
    // Bitbucket PRs tab
    private let tabBar = TabBarView(frame: .zero)
    private let prFilterBar = PRFilterView(frame: .zero)
    private let prRowsStack = NSStackView()
    private let prFooter = PRFooterView(frame: .zero)
    private var prTab = UserDefaults.standard.bool(forKey: "prTab")
    private var prFilter = UserDefaults.standard.string(forKey: "prFilter") == "mine" ? "mine" : "review"
    private var prSnapshot: PRSnapshot?           // last good lists
    private var prLastError: PRFetchError?
    private var prFailedRepos: [String] = []
    private var prFetching = false
    private var prTimer: Timer?
    private var usageItem: NSMenuItem!
    private var usageTimer: Timer?
    private var usagePolling = false               // one usage_poller.py at a time
    private var prCheckedAt = 0.0                 // when the last fetch finished, good or not
    private var prGeneration = 0                  // results of fetches started before a settings change are dropped
    private var prSignature = ""
    /// PRs removed from the list ("repo#id"). Forgotten once they're closed (see pruneRemoved).
    private var prRemoved = Set(UserDefaults.standard.stringArray(forKey: "prRemoved") ?? [])
    private var restorePRsItem: NSMenuItem!
    private var reviewList: [PullRequest]? { prSnapshot.map { withoutRemoved($0.toReview, prRemoved) } }
    private var mineList: [PullRequest]? { prSnapshot.map { withoutRemoved($0.mine, prRemoved) } }
    private var tabSignature = ""
    private let prFetcher = PRFetcher(transport: urlSessionTransport)
    private var statusItem: NSStatusItem!
    private var collapsed = UserDefaults.standard.bool(forKey: "collapsed")
    private var timer: Timer?
    private var aliveTimer: Timer?    // panel.alive heartbeat, also runs during dialogs

    private var cards: [String: QuestionCard] = [:]
    private var cardOrder: [String] = []
    private var handled: Set<String> = []     // answered or dismissed, hidden right away
    private var seen: Set<String> = []        // for the arrival sound
    private var rowsSignature = ""
    private var sessions: [String: TaskItem] = [:]
    /// Removed tasks: id -> what they looked like when removed. A Claude Code task comes
    /// back when you send it a new prompt; a claude.ai chat when you send a new message.
    private var removed = UserDefaults.standard.dictionary(forKey: "removedTasks") as? [String: String] ?? [:]
    private var restoreItem: NSMenuItem!
    private var followMouse = UserDefaults.standard.object(forKey: "followMouse") as? Bool ?? true
    private var pendingScreen: String?
    private var pendingSince = 0.0

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOtherCopies()
        for d in [codeDir, webDir, questionsDir, channelsDir] {
            try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        // The folder holds prompts, replies and commands; only this user may read it.
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseDir)
        bbAccount = BitbucketSettings.load()   // settings only, so the tab bar can appear; the token is read below
        buildPanel()
        buildStatusItem()
        saveRemoved()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        // The refresh timer pauses while a dialog (NSAlert) is open; the heartbeat must not,
        // or blocking hooks would think the panel quit after 5 s and stop waiting for it.
        let heartbeat = Timer(timeInterval: 1, repeats: true) { _ in
            FileManager.default.createFile(atPath: aliveFile, contents: nil)
        }
        RunLoop.main.add(heartbeat, forMode: .common)
        aliveTimer = heartbeat
        startPRTimer()

        registerHotKey()
        Setup.removeOldLaunchAgents()
        if Setup.hasCommandLineTools() {
            Setup.installScripts()
            // Picks up hooks added in newer versions; writes nothing when already current.
            if Setup.hooksConnected { Setup.run(python, [Setup.resources + "/install_hooks.py"]) }
        }
        answers.start()
        startUsageTimer()
        // After the panel, menu and panel.sock exist: a Keychain prompt (after an ad-hoc update) must not hold them up.
        readBitbucketToken()   // fetches once the token is in
        DispatchQueue.main.async { Setup.firstRunIfNeeded() }
    }

    /// Only one copy runs: the one just opened replaces any other, wherever it lives
    /// (an older version would also copy its older scripts over the current ones).
    private func quitOtherCopies() {
        let me = NSRunningApplication.current
        var others = NSRunningApplication.runningApplications(
            withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0 != me }
        // Builds can differ in bundle id across versions; also match the executable name.
        others += NSWorkspace.shared.runningApplications.filter {
            $0 != me && ["TrackingWindow", "ClaudeTaskbar"].contains($0.executableURL?.lastPathComponent ?? "")
                && !others.contains($0)
        }
        for app in others {
            app.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if !app.isTerminated { app.forceTerminate() } }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Setup.retireOldApp() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        aliveTimer?.invalidate()
        try? FileManager.default.removeItem(atPath: aliveFile)   // hooks stop waiting on us
        answers.stop()
    }

    private func buildPanel() {
        let p = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 40),
                             styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true   // only takes the keyboard when you click a text field
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true

        let fx = NSVisualEffectView(frame: p.contentRect(forFrameRect: p.frame))
        fx.material = .hudWindow
        fx.blendingMode = .behindWindow
        fx.state = .active
        fx.wantsLayer = true
        fx.layer?.cornerRadius = 12
        fx.layer?.masksToBounds = true
        p.contentView = fx

        for s in [stack, cardsStack, rowsStack, prRowsStack] {
            s.orientation = .vertical
            s.alignment = .leading
            s.spacing = 0
            s.translatesAutoresizingMaskIntoConstraints = false
        }
        fx.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: fx.leadingAnchor),
            stack.topAnchor.constraint(equalTo: fx.topAnchor, constant: 2),
            stack.widthAnchor.constraint(equalToConstant: panelWidth),
        ])
        for v in [header, tabBar, cardsStack, rowsStack, prFilterBar, prRowsStack, usageFooter, prFooter] as [NSView] {
            add(v, to: stack)
        }

        header.onClick = { [weak self] in self?.toggleCollapsed() }
        header.onMinimize = { [weak self] in self?.hidePanel() }
        tabBar.onSelect = { [weak self] prs in self?.selectTab(prs) }
        prFilterBar.onSelect = { [weak self] f in self?.selectFilter(f) }
        prFooter.onAction = { [weak self] in self?.prFooterAction() }
        applyVisibility()

        panel = p
        // Start on the screen your mouse is on, at the corner you last left it in.
        place(on: screenUnderMouse() ?? NSScreen.main ?? NSScreen.screens[0])
        NotificationCenter.default.addObserver(self, selector: #selector(panelMoved),
                                               name: NSWindow.didMoveNotification, object: p)
        p.orderFrontRegardless()
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = diamondGlyph()
        statusItem.button?.imagePosition = .imageLeft
        statusItem.button?.title = ""
        let menu = NSMenu()
        let toggle = NSMenuItem(title: "Hide Panel", action: #selector(togglePanel), keyEquivalent: "c")
        toggle.keyEquivalentModifierMask = [.control, .option]   // shown as a hint; the real shortcut is global
        toggle.target = self
        panelItem = toggle
        let follow = NSMenuItem(title: "Follow My Mouse Across Screens", action: #selector(toggleFollow(_:)),
                                keyEquivalent: "")
        follow.target = self
        follow.state = followMouse ? .on : .off
        let quit = NSMenuItem(title: "Quit Tracking Window", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        restoreItem = NSMenuItem(title: "Show Removed Tasks", action: #selector(restoreRemoved),
                                 keyEquivalent: "")
        restoreItem.target = self
        restorePRsItem = NSMenuItem(title: "Show Removed PRs", action: #selector(restoreRemovedPRs), keyEquivalent: "")
        restorePRsItem.target = self
        connectItem = NSMenuItem(title: "Connect to Claude Code", action: #selector(toggleConnect),
                                 keyEquivalent: "")
        connectItem.target = self
        let chrome = NSMenuItem(title: "Set Up Chrome Extension…", action: #selector(setUpChrome),
                                keyEquivalent: "")
        chrome.target = self
        bitbucketItem = NSMenuItem(title: "Connect Bitbucket…", action: #selector(bitbucketSettings), keyEquivalent: "")
        bitbucketItem.target = self
        disconnectBitbucketItem = NSMenuItem(title: "Disconnect Bitbucket", action: #selector(disconnectBitbucket),
                                             keyEquivalent: "")
        disconnectBitbucketItem.target = self
        let sync = NSMenuItem(title: "Two-Way Sync with tw…", action: #selector(setUpSync),
                              keyEquivalent: "")
        sync.target = self
        blockingItem = NSMenuItem(title: "Answer Questions in Panel (Terminal Waits)",
                                  action: #selector(toggleBlocking), keyEquivalent: "")
        blockingItem.target = self
        usageItem = NSMenuItem(title: "Show Plan Usage Without a Terminal", action: #selector(toggleDesktopUsage),
                               keyEquivalent: "")
        usageItem.target = self
        loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        let about = NSMenuItem(title: "About Tracking Window", action: #selector(showAbout), keyEquivalent: "")
        about.target = self

        menu.addItem(toggle)
        menu.addItem(follow)
        menu.addItem(restoreItem)
        menu.addItem(restorePRsItem)
        menu.addItem(.separator())
        menu.addItem(connectItem)
        menu.addItem(blockingItem)
        menu.addItem(usageItem)
        menu.addItem(sync)
        menu.addItem(chrome)
        menu.addItem(bitbucketItem)
        menu.addItem(disconnectBitbucketItem)
        if #available(macOS 13.0, *) { menu.addItem(loginItem) }
        menu.addItem(.separator())
        menu.addItem(about)
        menu.addItem(quit)
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        panelItem.title = panel.isVisible ? "Hide Panel" : "Show Panel"
        connectItem.title = Setup.hooksConnected ? "Disconnect from Claude Code" : "Connect to Claude Code"
        bitbucketItem.title = bbAccount == nil ? "Connect Bitbucket…" : "Bitbucket Settings…"
        disconnectBitbucketItem.isHidden = bbAccount == nil
        restorePRsItem.isHidden = bbAccount == nil
        restorePRsItem.title = prRemoved.isEmpty ? "Show Removed PRs" : "Show Removed PRs (\(prRemoved.count))"
        restorePRsItem.isEnabled = !prRemoved.isEmpty
        loginItem.state = Setup.opensAtLogin ? .on : .off
        blockingItem.state = Setup.blocking ? .on : .off
        usageItem.state = Setup.desktopUsage ? .on : .off
    }

    @objc private func toggleConnect() {
        if Setup.hooksConnected { Setup.disconnect() } else { Setup.connect() }
    }

    // MARK: Bitbucket

    /// Reads the saved settings, then the Keychain token in the background. Called after saving and from
    /// the footer's Try Again; at launch the two halves run separately. Never from a timer.
    func loadBitbucket() {
        bbAccount = BitbucketSettings.load()
        readBitbucketToken()
    }

    /// Reads the token off the main thread (the Keychain may show a prompt and wait for the user), then fetches.
    /// Until it's back, fetchPRs does nothing and the PRs tab shows "Checking Bitbucket…", not an error.
    private func readBitbucketToken() {
        bbToken = nil
        bbTokenError = nil
        bbTokenGeneration += 1
        guard let a = bbAccount else { bbTokenLoading = false; return }
        bbTokenLoading = true
        let generation = bbTokenGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            let result = BitbucketKeychain.read(account: a.email)
            DispatchQueue.main.async { [weak self] in
                guard let self = self, generation == self.bbTokenGeneration else { return }
                self.bbTokenLoading = false
                switch result {
                case .success(let t): self.bbToken = t
                case .failure(let e): self.bbTokenError = e
                }
                if self.prLastError == .keychain { self.prLastError = nil }
                self.fetchPRs()
                self.prSignature = ""
                self.tabSignature = ""
                self.refresh()
            }
        }
    }

    /// After saving settings or disconnecting: start over with the new account, or put the panel back as it was.
    private func bitbucketDidChange() {
        prGeneration += 1   // drop results of a fetch still running for the old settings
        prFetching = false
        prSnapshot = nil
        prLastError = nil
        prFailedRepos = []
        prCheckedAt = 0
        prSignature = ""
        tabSignature = ""
        prRowsStack.arrangedSubviews.forEach { prRowsStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        if bbAccount == nil {
            prTab = false
            UserDefaults.standard.set(false, forKey: "prTab")
            usageFooter.reset()
        }
        startPRTimer()
        fetchPRs()
        applyVisibility()
        refresh()
        resizePanel()
    }

    private func startPRTimer() {
        prTimer?.invalidate()
        prTimer = nil
        guard bbAccount != nil else { return }
        prTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.fetchPRs() }
    }

    /// Fetches both lists in the background with the token read at launch. Never touches the Keychain.
    func fetchPRs() {
        guard let account = bbAccount, !prFetching else { return }
        guard let token = bbToken else {
            if !bbTokenLoading { prLastError = bbTokenError ?? .keychain }   // still reading: not an error yet
            return
        }
        prFetching = true
        let generation = prGeneration
        prFetcher.fetch(account, token: token) { [weak self] snapshot in
            DispatchQueue.main.async {
                guard let self = self, generation == self.prGeneration else { return }
                self.prFetching = false
                self.prCheckedAt = snapshot.fetchedAt
                if snapshot.error == nil { self.prSnapshot = snapshot }
                let pruned = pruneRemoved(self.prRemoved, after: snapshot)
                if pruned != self.prRemoved { self.prRemoved = pruned; self.savePRRemoved() }
                self.prLastError = snapshot.error
                self.prFailedRepos = snapshot.failedRepos
            }
        }
    }

    private var showingPRs: Bool { prTab && bbAccount != nil }

    /// The login or token is unusable: hide counts and lists, the footer says why.
    private var prCredentialError: Bool { prLastError == .auth || prLastError == .keychain }

    private func applyVisibility() {
        let prs = showingPRs
        tabBar.isHidden = bbAccount == nil
        rowsStack.isHidden = collapsed || prs
        prFilterBar.isHidden = collapsed || !prs || prCredentialError
        prRowsStack.isHidden = collapsed || !prs
        prFooter.isHidden = !prs
        if prs { usageFooter.isHidden = true }
    }

    private func selectTab(_ prs: Bool) {
        guard prs != prTab else { return }
        prTab = prs
        UserDefaults.standard.set(prs, forKey: "prTab")
        if prs {
            if Date().timeIntervalSince1970 - prCheckedAt > 60 { fetchPRs() }
        } else {
            usageFooter.reset()
        }
        prSignature = ""
        tabSignature = ""
        applyVisibility()
        refresh()
        resizePanel()
    }

    private func selectFilter(_ f: String) {
        guard f != prFilter else { return }
        prFilter = f
        UserDefaults.standard.set(f, forKey: "prFilter")
        prSignature = ""
        refresh()
    }

    private func prFooterAction() {
        if prLastError == .keychain {
            prLastError = nil
            loadBitbucket()   // the user asked: read the Keychain again (in the background; it fetches when done)
        } else {
            fetchPRs()
        }
        prSignature = ""
        refresh()
    }

    /// Waits for an asynchronous check. Safe on the main thread: URLSession calls back on its own queue.
    private func waitFor<T>(_ start: (@escaping (T) -> Void) -> Void) -> T? {
        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: T?
        start { v in lock.lock(); result = v; lock.unlock(); sem.signal() }
        guard sem.wait(timeout: .now() + 25) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return result
    }

    private static let bbTokenPage = URL(string: "https://id.atlassian.com/manage-profile/security/api-tokens")!
    private static let bbScopes = "read:user:bitbucket, read:workspace:bitbucket, read:repository:bitbucket and read:pullrequest:bitbucket"

    private func bbLabel(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func bbStack(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for v in views where (v as? NSTextField)?.isEditable == true || v is NSPopUpButton {
            v.widthAnchor.constraint(equalToConstant: 340).isActive = true
        }
        stack.setFrameSize(stack.fittingSize)
        return stack
    }

    /// Three steps: account (email + token) → workspace (picked from the list Bitbucket returns) → repos (checkboxes).
    /// If a list can't be fetched, that step falls back to typing.
    @objc func bitbucketSettings() {
        let old = bbAccount
        var email = old?.email ?? ""
        var typedToken = ""
        var token = "", uuid = ""
        var workspaces: [BitbucketChoice]? = nil   // nil: couldn't list, type it
        var workspace = old?.workspace ?? ""
        var repos = old?.repos ?? []
        var typedRepos: [String]? = nil            // set when the repo list couldn't be fetched
        var step = 1

        while true {
            switch step {
            case 1:
                let emailField = NSTextField(string: email)
                emailField.placeholderString = "you@company.com"
                let tokenField = NSSecureTextField(string: typedToken)
                tokenField.placeholderString = old == nil ? "Atlassian API token" : "Leave blank to keep the saved token"
                let r = Setup.alert(old == nil ? "Connect Bitbucket" : "Bitbucket Settings",
                                    "Sign in with your Atlassian email and an API token. To make one, click Get a Token…, choose \"Create API token with scopes\", pick Bitbucket, and tick \(Self.bbScopes). Copy the token and paste it here. It's stored in your Keychain.",
                                    buttons: ["Next", "Cancel", "Get a Token…"],
                                    accessory: bbStack([bbLabel("Atlassian email"), emailField, bbLabel("API token"), tokenField]))
                email = emailField.stringValue.trimmingCharacters(in: .whitespaces)
                typedToken = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if r == .alertThirdButtonReturn { NSWorkspace.shared.open(Self.bbTokenPage); continue }
                guard r == .alertFirstButtonReturn else { return }
                if email.isEmpty { Setup.alert("Email needed", "Enter the email you sign in to Bitbucket with."); continue }
                token = typedToken
                if token.isEmpty, old != nil, let t = bbToken { token = t }
                if token.isEmpty, let o = old, case .success(let saved) = BitbucketKeychain.read(account: o.email) { token = saved }
                if token.isEmpty { Setup.alert("API token needed", "Paste your Atlassian API token. Click Get a Token… to make one."); continue }
                guard let login: Result<String, PRFetchError> = waitFor({ done in
                    checkLogin(email: email, token: token, transport: urlSessionTransport, done: done)
                }), case .success(let id) = login else {
                    Setup.alert("Couldn't sign in to Bitbucket",
                                "Check the email and the API token, and that the token has the scopes \(Self.bbScopes).")
                    continue
                }
                uuid = id
                let (e, t) = (email, token)
                switch waitFor({ done in listWorkspaces(email: e, token: t, transport: urlSessionTransport, done: done) }) {
                case .success(let list)? where !list.isEmpty: workspaces = list
                default: workspaces = nil
                }
                if let list = workspaces, !list.contains(where: { $0.slug == workspace }) { workspace = list[0].slug }
                step = workspaces?.count == 1 ? 3 : 2

            case 2:
                let accessory: NSStackView
                var popup: NSPopUpButton?
                var field: NSTextField?
                var text = "Choose the workspace your repos are in."
                if let list = workspaces {
                    let p = NSPopUpButton(frame: .zero, pullsDown: false)
                    for w in list { p.addItem(withTitle: w.name == w.slug ? w.slug : "\(w.name) (\(w.slug))") }
                    p.selectItem(at: list.firstIndex { $0.slug == workspace } ?? 0)
                    popup = p
                    accessory = bbStack([bbLabel("Workspace"), p])
                } else {
                    let f = NSTextField(string: workspace)
                    f.placeholderString = "e.g. acme for bitbucket.org/acme"
                    field = f
                    text = "Couldn't list your workspaces (the token may be missing read:workspace:bitbucket). Type the workspace ID: it's the first part of a repo's address, bitbucket.org/<workspace>/<repo>."
                    accessory = bbStack([bbLabel("Workspace"), f])
                }
                let r = Setup.alert("Choose a workspace", text, buttons: ["Next", "Back", "Cancel"], accessory: accessory)
                if let p = popup, let list = workspaces { workspace = list[p.indexOfSelectedItem].slug }
                if let f = field { workspace = f.stringValue.trimmingCharacters(in: .whitespaces) }
                if r == .alertSecondButtonReturn { step = 1; continue }
                guard r == .alertFirstButtonReturn else { return }
                if workspace.isEmpty { continue }
                step = 3

            default:
                let (ws, e, t) = (workspace, email, token)
                var available: [BitbucketChoice]?
                if typedRepos == nil, case .success(let list)? = waitFor({ done in
                    listRepos(workspace: ws, email: e, token: t, transport: urlSessionTransport, done: done)
                }), !list.isEmpty { available = list }
                let picker = available.map { BitbucketRepoPicker($0, selected: Set(repos)) }
                let field = NSTextField(string: repos.joined(separator: ", "))
                field.placeholderString = "web-app, api, scanner"
                let r = Setup.alert("Choose repos",
                                    picker != nil
                                        ? "Tick the repos where you review PRs in \(workspace). Your own open PRs are found across the whole workspace."
                                        : "Couldn't list the repos in \(workspace). Type their names, separated by commas.",
                                    buttons: ["Save", "Back", "Cancel"],
                                    accessory: picker?.view ?? bbStack([bbLabel("Repos (comma-separated)"), field]))
                repos = picker?.selected ?? parseRepoList(field.stringValue)
                typedRepos = picker == nil ? repos : nil
                if r == .alertSecondButtonReturn { typedRepos = nil; step = workspaces?.count == 1 ? 1 : 2; continue }
                guard r == .alertFirstButtonReturn else { return }
                if repos.isEmpty { Setup.alert("No repos picked", "Pick at least one repo."); typedRepos = nil; continue }
                if repos.count > 50 {
                    let choice = Setup.alert("That's a lot of repos",
                                             "Checking more than 50 repos every 5 minutes can hit Bitbucket's limit of about 1,000 requests an hour.",
                                             buttons: ["Continue", "Edit Repos"])
                    if choice != .alertFirstButtonReturn { typedRepos = nil; continue }
                }
                let account = BitbucketAccount(email: email, workspace: workspace, repos: repos, userUUID: uuid)
                if picker == nil {   // typed names: check they exist
                    let bad: [String] = waitFor({ done in
                        checkRepos(account, token: t, transport: urlSessionTransport, done: done)
                    }) ?? repos
                    if !bad.isEmpty {
                        let choice = Setup.alert("Some repos couldn't be reached",
                                                 "Bitbucket didn't find or let you read: \(bad.joined(separator: ", ")). Check the spelling and the workspace.",
                                                 buttons: ["Save Anyway", "Edit Repos"])
                        if choice != .alertFirstButtonReturn { typedRepos = nil; continue }
                    }
                }
                // Save: the token goes to the Keychain only, under the (possibly new) email.
                if !typedToken.isEmpty || old?.email != email {
                    guard BitbucketKeychain.save(token, account: email) else {
                        Setup.alert("Couldn't save the token", "The Keychain refused the item. Try again.")
                        continue
                    }
                }
                if let o = old, o.email != email { BitbucketKeychain.delete(account: o.email) }
                BitbucketSettings.save(account)
                loadBitbucket()
                bitbucketDidChange()
                return
            }
        }
    }

    @objc func disconnectBitbucket() {
        let r = Setup.alert("Disconnect Bitbucket?", "The saved token and settings are removed from this Mac.",
                            buttons: ["Disconnect", "Cancel"])
        guard r == .alertFirstButtonReturn else { return }
        if let email = bbAccount?.email ?? BitbucketSettings.load()?.email { BitbucketKeychain.delete(account: email) }
        BitbucketSettings.clear()
        bbAccount = nil
        bbToken = nil
        bbTokenError = nil
        bbTokenLoading = false
        bbTokenGeneration += 1   // drop a Keychain read still under way
        prRemoved.removeAll()
        savePRRemoved()
        bitbucketDidChange()   // Task 4 also switches the panel to the Claude tab
    }

    @objc private func setUpChrome() { Setup.setUpChromeExtension() }

    @objc private func setUpSync() { Setup.setUpTwoWaySync() }

    @objc private func toggleBlocking() { Setup.blocking.toggle() }

    // MARK: Plan usage without a terminal

    @objc private func toggleDesktopUsage() {
        if Setup.desktopUsage {
            Setup.desktopUsage = false
            startUsageTimer()
            return
        }
        let text = """
        Claude Code shares plan usage only with a terminal session's status line, so if you only use the Claude desktop app the usage bar stays empty.

        With this on, Tracking Window checks your usage every 3 minutes: it reads Claude Code's own login from your Keychain and asks Anthropic's usage endpoint (the same numbers as /usage). The login stays on this Mac and is never saved anywhere else. The endpoint isn't documented, so it may stop working without notice.

        The terminal login it reads expires every few hours. When it does, Tracking Window runs one tiny claude -p call (Haiku, at most once per 30 minutes) so Claude Code renews it; that uses a sliver of your plan. If the terminal is logged out, run claude auth login once.
        """
        guard Setup.alert("Show plan usage without a terminal?", text, buttons: ["Turn On", "Cancel"])
                == .alertFirstButtonReturn else { return }
        Setup.desktopUsage = true
        startUsageTimer()
    }

    /// Runs usage_poller.py now and every 3 minutes while "desktop_usage" is on; stops otherwise.
    private func startUsageTimer() {
        usageTimer?.invalidate()
        usageTimer = nil
        guard Setup.desktopUsage else { return }
        pollUsage()
        usageTimer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in self?.pollUsage() }
    }

    /// Off the main thread: the script may wait on the network, the Keychain or a renewal call.
    /// The panel picks up usage.json on its next refresh.
    private func pollUsage() {
        guard !usagePolling, Setup.hasCommandLineTools() else { return }
        usagePolling = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            Setup.run(python, [baseDir + "/usage_poller.py"])
            DispatchQueue.main.async { self?.usagePolling = false }
        }
    }

    @objc private func toggleLogin() { Setup.setOpensAtLogin(!Setup.opensAtLogin) }

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    private func add(_ v: NSView, to s: NSStackView) {
        s.addArrangedSubview(v)
        v.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
    }

    // MARK: Refresh

    private func refresh() {
        // Tell the hooks the panel is up, so they wait for answers here.
        FileManager.default.createFile(atPath: aliveFile, contents: nil)
        followMouseIfNeeded()
        let lost = answers.expired()
        if !lost.isEmpty {
            lost.forEach { handled.remove($0) }   // show the card again
            DispatchQueue.main.async {
                Setup.alert("Your answer didn't reach Claude Code",
                            "Claude Code stopped waiting for this question before the answer arrived. If the card is still shown, answer it again; otherwise answer in Claude Code.")
            }
        }

        var items = loadItems(dir: codeDir, source: "code", maxAge: 12 * 3600)
        items += loadItems(dir: webDir, source: "web", maxAge: 150)   // tabs heartbeat every 20–60s

        // Questions: from Claude Code hooks, plus claude.ai chats that ended with a question.
        var questions = loadCodeQuestions()
        for item in items where item.source == "web" && item.state == "done" && endsWithQuestion(item.last) {
            questions.append(Question(
                id: "web-\(item.id)-\(item.last.hashValue)", kind: "reply", source: "web",
                title: item.title.isEmpty ? "Claude asked you something" : item.title,
                body: item.last, questions: [], sessionId: "",
                tabId: item.id, tabURL: item.url))
        }
        questions = questions.filter { !handled.contains($0.id) }

        // Sessions with an open question show as needing you.
        let askingSessions = Set(questions.map { $0.sessionId }.filter { !$0.isEmpty })
            .union(items.filter { item in item.source == "code" && item.pid > 0 &&
                                  questions.contains { $0.claudePid == item.pid } }.map { $0.id })
        let askingTabs = Set(questions.map { $0.tabId }.filter { !$0.isEmpty })
        for i in items.indices where askingSessions.contains(items[i].id) || askingTabs.contains(items[i].id) {
            items[i].state = "waiting"
        }
        items.sort { a, b in
            rank(a.state) != rank(b.state) ? rank(a.state) < rank(b.state) : a.updated > b.updated
        }
        sessions = Dictionary(items.filter { $0.source == "code" }.map { ($0.id, $0) },
                              uniquingKeysWith: { a, _ in a })
        items = applyRemoved(items)

        let running = items.filter { $0.state == "running" }.count
        let waiting = items.filter { $0.state == "waiting" }.count
        let needYou = max(waiting, questions.count)
        let active = running + needYou
        let barTitle = active == 0 ? "" : " \(active)"
        if statusItem.button?.title != barTitle { statusItem.button?.title = barTitle }

        var counts: [String] = []
        if needYou > 0 { counts.append("\(needYou) need\(needYou == 1 ? "s" : "") you") }
        if running > 0 { counts.append("\(running) working") }
        let summary = counts.isEmpty ? "Tracking Window" : counts.joined(separator: ", ")
        if header.label.stringValue != summary { header.label.stringValue = summary }
        let chevron = collapsed ? "Show list" : "Hide list"
        if header.chevron.stringValue != chevron { header.chevron.stringValue = chevron }

        let cardsChanged = updateCards(questions)
        let rowsChanged = updateRows(items)
        let usageChanged = showingPRs ? false : usageFooter.update()
        let tabChanged = updateTabBar(claudeCount: active)
        let prChanged = updatePRViews()
        if cardsChanged || rowsChanged || usageChanged || tabChanged || prChanged { resizePanel() }
    }

    /// Adds new question cards and removes answered ones, keeping the rest as they are
    /// so a half-typed answer or a picked option survives refreshes.
    private func updateCards(_ questions: [Question]) -> Bool {
        let shown = Array(questions.prefix(maxCards))
        let ids = shown.map { $0.id } + (questions.count > maxCards ? ["more-\(questions.count)"] : [])
        guard ids != cardOrder else { return false }

        var newArrival = false
        for q in shown where cards[q.id] == nil {
            let card = QuestionCard(question: q)
            card.onAction = { [weak self] q, action, payload in self?.answer(q, action, payload) }
            cards[q.id] = card
            if !seen.contains(q.id) { seen.insert(q.id); newArrival = true }
        }
        let keep = Set(shown.map { $0.id })
        for id in cards.keys where !keep.contains(id) { cards[id] = nil }

        cardsStack.arrangedSubviews.forEach { cardsStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        for q in shown { if let card = cards[q.id] { add(card, to: cardsStack) } }
        if questions.count > maxCards {
            add(note("\(questions.count - maxCards) more questions waiting"), to: cardsStack)
        }
        cardOrder = ids

        if newArrival {
            NSSound(named: "Glass")?.play()
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
        return true
    }

    private func updateRows(_ items: [TaskItem]) -> Bool {
        let sig = "\(collapsed)\n" + items.map {
            "\($0.id)|\($0.state)|\($0.title)|\($0.prompt)|\($0.detail)|\(ageText($0.updated))|\($0.agents)"
        }.joined(separator: "\n")
        guard sig != rowsSignature else { return false }
        rowsSignature = sig

        rowsStack.arrangedSubviews.forEach { rowsStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        if items.isEmpty {
            add(note("No Claude tasks right now. Start Claude Code or open claude.ai."), to: rowsStack)
        }
        for item in items.prefix(maxRows) {
            let row = RowView(item: item)
            row.onClick = { [weak self] in self?.open(item) }
            row.onRemove = { [weak self] in self?.remove(item) }
            add(row, to: rowsStack)
        }
        if items.count > maxRows { add(note("\(items.count - maxRows) more not shown"), to: rowsStack) }
        return true
    }

    private func updateTabBar(claudeCount: Int) -> Bool {
        guard bbAccount != nil else { return false }
        let review = prCredentialError ? nil : reviewList?.count
        let mine = prCredentialError ? nil : mineList?.count
        let sig = "\(claudeCount)|\(String(describing: review))|\(String(describing: mine))|\(prTab)"
        guard sig != tabSignature else { return false }
        tabSignature = sig
        tabBar.update(claudeCount: claudeCount, review: review, mine: mine, prTab: prTab)
        return true
    }

    /// Rebuilds the PRs tab only when something shown changed (ages included, so they tick over).
    private func updatePRViews() -> Bool {
        guard showingPRs else { return false }
        let now = Date().timeIntervalSince1970
        // prFooterText shows the latest error, with the time of the last good lists.
        var shown = prSnapshot
        if let e = prLastError {
            shown = PRSnapshot(toReview: [], mine: [], failedRepos: prFailedRepos, error: e, fetchedAt: now)
        }
        let footer = prFooterText(shown, lastGood: prSnapshot?.fetchedAt, now: now)
        let action = prLastError == .keychain ? "Try Again" : (prFetching ? "Refreshing…" : "Refresh")
        let hideLists = prCredentialError
        let list = prFilter == "mine" ? (mineList ?? []) : (reviewList ?? [])
        let sig = "\(collapsed)|\(prFilter)|\(footer)|\(action)|\(hideLists)|\(prSnapshot == nil)|\(prLastError == nil)|"
            + "\(reviewList?.count ?? 0)|\(mineList?.count ?? 0)\n"
            + list.prefix(maxRows).map {
                "\($0.repo)#\($0.id)|\($0.title)|\($0.author)|\($0.approvals)|\($0.changesRequested)|\(ageText($0.updated))"
            }.joined(separator: "\n")
        guard sig != prSignature else { return false }
        prSignature = sig

        prFooter.update(text: footer, action: action)
        prFilterBar.update(filter: prFilter, review: reviewList?.count, mine: mineList?.count)
        applyVisibility()
        prRowsStack.arrangedSubviews.forEach { prRowsStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        if hideLists { return true }
        guard prSnapshot != nil else {
            if prLastError == nil { add(note("Checking Bitbucket…"), to: prRowsStack) }
            else if prLastError == .network || prLastError == .rateLimited { add(note("Couldn't load pull requests yet."), to: prRowsStack) }
            return true
        }
        if list.isEmpty {
            add(note(prFilter == "mine" ? "You have no open PRs." : "Nothing waiting for your review."), to: prRowsStack)
        }
        let kind = prFilter
        for pr in list.prefix(maxRows) {
            let row = PRRowView(pr: pr, list: kind)
            row.onClick = {
                guard let url = URL(string: pr.url), url.scheme == "https" else { return }
                NSWorkspace.shared.open(url)
            }
            row.onRemove = { [weak self] in self?.removePR(pr) }
            add(row, to: prRowsStack)
        }
        if list.count > maxRows { add(note("\(list.count - maxRows) more not shown"), to: prRowsStack) }
        return true
    }

    private func resizePanel() {
        stack.layoutSubtreeIfNeeded()
        var h = ceil(stack.fittingSize.height) + 6
        var top = panel.frame.maxY
        var x = panel.frame.minX
        // The panel grows down from its top edge. If that would run past the bottom of the
        // screen (e.g. it was placed low, or on a taller display), move it up rather than
        // squeezing it; only a panel taller than the whole screen gets shortened.
        if let vf = (panel.screen ?? NSScreen.main)?.visibleFrame {
            h = min(h, vf.height - 16)
            if top - h < vf.minY + 8 { top = vf.minY + 8 + h }
            top = min(top, vf.maxY)
            x = min(max(x, vf.minX), vf.maxX - panelWidth)
        }
        panel.setFrame(NSRect(x: x, y: top - h, width: panelWidth, height: h), display: true)
    }

    private func note(_ text: String) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        let l = makeLabel(text, size: 11, color: .secondaryLabelColor)
        box.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            l.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -12),
            l.topAnchor.constraint(equalTo: box.topAnchor, constant: 5),
            l.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -7),
        ])
        return box
    }

    // MARK: Removing tasks

    private func removalMarker(_ item: TaskItem) -> String {
        if item.source == "code" { return "prompt-\(item.promptCount)" }
        // A chat removed mid-reply only returns after that reply ends and you send another.
        return item.state == "running" ? "web-running" : "web"
    }

    private func remove(_ item: TaskItem) {
        removed[item.id] = removalMarker(item)
        saveRemoved()
        rowsSignature = ""
        refresh()
    }

    /// Hides removed tasks, and brings one back once you've asked it something new.
    private func applyRemoved(_ items: [TaskItem]) -> [TaskItem] {
        guard !removed.isEmpty else { return items }
        var changed = false
        let present = Set(items.map { $0.id })
        for id in removed.keys where !present.contains(id) {   // session or tab is gone for good
            removed[id] = nil
            changed = true
        }
        let visible = items.filter { item in
            guard let marker = removed[item.id] else { return true }
            if marker == "web-running" && item.state != "running" {
                removed[item.id] = "web"
                changed = true
                return false
            }
            let askedAgain = item.source == "web" ? (marker == "web" && item.state == "running")
                                                  : marker != removalMarker(item)
            if askedAgain {
                removed[item.id] = nil
                changed = true
                return true
            }
            return false
        }
        if changed { saveRemoved() }
        return visible
    }

    private func removePR(_ pr: PullRequest) {
        prRemoved.insert(prKey(pr))
        savePRRemoved()
        prSignature = ""
        tabSignature = ""
        refresh()
    }

    private func savePRRemoved() {
        UserDefaults.standard.set(Array(prRemoved).sorted(), forKey: "prRemoved")
        prSignature = ""
        tabSignature = ""
    }

    @objc private func restoreRemovedPRs() {
        prRemoved.removeAll()
        savePRRemoved()
        refresh()
    }

    private func saveRemoved() {
        UserDefaults.standard.set(removed, forKey: "removedTasks")
        restoreItem?.title = removed.isEmpty ? "Show Removed Tasks" : "Show Removed Tasks (\(removed.count))"
        restoreItem?.isEnabled = !removed.isEmpty
    }

    @objc private func restoreRemoved() {
        removed.removeAll()
        saveRemoved()
        rowsSignature = ""
        refresh()
    }

    // MARK: Answers

    private func answer(_ q: Question, _ action: String, _ payload: [String: Any]) {
        if q.source == "web" {
            switch action {
            case "reply":
                // To the Chrome extension's native host, which types it into the tab.
                guard answers.deliver("web:\(q.tabId)", payload) else {
                    Setup.alert("Couldn't send the reply",
                                "The Tracking Window extension isn't connected. Reload it in chrome://extensions, or choose Set Up Chrome Extension from the menu bar icon.")
                    return
                }
                handled.insert(q.id)
            case "open":
                focusClaudeTab(q.tabURL)
                return
            default:
                handled.insert(q.id)
            }
        } else {
            switch action {
            case "open":
                if let session = session(for: q) { open(session) }
                return
            case "dismiss":
                // Only hides the card; the question stays open in Claude Code.
                handled.insert(q.id)
                if !q.live && !q.path.isEmpty { try? FileManager.default.removeItem(atPath: q.path) }
            default:
                var ans = payload
                ans["action"] = action
                ans["shown"] = shownHash(q)   // the answer counts only for exactly this content
                // To the waiting hook or channel, never via a file. If it's reconnecting,
                // the answer is held briefly; refresh() reports it if it's never picked up.
                answers.deliver(q.id, ans, holdFor: 15)
                handled.insert(q.id)
                if action == "terminal", let session = session(for: q) { open(session) }
            }
        }
        panel.makeFirstResponder(nil)
        if action != "terminal" { returnFocus() }
        refresh()
    }

    /// What the card showed; the hook and channel accept an answer only if this matches
    /// what they asked (panel_link.shown_hash), so editing a card's file voids the answer.
    private func shownHash(_ q: Question) -> String {
        var parts = [q.title, q.summary, q.body]
        for item in q.questions {
            parts.append((item["question"] as? String) ?? "")
            for opt in (item["options"] as? [[String: Any]]) ?? [] { parts.append((opt["label"] as? String) ?? "") }
        }
        // Each field carries its length, so text can't move from one field to the next
        // and keep the same hash. Must match panel_link.py's shown_hash.
        let data = parts.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(data.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Cards from the channel know the Claude Code process, not the session id.
    private func session(for q: Question) -> TaskItem? {
        if let s = sessions[q.sessionId] { return s }
        guard q.claudePid > 0 else { return nil }
        return sessions.values.first { $0.pid == q.claudePid }
    }

    /// Typing an answer gives the panel the keyboard; hand it back to the app you were in.
    private func returnFocus() {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front != NSRunningApplication.current,
              let url = front.bundleURL else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg, completionHandler: nil)
    }

    // MARK: Opening things

    private func open(_ item: TaskItem) {
        if item.source == "web" {
            focusClaudeTab(item.url)
            return
        }
        let bundle = !item.appBundle.isEmpty ? item.appBundle : (termBundles[item.term] ?? "")
        guard !bundle.isEmpty,
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return }
        // Terminal and iTerm2 can select the exact tab running this session.
        if SessionFocus.selectTab(bundle: bundle, tty: SessionFocus.tty(of: item.pid)) { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { app, _ in
            guard let app = app else { return }
            // Other apps: bring forward the window showing this session (needs Accessibility).
            DispatchQueue.main.async { SessionFocus.raiseWindow(app: app, bundle: bundle, item: item) }
        }
    }

    /// Brings the existing Chrome tab forward; opens the chat in the default browser if it isn't found.
    private func focusClaudeTab(_ urlString: String) {
        guard let url = URL(string: urlString), url.scheme == "https", url.host == "claude.ai" else { return }
        let safe = urlString.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "")
        let source = """
        if application "Google Chrome" is running then
          tell application "Google Chrome"
            repeat with w in windows
              set i to 0
              repeat with t in tabs of w
                set i to i + 1
                if (URL of t) is "\(safe)" then
                  set active tab index of w to i
                  set index of w to 1
                  activate
                  return "ok"
                end if
              end repeat
            end repeat
          end tell
        end if
        return "miss"
        """
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if result?.stringValue != "ok" { NSWorkspace.shared.open(url) }
    }

    private func toggleCollapsed() {
        collapsed.toggle()
        UserDefaults.standard.set(collapsed, forKey: "collapsed")
        applyVisibility()
        rowsSignature = ""
        prSignature = ""
        refresh()
        resizePanel()
    }

    // MARK: Screens

    private func screenID(_ screen: NSScreen?) -> String {
        guard let screen = screen else { return "" }
        let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        return n.map { "\($0)" } ?? "\(screen.frame)"
    }

    private func screenUnderMouse() -> NSScreen? {
        let m = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(m, $0.frame, false) }
    }

    /// Puts the panel on a screen at the same distance from its top-right corner
    /// as you last left it, so it lands in the same spot on every screen.
    private func place(on screen: NSScreen) {
        let d = UserDefaults.standard
        let right = d.object(forKey: "offsetRight") == nil ? 16 : d.double(forKey: "offsetRight")
        let top = d.object(forKey: "offsetTop") == nil ? 16 : d.double(forKey: "offsetTop")
        let vf = screen.visibleFrame
        let h = panel.frame.height
        let x = min(max(vf.maxX - right - panelWidth, vf.minX), vf.maxX - panelWidth)
        let maxY = min(max(vf.maxY - top, vf.minY + h), vf.maxY)
        panel.setFrame(NSRect(x: x, y: maxY - h, width: panelWidth, height: h), display: true)
    }

    /// Moves the panel to the screen your mouse has rested on for a moment.
    private func followMouseIfNeeded() {
        guard followMouse, panel.isVisible, NSScreen.screens.count > 1 else { return }
        if let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor { return }  // you're typing
        if NSEvent.pressedMouseButtons != 0 { return }                                       // mid-drag
        guard let target = screenUnderMouse() else { return }
        let id = screenID(target)
        if id == screenID(panel.screen) { pendingScreen = nil; return }
        let now = Date().timeIntervalSince1970
        if pendingScreen != id { pendingScreen = id; pendingSince = now; return }
        if now - pendingSince >= 0.8 {
            place(on: target)
            pendingScreen = nil
        }
    }

    @objc private func panelMoved() {
        guard let vf = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        UserDefaults.standard.set(vf.maxX - panel.frame.maxX, forKey: "offsetRight")
        UserDefaults.standard.set(vf.maxY - panel.frame.maxY, forKey: "offsetTop")
    }

    @objc private func toggleFollow(_ sender: NSMenuItem) {
        followMouse.toggle()
        UserDefaults.standard.set(followMouse, forKey: "followMouse")
        sender.state = followMouse ? .on : .off
    }

    /// Opening the app again (Spotlight, Finder, Launchpad) brings the panel back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    private func showPanel() {
        guard !panel.isVisible else { return }
        if followMouse, let screen = screenUnderMouse() { place(on: screen) }
        panel.orderFrontRegardless()
    }

    private func hidePanel() {
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        let d = UserDefaults.standard
        if !d.bool(forKey: "toldHowToShow") {
            d.set(true, forKey: "toldHowToShow")
            Setup.alert("Panel hidden",
                        "To show it again, press Control-Option-C, click the Tracking Window icon in the menu bar, or open Tracking Window from Spotlight.\n\nIt also comes back by itself when Claude asks you a question.")
        }
    }

    /// Control-Option-C shows or hides the panel from any app. Carbon hot keys
    /// need no Accessibility permission.
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData = userData else { return noErr }
            let me = Unmanaged<Controller>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { me.togglePanelFromKey() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let id = EventHotKeyID(signature: OSType(0x43544B42), id: 1)   // "CTKB"
        RegisterEventHotKey(UInt32(kVK_ANSI_C), UInt32(controlKey | optionKey), id,
                            GetApplicationEventTarget(), 0, &hotKey)
    }

    fileprivate func togglePanelFromKey() { togglePanel() }

    @objc private func togglePanel() {
        if panel.isVisible { hidePanel() } else { showPanel() }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry point

@main
enum Main {
    /// A main menu with only Edit: without it, ⌘V and friends do nothing in text fields (e.g. pasting the Bitbucket token).
    static func editMenu() -> NSMenu {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        let main = NSMenu()
        main.addItem(NSMenuItem(title: "Tracking Window", action: nil, keyEquivalent: ""))   // the first item is the app menu
        main.addItem(editItem)
        return main
    }

    static func main() {
        let app = NSApplication.shared
        let controller = Controller()
        app.delegate = controller
        app.setActivationPolicy(.accessory)   // no Dock icon
        app.mainMenu = editMenu()   // never shown (no Dock icon), but text fields get ⌘X/⌘C/⌘V/⌘A/⌘Z through it
        withExtendedLifetime(controller) { app.run() }   // NSApplication.delegate is weak
    }
}
