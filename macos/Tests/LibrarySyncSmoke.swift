import Foundation

// Не требует сервера, учётной записи или моделей. В обе программы входит
// тот же LibrarySync.swift, который здесь читает ответы имитации API.
@main
struct LibrarySyncSmoke {
    static func main() async throws {
        let api = "/api/v1/macos/library"
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func page(_ json: String) throws -> LibraryPage {
            try decoder.decode(LibraryPage.self, from: Data(json.utf8))
        }
        let row = #"{"id":"a","title":"A","duration":1200,"created":2,"version":3,"audio":true}"#
        let linked: Set<String> = ["a", "b", "c"]
        var paths = [String]()
        let full = try await LibraryChanges.read(cursor: nil) { path in
            paths.append(path)
            if paths.count == 1 {
                return try page(#"{"entries":[],"removedIds":[],"nextCursor":"p-1","hasMore":true,"reset":true}"#)
            }
            return try page(#"{"entries":[\#(row)],"removedIds":[],"nextCursor":"p_2","hasMore":false,"reset":false}"#)
        }
        precondition(paths == [api + "?sync=1", api + "?sync=1&cursor=p-1"])
        precondition(full.removals(from: linked) == ["b", "c"] && full.nextCursor == "p_2")
        // Большую библиотеку обходим один раз. Следующее обновление
        // одной записи должно занять ровно один запрос списка.
        var calls = 0
        let initial = try await LibraryChanges.read(cursor: nil) { _ in
            let rows = (0..<100).map {
                CloudEntry(id: String(calls * 100 + $0), title: "Текст", duration: 1000, created: 1,
                           recordedAt: nil, needsRecordedAt: nil, version: 1, audio: false, localId: nil)
            }
            calls += 1
            return LibraryPage(entries: rows, removedIds: [], nextCursor: "c-\(calls)",
                               hasMore: calls < 100, reset: calls == 1)
        }
        precondition(initial.entries.count == 10_000 && calls == 100)
        let single = try await LibraryChanges.read(cursor: initial.nextCursor) { path in
            calls += 1
            precondition(path == api + "?sync=1&cursor=c-100")
            return LibraryPage(entries: [initial.entries["5000"]!], removedIds: ["75"],
                               nextCursor: "c-101", hasMore: false, reset: false)
        }
        precondition(single.entries.count == 1 && calls == 101)
        precondition(single.removals(from: Set(initial.entries.keys)) == ["75"])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appendingPathComponent("library.json")
        try Data("[]".utf8).write(to: index)
        var cursors = LibraryCursors()
        try cursors.commit(full.nextCursor, for: "alice", in: root)
        try cursors.commit("independent", for: "bob", in: root)

        // Обрыв после страницы удалений не меняет ни локальные ссылки,
        // ни старт следующего опроса после перезапуска приложения.
        do {
            _ = try await LibraryChanges.read(cursor: cursors["alice"]) { path in
                if path.hasSuffix("cursor=p_2") {
                    return try page(#"{"entries":[],"removedIds":["a"],"nextCursor":"cut","hasMore":true,"reset":false}"#)
                }
                throw URLError(.networkConnectionLost)
            }
            preconditionFailure("Incomplete scan")
        } catch URLError.networkConnectionLost {}
        cursors.load(in: root)
        precondition(cursors["alice"] == "p_2" && cursors["bob"] == "independent" && cursors["carol"] == nil)
        let delta = try await LibraryChanges.read(cursor: cursors["alice"]) { path in
            precondition(path == api + "?sync=1&cursor=p_2")
            return try page(#"{"entries":[],"removedIds":["b"],"nextCursor":"p_3","hasMore":false,"reset":false}"#)
        }
        precondition(delta.removals(from: linked) == ["b"] && delta.entries.isEmpty)
        let idle = try await LibraryChanges.read(cursor: delta.nextCursor) { _ in
            try page(#"{"entries":[],"removedIds":[],"nextCursor":"p_3","hasMore":false,"reset":false}"#)
        }
        precondition(idle.removals(from: linked).isEmpty)
        let reset = try await LibraryChanges.read(cursor: "expired") { _ in
            try page(#"{"entries":[\#(row)],"removedIds":[],"nextCursor":"fresh","hasMore":false,"reset":true}"#)
        }
        precondition(reset.removals(from: linked) == ["b", "c"])
        paths.removeAll()
        let old = try await LibraryChanges.read(cursor: "stale") { path in
            paths.append(path)
            return try page(paths.count == 1 ? #"{"entries":[\#(row)]}"# : #"{"entries":[]}"#)
        }
        precondition(paths == [api + "?sync=1&cursor=stale", api + "?after=a"])
        precondition(old.nextCursor == nil && old.removals(from: linked) == ["b", "c"])
        try cursors.commit(old.nextCursor, for: "alice", in: root)
        cursors.load(in: root)
        precondition(cursors["alice"] == nil && cursors["bob"] == "independent")
        try FileManager.default.removeItem(at: index)
        cursors.load(in: root)
        precondition(cursors["bob"] == nil)
        print("LibrarySync OK")
    }
}
