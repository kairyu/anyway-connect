import Foundation
// Entry point of the support-file identity check; test/test-support-files.sh compiles
// it with AnywayConnect/SupportFileIdentity.swift into /tmp/anyway-scratch/a.
//
//   a script <bundled> <installed>   prints "current" or "stale"
//   a exe <bundled> <installed>      prints "current" or "stale"
//   a cdhash <path>                  prints the hex cdhash, or "none"
//   a cache <bundled> <installed> <op>...
//                                    runs the ops in one process, so sameExecutable's
//                                    cache carries over between them:
//                                    check        prints "current N" or "stale N", N the
//                                                 number of full (uncached) checks so far
//                                    write:<src>  overwrites <installed> in place (same inode)
//                                    replace:<src>, breplace:<src>
//                                                 replaces <installed> or <bundled> by rename
//                                    touch        sets <installed>'s times to now
let args = CommandLine.arguments
func usage() -> Never {
    FileHandle.standardError.write(Data("usage: a script|exe <bundled> <installed> | a cdhash <path> | a cache <bundled> <installed> <op>...\n".utf8))
    exit(2)
}
guard args.count >= 3 else { usage() }
switch args[1] {
case "script" where args.count == 4:
    print(SupportFileIdentity.sameScript(bundled: args[2], installed: args[3]) ? "current" : "stale")
case "exe" where args.count == 4:
    print(SupportFileIdentity.sameExecutable(bundled: args[2], installed: args[3]) ? "current" : "stale")
case "cache" where args.count >= 5:
    let (bundled, installed) = (args[2], args[3])
    func data(_ p: String) -> Data {
        guard let d = FileManager.default.contents(atPath: p) else { print("no file \(p)"); exit(1) }
        return d
    }
    func replace(_ dst: String, with src: String) {
        let tmp = dst + ".new"
        guard FileManager.default.createFile(atPath: tmp, contents: data(src)), rename(tmp, dst) == 0 else {
            print("replace \(dst) failed"); exit(1)
        }
    }
    for op in args[4...] {
        if op == "check" {
            let same = SupportFileIdentity.sameExecutable(bundled: bundled, installed: installed)
            print("\(same ? "current" : "stale") \(SupportFileIdentity.uncachedChecks)")
        } else if op.hasPrefix("write:") {
            guard let h = FileHandle(forWritingAtPath: installed) else { print("write failed"); exit(1) }
            h.truncateFile(atOffset: 0)
            h.write(data(String(op.dropFirst(6))))
            h.closeFile()
        } else if op.hasPrefix("replace:") {
            replace(installed, with: String(op.dropFirst(8)))
        } else if op.hasPrefix("breplace:") {
            replace(bundled, with: String(op.dropFirst(9)))
        } else if op == "touch" {
            guard utimes(installed, nil) == 0 else { print("touch failed"); exit(1) }
        } else {
            usage()
        }
    }
case "cdhash":
    print(SupportFileIdentity.cdhash(args[2]).map { $0.map { String(format: "%02x", $0) }.joined() } ?? "none")
default:
    usage()
}
