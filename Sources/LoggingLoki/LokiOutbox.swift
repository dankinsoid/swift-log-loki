import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@_exported import TelemetryOutbox

/// Disk outbox for ``LokiLogHandler``: create one and pass it to every handler.
/// It fixes the encoding so stored batches always match the transport's content type.
public struct LokiOutbox: Sendable {

    public let outbox: DurableOutbox
    let sendAsJSON: Bool

    public init(
        endpoint: TelemetryEndpoint,
        directory: URL,
        sendAsJSON: Bool = false,
        configuration: DurableOutbox.Configuration = DurableOutbox.Configuration(),
        session: URLSession = URLSession(configuration: .ephemeral)
    ) throws {
        let outbox = try DurableOutbox(
            directory: directory,
            transport: LokiPushTransport(endpoint: endpoint, sendAsJSON: sendAsJSON, session: session),
            configuration: configuration,
            onEvent: { event in
                // Not swift-log: these lines would be fed back into this outbox.
                if case .delivered = event { return }
                debugPrint("LokiOutbox: \(event)")
            }
        )
        self.init(outbox: outbox, sendAsJSON: sendAsJSON)
    }

    init(outbox: DurableOutbox, sendAsJSON: Bool) {
        self.outbox = outbox
        self.sendAsJSON = sendAsJSON
    }
}

/// Posts encoded batches to `<endpoint>/loki/api/v1/push`, reading the endpoint per delivery.
public struct LokiPushTransport: TelemetryTransport {

    private let http: HTTPTelemetryTransport

    public init(
        endpoint: TelemetryEndpoint,
        sendAsJSON: Bool = false,
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        let contentType = sendAsJSON ? "application/json" : "application/x-protobuf"
        http = HTTPTelemetryTransport(session: session) {
            let value = endpoint.value
            var request = URLRequest(url: value.url.appendingPathComponent("loki/api/v1/push"))
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            for (name, header) in value.headers {
                request.setValue(header, forHTTPHeaderField: name)
            }
            return request
        }
    }

    public func deliver(_ batch: Data) async throws {
        try await http.deliver(batch)
    }
}
