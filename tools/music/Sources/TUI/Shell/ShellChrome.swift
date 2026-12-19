// tools/music/Sources/TUI/Shell/ShellChrome.swift
import Foundation

/// App label + accent rule. Tab strip is rendered separately so it can be
/// hidden in the Bare tier.
func renderShellChrome(frame: ShellFrame) -> String {
    var out = ANSICode.cursorHome
    let col = frame.width >= 3 ? 3 : 1
    let usableW = max(0, frame.width - (col - 1))
    out += ANSICode.moveTo(row: frame.labelY, col: col) + ANSICode.clearLine
    out += "\(ANSICode.dim)\(clipHelpText("music", to: usableW))\(ANSICode.reset)"
    out += ANSICode.moveTo(row: frame.ruleY, col: col) + ANSICode.clearLine
    out += "\(ANSICode.dim)\(String(repeating: "\u{2500}", count: max(0, min(40, frame.width - 4))))\(ANSICode.reset)"
    return out
}

/// Horizontal scene tabs. `.full` shows names; `.digits` shows 1·2·3; `.hidden`
/// renders nothing. The active tab is highlighted in cyan/bold. Shares exact
/// width-budgeted geometry with `tabHitRanges` so narrow terminals never wrap.
func renderTabStrip(active: SceneID, tabs: [(id: SceneID, title: String)], frame: ShellFrame) -> String {
    guard frame.tabStyle != .hidden, frame.tabsY > 0 else { return "" }
    var out = ANSICode.moveTo(row: frame.tabsY, col: 3) + ANSICode.clearLine
    guard frame.width >= 3 else { return out }
    if frame.width >= 5 {
        out += "\(ANSICode.bold)\(ANSICode.cyan)\u{266B}\(ANSICode.reset)  "
    } else {
        out += "\(ANSICode.bold)\(ANSICode.cyan)\u{266B}\(ANSICode.reset)"
    }
    for seg in layoutTabStrip(tabs: tabs, frame: frame) {
        if seg.id == active {
            out += "\(ANSICode.bold)\(ANSICode.cyan)\(seg.text)\(ANSICode.reset)"
        } else {
            out += "\(ANSICode.dim)\(seg.text)\(ANSICode.reset)"
        }
        if !seg.trailingSeparator.isEmpty {
            if frame.tabStyle == .digits {
                out += "\(ANSICode.dim)\(seg.trailingSeparator)\(ANSICode.reset)"
            } else {
                out += seg.trailingSeparator
            }
        }
    }
    return out
}
