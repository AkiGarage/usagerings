import Darwin
import Foundation

/// A process as it was when it was known to be ours. The system reuses pids, so a pid alone
/// never identifies one: the start time and the user have to match as well.
struct ProcessIdentity: Equatable, Sendable {
    struct Moment: Comparable, Sendable {
        let seconds: UInt64
        let microseconds: UInt64

        static var now: Moment {
            var time = timeval()
            gettimeofday(&time, nil)
            return Moment(seconds: UInt64(time.tv_sec), microseconds: UInt64(time.tv_usec))
        }

        static func < (lhs: Moment, rhs: Moment) -> Bool {
            (lhs.seconds, lhs.microseconds) < (rhs.seconds, rhs.microseconds)
        }
    }

    let pid: pid_t
    let started: Moment
    let uid: uid_t

    struct Entry: Sendable {
        let identity: ProcessIdentity
        let parent: pid_t
        let group: pid_t
    }

    /// What holds `pid` now; nil when nothing readable does (gone, or exited and not yet reaped).
    static func entry(_ pid: pid_t) -> Entry? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        let started = Moment(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        return Entry(identity: ProcessIdentity(pid: pid, started: started, uid: info.pbi_uid),
                     parent: pid_t(info.pbi_ppid), group: pid_t(info.pbi_pgid))
    }

    /// Signals the process only while the pid still belongs to it.
    @discardableResult
    func signal(_ number: Int32) -> Bool {
        Self.entry(pid)?.identity == self && kill(pid, number) == 0
    }
}

/// The processes one child started, and what may still be signalled.
///
/// Nothing is signalled unless its identity holds at that moment. The child's group is signalled
/// as a whole only while the child is verifiably alive. After it has exited, members are signalled
/// one at a time, and only those that started no later than the exit was observed.
struct ProcessTree: Sendable {
    /// The child's pid, which is also its process group (Foundation makes every child a leader).
    let root: pid_t
    private(set) var child: ProcessIdentity?
    private(set) var exitObserved: ProcessIdentity.Moment?
    /// Helpers captured while the child was alive, including those that left its group.
    private(set) var helpers: [ProcessIdentity] = []

    init(root: pid_t, child: ProcessIdentity? = nil, exitObserved: ProcessIdentity.Moment? = nil) {
        self.root = root
        self.child = child
        self.exitObserved = exitObserved
    }

    /// Records the child's identity. Call only while `root` is still our unreaped child.
    mutating func adopt() {
        guard child == nil, exitObserved == nil, let entry = ProcessIdentity.entry(root), entry.parent == getpid() else {
            return
        }
        child = entry.identity
    }

    mutating func childExited() {
        if exitObserved == nil { exitObserved = .now }
    }

    /// Returns the pids that were signalled.
    @discardableResult
    mutating func signal(_ number: Int32) -> Set<pid_t> {
        // Listed before the first signal, while the tree is intact.
        if let child, exitObserved == nil, ProcessIdentity.entry(root)?.identity == child { capture() }
        // Looked up again after the walk, right before the signal it authorizes.
        let holder = ProcessIdentity.entry(root)
        var sent: Set<pid_t> = []
        if let child, exitObserved == nil, holder?.identity == child {
            kill(-root, number)
            if child.signal(number) { sent.insert(root) }
        } else {
            childExited()
            // A different process under `root` means the group id was reused: none of it is ours.
            if holder == nil || holder?.identity == child, let exitObserved {
                for member in Self.members(ofGroup: root)
                where member.identity.uid == getuid() && member.identity.started <= exitObserved {
                    if member.identity.signal(number) { sent.insert(member.identity.pid) }
                }
            }
        }
        for helper in helpers where helper.signal(number) {
            sent.insert(helper.pid)
        }
        return sent
    }

    private mutating func capture() {
        var seen: Set<pid_t> = [root]
        var pending = [root]
        var found = Self.members(ofGroup: root).filter { $0.identity.pid != root }.map(\.identity)
        while let parent = pending.popLast() {
            for pid in Self.pids({ proc_listchildpids(parent, $0, $1) }) where seen.insert(pid).inserted {
                guard let entry = ProcessIdentity.entry(pid), entry.parent == parent else { continue }
                found.append(entry.identity)
                pending.append(pid)
            }
        }
        for identity in found where !helpers.contains(identity) {
            helpers.append(identity)
        }
    }

    private static func members(ofGroup group: pid_t) -> [ProcessIdentity.Entry] {
        pids { proc_listpgrppids(group, $0, $1) }
            .compactMap { ProcessIdentity.entry($0) }
            .filter { $0.group == group }
    }

    private static func pids(_ list: (UnsafeMutableRawPointer, Int32) -> Int32) -> [pid_t] {
        var found = [pid_t](repeating: 0, count: 256)
        let count = found.withUnsafeMutableBytes { list($0.baseAddress!, Int32($0.count)) }
        return found.prefix(max(0, Int(count))).filter { $0 > 1 }
    }
}
