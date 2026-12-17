import Foundation

func ui(_ text: String) -> String { text }

@main struct PhoneFixture {
    static func main() throws {
        var movement = PhoneMovement()
        for _ in 0..<3 { precondition(movement.move(1, -1, speed:0.25) == nil) }
        precondition(movement.move(1, -1, speed:0.25) == "move 1 -1")
        precondition(movement.move(2, -3, speed:1.5) == "move 3 -4")
        precondition(movement.move(0, -1, speed:1.5) == "move 0 -2")
        precondition(PhoneMovement.clamp(4) == 3 && PhoneMovement.clamp(0) == 0.25 && PhoneMovement.clamp(.nan) == 1)
        var session = PhoneCipher(secret: Data(0..<32), challenge: Data(32..<64))
        precondition(session.accepts(session.proof))
        precondition(!session.accepts(Data(repeating: 0, count: 32)))
        var bytes = session.proof
        for event in ["ready", "enter", "move 17 -4", "down", "move -1 7", "up", "scroll 16", "hscroll -12", "back", "nav home", "nav recents", "text 7ZWc", "text 6riA", "delete", "return", "newline", "edit selectAll", "key left", "key sright", "key wdel", "key lhome", "key wright", "exit", "ping", "enter", "exit"] {
            bytes.append(try session.seal(event))
        }
        FileHandle.standardOutput.write(bytes)
    }
}
