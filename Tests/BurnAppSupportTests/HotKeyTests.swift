@testable import BurnAppSupport
import Testing

@Suite("Hotkey callback routing")
struct HotKeyTests {
    @Test("only the active Burn event reaches the app callback")
    func expectedIdentity() {
        let signature = HotKeyIdentity.signature
        #expect(HotKeyIdentity.matches(signature: signature, id: 7, activeID: 7))
        #expect(!HotKeyIdentity.matches(signature: signature, id: 8, activeID: 7))
        #expect(!HotKeyIdentity.matches(signature: 0, id: 7, activeID: 7))
        #expect(!HotKeyIdentity.matches(signature: signature, id: 7, activeID: nil))
    }

    @Test("Cmd+8 is the 8 key, and our signature is not the original Control app's")
    func keyAndSignature() {
        #expect(KEY_8 == 28)
        #expect(HotKeyIdentity.signature != 0x464C_4339)
    }
}
