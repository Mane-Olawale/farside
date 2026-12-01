import InputModel

/// Type what I see (plan section 9, keyboard: physical keys): for people whose iPad and Mac
/// keyboard layouts differ, printable keys go to the Mac as the text the iPad's layout produced
/// instead of as key positions. Shortcuts, editing and navigation keys stay keys.
public enum TypeWhatISee {
    /// Keys that never turn into text: editing, navigation, function and keypad Enter.
    static let alwaysKeys: Set<UInt32> = {
        var keys: Set<UInt32> = [KeyMap.Usage.returnKey, KeyMap.Usage.escape, KeyMap.Usage.deleteBackward, KeyMap.Usage.tab,
                                 KeyMap.Usage.capsLock, KeyMap.Usage.home, KeyMap.Usage.pageUp, KeyMap.Usage.deleteForward,
                                 KeyMap.Usage.end, KeyMap.Usage.pageDown, KeyMap.Usage.rightArrow, KeyMap.Usage.leftArrow,
                                 KeyMap.Usage.downArrow, KeyMap.Usage.upArrow, 0x58 /* keypad Enter */]
        keys.formUnion(KeyMap.Usage.f1...KeyMap.Usage.f12)
        keys.formUnion(0x68...0x73)  // F13 to F24
        return keys
    }()

    /// The text to send for this key going down, or nil to send it as a key. `characters` is what
    /// the iPad's layout produced (`UIKey.characters`), `held` the modifiers held with it.
    public static func text(usage: UInt32, characters: String, held: ModifierSet) -> String? {
        guard !KeyMap.Usage.isModifier(usage), !alwaysKeys.contains(usage) else { return nil }
        // Command and Control make a shortcut, which must reach the Mac as keys.
        guard held.isDisjoint(with: [.command, .control, .function]) else { return nil }
        guard !characters.isEmpty else { return nil }
        // Control characters, and UIKit's private-use codes for function and arrow keys.
        let printable = characters.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !(0xF700...0xF8FF).contains(scalar.value)
        }
        return printable ? characters : nil
    }
}
