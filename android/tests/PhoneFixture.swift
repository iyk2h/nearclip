import Foundation

func ui(_ text: String) -> String { text }

@main struct PhoneFixture {
    static func main() throws {
        var session = PhoneCipher(secret: Data(0..<32), challenge: Data(32..<64))
        precondition(session.accepts(session.proof))
        precondition(!session.accepts(Data(repeating: 0, count: 32)))
        var bytes = session.proof
        for event in ["ready", "enter", "move 17 -4", "down", "move -1 7", "up", "scroll 16", "back", "text 7ZWc", "delete", "return", "exit", "ping", "enter", "exit"] {
            bytes.append(try session.seal(event))
        }
        FileHandle.standardOutput.write(bytes)
    }
}
