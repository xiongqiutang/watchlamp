import Foundation

/// One session's light on the board: a whole lamp when its project has no other session, otherwise a small lamp
/// inside the project's.
struct Light {
    let record: SessionRecord
    let name: String
    let status: String
    var id: String { record.sessionId }
    var state: LightState { record.state }
    var glyph: String? { Format.glyph(record) }
}

/// What one lamp on the board displays: a project and its sessions.
struct LampItem {
    let id: String
    let label: String
    /// Its sessions, oldest first, without the hidden ones. Empty for the dark lamp that stands in when there is
    /// nothing to show.
    var lights: [Light] = []
    var hidden = 0                     // how many of its sessions are hidden
    var lead: Light?                   // the session that needs you most: the lamp as a whole follows it
    let status: String
    let detail: String
    var state: LightState { lead?.state ?? .idle }
    var dark: Bool { lights.isEmpty }
}

/// What the user hid: whole projects, and single sessions.
struct Hidden {
    var projects: Set<String> = []
    var sessions: Set<String> = []

    /// A worktree's own folder counts too: until 1.5 each worktree was a project, hidden by itself.
    func contains(_ r: SessionRecord) -> Bool {
        sessions.contains(r.sessionId) || projects.contains(Project.key(r)) || projects.contains(r.cwd)
    }
}

/// Sessions grouped by project.
enum Project {
    /// The folder the session was started in; for a git worktree, the repository it belongs to.
    static func key(_ r: SessionRecord) -> String {
        r.repo ?? Hook.claudeWorktree(r.cwd)?.repo ?? (r.cwd.isEmpty ? r.project : r.cwd)
    }

    static func name(_ key: String) -> String {
        let name = Hook.projectName(key)
        return name.isEmpty ? "Claude" : name.hasSuffix(".git") && name.count > 4 ? String(name.dropLast(4)) : name
    }

    /// The session's title; before it has one, its worktree's name or its number in the project.
    static func sessionName(_ r: SessionRecord, in project: [SessionRecord]) -> String {
        if let title = r.title, !title.isEmpty { return title }
        if key(r) != r.cwd, !r.cwd.isEmpty {
            return Hook.claudeWorktree(r.cwd).map(\.name) ?? (r.cwd as NSString).lastPathComponent
        }
        return L("Session %ld", (project.firstIndex { $0.sessionId == r.sessionId } ?? 0) + 1)
    }

    /// The session that needs you most: the one that has waited longest for you, else the one that has worked longest,
    /// else the one that finished last.
    static func lead(_ lights: [Light]) -> Light? {
        func of(_ state: LightState) -> [Light] { lights.filter { $0.state == state } }
        return of(.waiting).min { $0.record.stateSince < $1.record.stateSince }
            ?? of(.working).min { $0.record.stateSince < $1.record.stateSince }
            ?? lights.max { ($0.record.finishedAt ?? 0) < ($1.record.finishedAt ?? 0) }
    }

    /// One lamp per project that has a session to show, in the order of `keys`. `all` is sorted oldest first.
    static func lamps(_ all: [SessionRecord], keys: [String], hidden: Hidden, now: Double, yourTurn: Bool) -> [LampItem] {
        let projects = Dictionary(grouping: all, by: key)
        let shown = keys.filter { projects[$0, default: []].contains { !hidden.contains($0) } }
        var names: [String: Int] = [:]
        for key in shown { names[name(key), default: 0] += 1 }
        return shown.map { key in
            let sessions = projects[key, default: []]
            let lights = sessions.filter { !hidden.contains($0) }.map {
                Light(record: $0, name: sessionName($0, in: sessions), status: Format.status($0, now: now, yourTurn: yourTurn))
            }
            let lead = lead(lights)
            var label = name(key), detail = ""
            if let only = lights.first?.record, lights.count == 1 {
                if !only.project.isEmpty { label = only.project }   // which worktree it is, if it is one
                detail = Format.detail(only, now: now)
            } else if let lead {
                detail = L("%ld sessions", lights.count) + " · " + lead.name
            }
            if names[name(key), default: 0] > 1 {   // two folders of the same name: tell them apart by where they are
                label = ((key as NSString).deletingLastPathComponent as NSString).lastPathComponent + "/" + label
            }
            return LampItem(id: key, label: label, lights: lights, hidden: sessions.count - lights.count, lead: lead,
                            status: lead?.status ?? "", detail: detail)
        }
    }
}
