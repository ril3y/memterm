import SwiftTerm

extension BufferLine {
    /// Keep terminal column addressing separate from Unicode string offsets.
    func forEachTextRun(in terminal: Terminal, trimRight: Bool, _ emit: (String, Attribute) -> Void) {
        let end = trimRight ? min(count, getTrimmedLength()) : count
        var index = 0
        var previous: Attribute?
        var text = ""
        while index < end {
            let cell = self[index]
            if let previous, cell.attribute != previous {
                emit(text, previous)
                text.removeAll(keepingCapacity: true)
            }
            previous = cell.attribute
            let character = terminal.getCharacter(for: cell)
            text.append(character == "\0" ? " " : character)
            index += cell.width == 2 && index + 1 < end && self[index + 1].getCharacter() == "\0" ? 2 : 1
        }
        if let previous { emit(text, previous) }
    }
}

#if os(macOS)
extension BufferLine {
    func remoteANSI(in terminal: Terminal, trimRight: Bool) -> String {
        var result = ""
        forEachTextRun(in: terminal, trimRight: trimRight) { text, attribute in
            result += attribute.remoteSGR
            result += text
        }
        return result
    }
}

extension Attribute {
    var remoteSGR: String {
        var codes = ["0"]
        for (flag, code): (CharacterStyle, String) in [(.bold, "1"), (.dim, "2"), (.italic, "3"),
              (.underline, "4"), (.inverse, "7"), (.invisible, "8"), (.crossedOut, "9")] where style.contains(flag) {
            codes.append(code)
        }
        for (color, prefix) in [(fg, "38"), (bg, "48")] {
            switch color {
            case .ansi256(let index): codes.append("\(prefix);5;\(index)")
            case let .trueColor(r, g, b): codes.append("\(prefix);2;\(r);\(g);\(b)")
            default: break
            }
        }
        return "\u{1b}[" + codes.joined(separator: ";") + "m"
    }
}
#endif
