import InputModel
import Testing
@testable import ClientInput

/// Layout cases (plan section 9): the iPad's layout decides the character, whatever key made it.
@Suite struct TypeWhatISeeTests {
    @Test func azertyLetterGoesAsItsCharacter() {
        // On French AZERTY the key in the US Q position types "a".
        #expect(TypeWhatISee.text(usage: 0x14, characters: "a", held: []) == "a")
    }

    @Test func shiftAndOptionCharactersAreText() {
        #expect(TypeWhatISee.text(usage: 0x1F, characters: "\"", held: .leftShift) == "\"")    // German Shift 2
        #expect(TypeWhatISee.text(usage: 0x04, characters: "å", held: .leftOption) == "å")    // US Option A
        #expect(TypeWhatISee.text(usage: 0x2F, characters: "ü", held: []) == "ü")             // German Ü key
        #expect(TypeWhatISee.text(usage: 0x08, characters: "€", held: .rightOption) == "€")
        #expect(TypeWhatISee.text(usage: 0x2C, characters: " ", held: []) == " ")
    }

    @Test func shortcutsStayKeys() {
        #expect(TypeWhatISee.text(usage: 0x19, characters: "v", held: .leftCommand) == nil)
        #expect(TypeWhatISee.text(usage: 0x06, characters: "\u{3}", held: .leftControl) == nil)
        #expect(TypeWhatISee.text(usage: 0x04, characters: "a", held: .function) == nil)
    }

    @Test func editingAndNavigationStayKeys() {
        for usage in [KeyMap.Usage.returnKey, KeyMap.Usage.tab, KeyMap.Usage.deleteBackward, KeyMap.Usage.escape,
                      KeyMap.Usage.leftArrow, KeyMap.Usage.f1, KeyMap.Usage.leftShift] {
            #expect(TypeWhatISee.text(usage: usage, characters: "x", held: []) == nil)
        }
        #expect(TypeWhatISee.text(usage: 0x52, characters: "\u{F700}", held: []) == nil)
        #expect(TypeWhatISee.text(usage: 0x04, characters: "", held: []) == nil)
    }
}
