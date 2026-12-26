import Foundation
func tr(_ ru:String,_ en:String)->String {en}
@main struct KeychainSmoke {
    static func main() throws {
        let name="test-"+UUID().uuidString
        let old=KeychainEntry.porubot(name)
        let new=KeychainEntry(service:"local.antigravity.tasks.connection",account:"legacy-"+name)
        defer {try? old.remove();try? new.remove()}
        try old.save("dummy").get()
        try new.save(old.read(interactive:false).get()).get()
        let value=try new.read(interactive:false).get()
        precondition(value=="dummy")
        try new.remove()
        let fallback=try old.read(interactive:false).get()
        precondition(fallback=="dummy")
        try old.remove()
        print("PASS isolated Keychain copy and rollback")
    }
}
