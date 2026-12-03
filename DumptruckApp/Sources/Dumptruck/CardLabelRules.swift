import Foundation

/// The one set of card-name rules, shared by the single-source Start gate,
/// the batch sheet, and (via the journal's record shape) persistence. The
/// engine enforces the same set (`_valid_label` in cli.py); the point of
/// checking here is that a bad name is refused next to the field, before
/// any job exists (Codex desktop QA 2026-09-15, DT-QA-02).
enum CardLabelRules {
    /// The engine's own folders inside a lane; a card may not be named after them.
    static let reserved: Set<String> = ["reports", "ascmhl", "ascmhl_camera"]

    /// What the operator typed, with the characters a folder name cannot
    /// hold swapped for a dash as they type: "11/09/26" becomes "11-09-26"
    /// instead of blocking Start with "illegal path character" (Joshua,
    /// 2026-11-09). " * < > ? | are swapped too, because exFAT and FAT
    /// drives refuse them and the copy would fail after Start. Control
    /// characters are dropped. Everything else, spaces included, is left
    /// exactly as typed.
    static func cleaned(_ label: String) -> String {
        var out = ""
        for scalar in label.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" || exFATRefused.contains(scalar) {
                out.append("-")
            } else if !CharacterSet.controlCharacters.contains(scalar) {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Characters exFAT and FAT shuttle drives refuse in a folder name.
    /// Swapped as typed, never refused at Start: a card already known by
    /// such a name continues into its folder on an APFS drive.
    static let exFATRefused: Set<Unicode.Scalar> = ["\"", "*", "<", ">", "?", "|"]

    /// A project name as it is saved: "/" and "\" (which refuse every card)
    /// and "|" (the recents list uses it as a separator) become a dash, and
    /// plain spaces and dots are trimmed off both ends. A trailing dot or
    /// space would refuse every card. Anything earlier builds already put in
    /// a folder name stays as typed, so later offloads of the same project
    /// land in the same folder: ":" ("Ep 2: Pilot"), full-width spaces, and
    /// format characters such as ZWNJ or a right-to-left mark. Only true
    /// control characters are dropped.
    static func cleanedProject(_ name: String) -> String {
        var dashed = ""
        for scalar in name.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == "|" {
                dashed.append("-")
            } else if scalar.properties.generalCategory != .control {
                dashed.unicodeScalars.append(scalar)
            }
        }
        return dashed.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    /// Nil when the label is usable, otherwise the sentence to show.
    static func validate(_ label: String) -> String? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Card name cannot be empty." }
        guard trimmed.utf8.count <= 255 else { return "Card name is too long (255 bytes at most)." }
        guard trimmed != ".", trimmed != ".." else { return "Card name cannot be '.' or '..'." }
        guard !trimmed.contains(where: { $0 == "/" || $0 == "\\" || $0 == ":" || $0 == "\0" }) else {
            return "Card names can't contain /, \\ or :. Use - or _ instead."
        }
        guard trimmed.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0)
        }) else { return "Card name contains a control character." }
        guard !reserved.contains(trimmed.lowercased()) else {
            return "\"\(trimmed)\" is a folder Dumptruck uses for its own files (Reports, ascmhl). Pick another card name."
        }
        return nil
    }
}
