// Checks that file churn on the Scratch volume stays out of the Data volume's
// FSEvents history, which Time Machine replays at the start of every backup.
//
// Opens one device-relative event stream on the Data volume and one on Scratch,
// creates and deletes N marker files on each volume, and counts the marker events
// each stream sees. Prints counts only. Exits 0 when each stream saw its own
// markers and none of the other volume's.
//
//   swift fsevents-probe.swift [folder on the Data volume] [N]
//
// The folder defaults to your home folder, N to 200. SCRATCH_ROOT overrides the
// volume path (default /Volumes/Scratch).
import CoreServices
import Foundation

final class Counts { var data = 0; var scratch = 0; var other = 0 }

let queue = DispatchQueue(label: "fsevents-probe")

func openStream(device: dev_t, counts: Counts) -> FSEventStreamRef? {
    var ctx = FSEventStreamContext(
        version: 0, info: Unmanaged.passUnretained(counts).toOpaque(),
        retain: nil, release: nil, copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
        let c = Unmanaged<Counts>.fromOpaque(info!).takeUnretainedValue()
        let list = unsafeBitCast(paths, to: NSArray.self)
        for i in 0..<count {
            let p = list[i] as? String ?? ""
            if p.contains("scratch-probe-onscratch") { c.scratch += 1 }
            else if p.contains("scratch-probe-ondata") { c.data += 1 }
            else { c.other += 1 }
        }
    }
    let flags = FSEventStreamCreateFlags(
        kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer)
    guard let s = FSEventStreamCreateRelativeToDevice(
        nil, callback, &ctx, device, [""] as CFArray,
        FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
    else { return nil }
    FSEventStreamSetDispatchQueue(s, queue)
    return FSEventStreamStart(s) ? s : nil
}

func device(of path: String) -> dev_t {
    var st = stat()
    guard stat(path, &st) == 0 else { print("error: cannot stat \(path)"); exit(2) }
    return st.st_dev
}

func churn(_ dir: String, _ tag: String, _ n: Int) {
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for i in 0..<n {
        let p = "\(dir)/scratch-probe-\(tag)-\(i)"
        FileManager.default.createFile(atPath: p, contents: Data("x".utf8))
        try? FileManager.default.removeItem(atPath: p)
    }
}

let args = CommandLine.arguments
let dataBase = args.count >= 2 ? args[1] : NSHomeDirectory()
let n = args.count >= 3 ? Int(args[2]) ?? 200 : 200
let scratchRoot = ProcessInfo.processInfo.environment["SCRATCH_ROOT"] ?? "/Volumes/Scratch"
let dataDir = dataBase + "/.scratch-probe"
let scratchDir = scratchRoot + "/tmp/.scratch-probe"

let dataDev = device(of: "/System/Volumes/Data")
let scratchDev = device(of: scratchRoot)
guard device(of: dataBase) == dataDev else { print("error: \(dataBase) is not on the Data volume"); exit(2) }
guard scratchDev != dataDev else { print("error: \(scratchRoot) is not its own volume"); exit(2) }

let onData = Counts(), onScratch = Counts()
guard let dataStream = openStream(device: dataDev, counts: onData),
      let scratchStream = openStream(device: scratchDev, counts: onScratch)
else { print("error: could not open the FSEvents streams"); exit(2) }

Thread.sleep(forTimeInterval: 1)
churn(dataDir, "ondata", n)
churn(scratchDir, "onscratch", n)
Thread.sleep(forTimeInterval: 3)
FSEventStreamFlushSync(dataStream)
FSEventStreamFlushSync(scratchStream)

queue.sync {
    print("files created and deleted: \(n) on each volume")
    print("Data volume stream:    \(onData.data) Data markers, \(onData.scratch) Scratch markers, \(onData.other) other events")
    print("Scratch volume stream: \(onScratch.data) Data markers, \(onScratch.scratch) Scratch markers, \(onScratch.other) other events")
}
try? FileManager.default.removeItem(atPath: dataDir)
try? FileManager.default.removeItem(atPath: scratchDir)
let ok = onData.data > 0 && onData.scratch == 0 && onScratch.scratch > 0 && onScratch.data == 0
print(ok ? "PASS: Scratch churn stays out of the Data volume history" : "FAIL")
exit(ok ? 0 : 1)
