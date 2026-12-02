import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import LoggingLoki

final class LokiOutboxTests: XCTestCase {

    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LoggingLokiTests")
            .appendingPathComponent(UUID().uuidString)
    }

    private func uniqueLabel(_ function: String = #function) -> String {
        "test.\(function).\(UUID().uuidString)"
    }

    private func makeHandler(transport: RecordingTransport, batchSize: Int = 1, maxBatchTimeInterval: TimeInterval? = nil) throws -> LokiLogHandler {
        let outbox = try DurableOutbox(
            directory: directory,
            transport: transport,
            sleep: { _ in try await Task.sleep(nanoseconds: 60 * 1_000_000_000) }
        )
        return LokiLogHandler(
            label: uniqueLabel(),
            outbox: LokiOutbox(outbox: outbox, sendAsJSON: true),
            batchSize: batchSize,
            maxBatchTimeInterval: maxBatchTimeInterval
        )
    }

    private func log(_ handler: LokiLogHandler, _ message: String) {
        handler.log(level: .error, message: "\(message)", metadata: nil, source: "test", file: "File.swift", function: "f()", line: 1)
    }

    private func batchFiles(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition())
    }

    // MARK: - Basic

    func testBatchesAreDeliveredThroughTheOutbox() async throws {
        let transport = RecordingTransport()
        let handler = try makeHandler(transport: transport)
        log(handler, "first")

        try await waitUntil { transport.delivered.count == 1 }
        XCTAssertTrue(transport.delivered[0].contains("first"))
        try await waitUntil { self.batchFiles(in: self.directory).isEmpty }
    }

    func testFlushDeliversThePendingBatch() async throws {
        let transport = RecordingTransport()
        let handler = try makeHandler(transport: transport, batchSize: 100)
        log(handler, "pending")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(transport.delivered.isEmpty)

        await LokiLogHandler.flush()
        XCTAssertEqual(transport.delivered.count, 1)
        XCTAssertTrue(transport.delivered[0].contains("pending"))
    }

    // MARK: - Offline

    func testFailedBatchesStayOnDiskAndARelaunchDeliversThem() async throws {
        let offline = RecordingTransport(failing: true)
        let handler = try makeHandler(transport: offline)
        log(handler, "one")
        try await waitUntil { self.batchFiles(in: self.directory).count == 1 }
        log(handler, "two")
        try await waitUntil { self.batchFiles(in: self.directory).count == 2 }

        // Batchers live for the whole process, so the relaunch reads a copy of the directory.
        let relaunched = directory.appendingPathExtension("relaunch")
        try FileManager.default.copyItem(at: directory, to: relaunched)
        let online = RecordingTransport()
        let outbox = try DurableOutbox(directory: relaunched, transport: online)
        await outbox.flush()

        XCTAssertEqual(online.delivered.count, 2)
        XCTAssertTrue(online.delivered[0].contains("one"))
        XCTAssertTrue(online.delivered[1].contains("two"))
        XCTAssertEqual(batchFiles(in: relaunched), [])
    }

    // MARK: - Transport

    func testPushTransportFollowsRuntimeEndpointChanges() async throws {
        var initial = TelemetryEndpoint.Value(url: URL(string: "https://logs.example")!)
        initial.setBasicAuthorization(user: "user", password: "old")
        let endpoint = TelemetryEndpoint(initial)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let transport = LokiPushTransport(endpoint: endpoint, session: URLSession(configuration: configuration))

        try await transport.deliver(Data("a".utf8))
        endpoint.update {
            $0.url = URL(string: "https://transfermusic.art/telemetry")!
            $0.authorization = "Bearer new"
        }
        try await transport.deliver(Data("b".utf8))

        let requests = StubURLProtocol.requests
        XCTAssertEqual(requests.map(\.url?.absoluteString), [
            "https://logs.example/loki/api/v1/push",
            "https://transfermusic.art/telemetry/loki/api/v1/push",
        ])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, [
            "Basic " + Data("user:old".utf8).base64EncodedString(),
            "Bearer new",
        ])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Content-Type") }, ["application/x-protobuf", "application/x-protobuf"])
    }
}

final class RecordingTransport: TelemetryTransport, @unchecked Sendable {

    private let lock = NSLock()
    private let failing: Bool
    private var batches: [String] = []

    init(failing: Bool = false) {
        self.failing = failing
    }

    var delivered: [String] {
        lock.lock()
        defer { lock.unlock() }
        return batches
    }

    func deliver(_ batch: Data) async throws {
        if failing {
            throw URLError(.notConnectedToInternet)
        }
        record(batch)
    }

    private func record(_ batch: Data) {
        lock.lock()
        defer { lock.unlock() }
        batches.append(String(decoding: batch, as: UTF8.self))
    }
}

final class StubURLProtocol: URLProtocol {

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: [URLRequest] = []

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with _: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recorded.append(request)
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
