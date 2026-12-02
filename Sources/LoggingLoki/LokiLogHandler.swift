import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Logging

/// ``LokiLogHandler`` is a logging backend for `Logging`.
public struct LokiLogHandler: LogHandler {

    private static let cache = NIOLockedValueBox<[String: Batcher]>([:])

    internal let session: LokiSession
    
    private let lokiURL: URL
    private let sendDataAsJSON: Bool
    
    private let batchSize: Int
    private let maxBatchTimeInterval: TimeInterval?
    private let includeLabels: LabelsSet
    
    let batcher: Batcher
    
    /// The service label for the log handler instance.
    ///
    /// This value will be sent to Grafana Loki as the `service` label.
    public var label: String
    public var metadataProvider: Logger.MetadataProvider?
    
    /// This initializer is only used internally and for running Unit Tests.
    internal init(
        label: String,
        logLevel: Logger.Level = .info,
        lokiURL: URL,
        auth: LokiAuth = .none,
        headers: [String: String] = [:],
        sendAsJSON: Bool = false,
        batchSize: Int = 10,
        maxBatchTimeInterval: TimeInterval? = 5 * 60,
        session: LokiSession,
        includeLabels: LabelsSet = Self.defaultIndexedLabels,
        metadataProvider: Logger.MetadataProvider? = nil,
        outbox: LokiOutbox? = nil
    ) {
        self.label = label
        let url: URL
#if os(Linux) // this needs to be explicitly checked, otherwise the build will fail on linux
        url = lokiURL.appendingPathComponent("/loki/api/v1/push")
#else
        if #available(macOS 13.0, iOS 16.0, *) {
            url = lokiURL.appending(path: "/loki/api/v1/push")
        } else {
            url = lokiURL.appendingPathComponent("/loki/api/v1/push")
        }
#endif
        self.lokiURL = url
        self.sendDataAsJSON = sendAsJSON
        self.batchSize = batchSize
        self.maxBatchTimeInterval = maxBatchTimeInterval
        self.session = session
        self.metadataProvider = metadataProvider
        self.includeLabels = includeLabels
        self.metadataProvider = metadataProvider
        self.logLevel = logLevel
        self.batcher = Self.cache.withLockedValue {
            if let result = $0[label] {
                return result
            }
            let result = Batcher(
                session: session,
                auth: auth,
                headers: headers,
                lokiURL: url,
                sendDataAsJSON: sendAsJSON,
                batchSize: batchSize,
                maxBatchTimeInterval: maxBatchTimeInterval,
                outbox: outbox
            )
            $0[label] = result
            return result
        }
    }
    
    /// Initializes a ``LokiLogHandler`` with the provided parameters.
    ///
    /// The handler will send all logs it captures to the Grafana Loki instance the client has provided. If a request fails it will send a debugPrint to the the console.
    /// The handler will not send the request again. It's basically fire and forget.
    ///
    /// ```swift
    /// LoggingSystem.bootstrap {
    ///     LokiLogHandler(
    ///         label: $0,
    ///         lokiURL: URL(string: "http://localhost:3100")!
    ///     )
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - label: client supplied string describing the logger. Should be unique but not enforced
    ///   - logLevel: The log level for the log handler instance. This is `.info` by default.
    ///   - lokiURL: client supplied Grafana Loki base URL
    ///   - headers: These headers will be added to all requests sent to Grafana Loki.
    ///   - sendAsJSON: Indicates if the logs should be sent to Loki as JSON.
    ///                 This should not be required in most cases. By default this is false.
    ///                 Logs will instead be sent as snappy compressed protobuf,
    ///                 which is much smaller and should therefor use less bandwidth.
    ///                 This is also the recommended way by Loki.
    ///   - batchSize: The size of a single batch of data. Once this limit is exceeded the batch of logs will be sent to Loki.
    ///                This is 10 log entries by default.
    ///   - maxBatchTimeInterval: The maximum amount of time in seconds to elapse until a batch is sent to Loki.
    ///                           This limit is set to 5 minutes by default. If a batch is not "full" after the end of the interval, it will be sent to Loki.
    ///                           The option should prevent leaving logs in memory for too long without sending them.
    ///                           `nil` disables time-based sending: a batch goes out only once it is full or on ``flush()``.
    ///                           Handlers sharing a `label` share one batcher, configured by the first of them.
    public init(
        label: String,
        logLevel: Logger.Level = .info,
        lokiURL: URL,
        auth: LokiAuth = .none,
        headers: [String: String] = [:],
        sendAsJSON: Bool = false,
        batchSize: Int = 10,
        maxBatchTimeInterval: TimeInterval? = 5 * 60,
        indexedMetadataKeys: LabelsSet = Self.defaultIndexedLabels,
        metadataProvider: Logger.MetadataProvider? = nil
    ) {
        self.init(
            label: label,
            logLevel: logLevel,
            lokiURL: lokiURL,
            auth: auth,
            headers: headers,
            sendAsJSON: sendAsJSON,
            batchSize: batchSize,
            maxBatchTimeInterval: maxBatchTimeInterval,
            session: URLSession(configuration: .ephemeral),
            includeLabels: indexedMetadataKeys,
            metadataProvider: metadataProvider
        )
    }
    
    /// Initializes a ``LokiLogHandler`` whose batches are stored in `outbox` and delivered from disk,
    /// so they survive offline periods and app kills. Pass the same outbox to every handler.
    public init(
        label: String,
        logLevel: Logger.Level = .info,
        outbox: LokiOutbox,
        batchSize: Int = 10,
        maxBatchTimeInterval: TimeInterval? = 5 * 60,
        indexedMetadataKeys: LabelsSet = Self.defaultIndexedLabels,
        metadataProvider: Logger.MetadataProvider? = nil
    ) {
        self.init(
            label: label,
            logLevel: logLevel,
            // Unused: the outbox's transport owns the URL.
            lokiURL: outbox.outbox.directory,
            sendAsJSON: outbox.sendAsJSON,
            batchSize: batchSize,
            maxBatchTimeInterval: maxBatchTimeInterval,
            session: URLSession.shared,
            includeLabels: indexedMetadataKeys,
            metadataProvider: metadataProvider,
            outbox: outbox
        )
    }

    /// Sends every pending batch of every handler now and waits until the requests complete.
    ///
    /// Call it when the process is about to be suspended or terminated (e.g. an iOS app entering the background),
    /// where a time-based send would never fire. Entries logged a moment earlier may still be on their way
    /// into the batch and miss this flush.
    public static func flush() async {
        let batchers = cache.withLockedValue { Array($0.values) }
        await withTaskGroup(of: Void.self) { group in
            for batcher in batchers {
                group.addTask { await batcher.flush() }
            }
        }
    }

    /// This method is called when a `LogHandler` must emit a log message. There is no need for the `LogHandler` to
    /// check if the `level` is above or below the configured `logLevel` as `Logger` already performed this check and
    /// determined that a message should be logged.
    ///
    /// - parameters:
    ///     - level: The log level the message was logged at.
    ///     - message: The message to log. To obtain a `String` representation call `message.description`.
    ///     - metadata: The metadata associated to this log message.
    ///     - source: The source where the log message originated, for example the logging module.
    ///     - file: The file the log message was emitted from.
    ///     - function: The function the log line was emitted from.
    ///     - line: The line the log message was emitted from.
    public func log(level: Logger.Level, message: Logger.Message, metadata: Logger.Metadata?, source: String, file: String, function: String, line: UInt) {
        let metadata = self.metadata
            .merging(metadataProvider?.get() ?? [:]) { old, _ in old }
            .merging(metadata ?? [:]) { _, new in new }
            .merging(
                [
                    Labels.level.rawValue: .string(level.rawValue),
                    Labels.label.rawValue: .string(label),
                    Labels.source.rawValue: .string(source),
                    Labels.file.rawValue: .string(file),
                    Labels.function.rawValue: .string(function),
                    Labels.line.rawValue: .string(String(line))
                ]
            ) { metadata, _ in
                metadata
            }
        let metadataString = metadata.isEmpty
        ? prettyMetadata
        : prettify(metadata)
        
        let timestamp = Date()
        let message = "\("[\(level.rawValue.uppercased())]".consoleStyle(level.style))\(metadataString.isEmpty ? "" : " \(metadataString)") \(message)"
        let log = (timestamp, message)
        let labels = metadata.filter { includeLabels.contains($0.key) }.mapValues(\.description)
        Task { [self, labels] in
            await batcher.addEntryToBatch(log, with: labels)
        }
    }
    
    /// Add, remove, or change the logging metadata.
    ///
    /// - note: `LogHandler`s must treat logging metadata as a value type. This means that the change in metadata must
    ///         only affect this very `LogHandler`.
    ///
    /// - parameters:
    ///    - metadataKey: The key for the metadata item
    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get {
            metadata[key]
        }
        set(newValue) {
            metadata[key] = newValue
        }
    }
    
    private var prettyMetadata = ""
    
    /// Get or set the entire metadata storage as a dictionary.
    ///
    /// - note: `LogHandler`s must treat logging metadata as a value type. This means that the change in metadata must
    ///         only affect this very `LogHandler`.
    public var metadata = Logger.Metadata() {
        didSet {
            prettyMetadata = prettify(metadata)
        }
    }
    
    /// Get or set the configured log level.
    ///
    /// - note: `LogHandler`s must treat the log level as a value type. This means that the change in metadata must
    ///         only affect this very `LogHandler`. It is acceptable to provide some form of global log level override
    ///         that means a change in log level on a particular `LogHandler` might not be reflected in any
    ///        `LogHandler`.
    public var logLevel: Logger.Level
    
    private func prettify(_ metadata: Logger.Metadata) -> String {
        let metadata = metadata.filter { !includeLabels.contains($0.key) }
        return metadata.isEmpty ? "" : "[\(metadata.map { "\($0): \($1)" }.sorted().joined(separator: ", "))]"
    }
}

public extension LokiLogHandler {
	
	  static var defaultIndexedLabels = LabelsSet(Labels.allCases.map(\.rawValue))
}
