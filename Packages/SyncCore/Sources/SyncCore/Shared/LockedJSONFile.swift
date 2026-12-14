import Foundation

/// A small JSON file in the app-group folder that the app and the extension both
/// change. Every change takes a file lock and re-reads from disk first.
public final class LockedJSONFile<State: Codable & Sendable>: @unchecked Sendable {
    public let url: URL
    private let empty: State
    private var lockURL: URL { url.appendingPathExtension("lock") }

    public init(url: URL, empty: State) {
        self.url = url
        self.empty = empty
    }

    /// The file for one drive in a folder of the app-group container.
    static func url(folder: String, domainIdentifier: String) throws -> URL {
        let dir = try SharedContainer.url().appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(domainIdentifier).json")
    }

    public func read() -> State {
        (try? locked { load() }) ?? empty
    }

    @discardableResult
    public func update<T>(_ body: (inout State) throws -> T) throws -> T {
        try locked {
            var state = load()
            let result = try body(&state)
            try JSONEncoder().encode(state).write(to: url, options: .atomic)
            return result
        }
    }

    /// Deletes the file and its lock.
    public func delete() {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: lockURL)
    }

    private func load() -> State {
        guard let data = try? Data(contentsOf: url) else { return empty }
        return (try? JSONDecoder().decode(State.self, from: data)) ?? empty
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw CloudError.misconfigured("Cannot open lock file at \(lockURL.path)") }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}
