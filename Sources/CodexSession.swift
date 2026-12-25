import Foundation

/// A foreground CLI process, identified without looking at terminal contents or command arguments.
struct CodexSession: Equatable {
    let tty: String
    let pid: pid_t
    let project: String

    static func find(project: String, among sessions: [CodexSession]) -> CodexSession? {
        // The same folder can have different spellings or be reached through a symlink.
        var directory = stat()
        guard stat(project, &directory) == 0 else { return nil }
        return sessions.first { session in
            var candidate = stat()
            return stat(session.project, &candidate) == 0 &&
                candidate.st_dev == directory.st_dev && candidate.st_ino == directory.st_ino
        }
    }

    static func foreground(on tty: String) throws -> CodexSession? {
        var device = stat()
        guard tty.hasPrefix("/dev/tty"), stat(tty, &device) == 0 else { return nil }
        let ttyID = UInt32(bitPattern: device.st_rdev)
        var pids = [pid_t](repeating: 0, count: 64)
        let bytes = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let count = proc_listpids(UInt32(PROC_TTY_ONLY), ttyID, &pids, bytes)
        guard count >= 0, count < bytes else {
            throw DeskError("Не удалось проверить процессы вкладки Терминала.")
        }
        for pid in pids.prefix(Int(count) / MemoryLayout<pid_t>.stride) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.e_tdev == ttyID, info.pbi_pgid == info.e_tpgid,
                  info.pbi_uid == getuid() else { continue }
            let name = withUnsafeBytes(of: info.pbi_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard name == "codex" else { continue }

            var paths = proc_vnodepathinfo()
            let pathSize = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &paths, pathSize) == pathSize else {
                throw DeskError("Не удалось определить папку открытого Codex CLI. Повторите запуск.")
            }
            let path = withUnsafeBytes(of: paths.pvi_cdir.vip_path) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            return CodexSession(tty: tty, pid: pid, project: path)
        }
        return nil
    }

    // Wait until the interactive client has taken over input from the shell.
    var readyForPaste: Bool {
        let descriptor = open(tty, O_RDONLY | O_NONBLOCK | O_NOCTTY)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var mode = termios()
        return tcgetattr(descriptor, &mode) == 0 && mode.c_lflag & tcflag_t(ICANON | ECHO) == 0
    }
}
