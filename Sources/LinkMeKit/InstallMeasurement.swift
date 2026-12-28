import Foundation
import CryptoKit

/// One process-wide owner shared by the Swift, Flutter and React Native adapters.
/// The host supplies its existing first-run decision. Missing state never implies fresh.
@objc(LinkMeInstall)
public final class LinkMeInstall: NSObject, @unchecked Sendable {
  public static let shared = LinkMeInstall()
  private struct Event: Codable {
    let id: String
    let receipt: String?
  }
  private struct Record: Codable {
    var installation: String?
    var sdkVersion: String?
    var opened: Date?
    var lifecycle: String?
    var basis: String?
    var pending: [Event] = []
    var next: Date?
    var retries = 0
  }
  private let queue: DispatchQueue
  private static let sdkVersion = "0.4.0"
  private var scope: String?
  private var file: URL?
  private var state = Record()
  private var granted = false
  private var endpoint: URL?
  private var headers = [String:String]()
  private var common = [String:Any]()
  private let directory: URL
  private let session: URLSession
  private var task: URLSessionDataTask?
  private var generation = 0
  private var held = [String]()
  private var awaitingFirstConfiguration = true
  private var launchClassification: (lifecycle: String, basis: String)?
  private var ownerApp: String?
  private var unknown = false
  private var openTime: Date?
  private let clock: () -> Date

  internal init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("LinkMe/Install", isDirectory: true), session: URLSession = .shared,
    queue: DispatchQueue = DispatchQueue(label: "me.link.installs", qos: .utility),
    clock: @escaping () -> Date = Date.init) {
    self.queue = queue
    self.directory = directory
    self.session = session
    self.clock = clock
    super.init()
  }

  private func save() throws {
    guard let file else { throw CocoaError(.fileWriteUnknown) }
    try JSONEncoder().encode(state).write(to: file, options: .atomic)
  }
  private func purge() {
    task?.cancel()
    task = nil
    generation += 1
    granted = false
    unknown = false
    ownerApp = nil
    common.removeAll()
    headers.removeAll()
    held.removeAll()
    awaitingFirstConfiguration = false
    launchClassification = nil
    openTime = nil
    state = Record()
    if file != nil { try? save() }
  }

  public func configure(baseURL: URL, appID: String, ingestionKey: String?, environment: String? = nil,
                        consent: String, lifecycle: String = "unknown", basis: String = "host",
                        identifier: String = Bundle.main.bundleIdentifier ?? "") {
    let now = clock()
    queue.async { [self] in
      let name = SHA256.hash(data: Data([appID,environment ?? "",identifier].joined(separator: "|").utf8))
        .map { String(format:"%02x",$0) }.joined()
      do {
        if scope != name {
          // A cold Universal Link can finish before the host supplies its
          // analytics policy. Keep only same-app receipts from this launch.
          let early = awaitingFirstConfiguration && ownerApp == appID ? held : []
          purge()
          scope = nil
          file = nil
          var dir = directory
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          var flags = URLResourceValues()
          flags.isExcludedFromBackup = true
          try dir.setResourceValues(flags)
          let target = dir.appendingPathComponent(name)
          if FileManager.default.fileExists(atPath: target.path) {
            state = try JSONDecoder().decode(Record.self, from: Data(contentsOf: target))
          } else {
            openTime = now
          }
          held = early
          file = target
          scope = name
        }
        ownerApp = appID
        if openTime != nil, launchClassification == nil || lifecycle != "fresh",
           ["fresh","returning","reinstall","restore","reset"].contains(lifecycle),
           ["host","marker"].contains(basis) {
          launchClassification = (lifecycle, basis)
        }
        if consent == "unknown" {
          granted = false
          unknown = true
          generation += 1
          task?.cancel()
          task = nil
          if openTime != nil { try save() } // Empty marker prevents next-launch backfill.
          return
        }
        guard consent == "granted", !appID.isEmpty, !identifier.isEmpty, baseURL.scheme == "https",
              let key = ingestionKey, !key.isEmpty else { purge(); return }
        unknown = false
        granted = true
        if let opened = openTime {
          state.installation = UUID().uuidString
          state.opened = opened
          state.sdkVersion = Self.sdkVersion
          state.lifecycle = launchClassification?.lifecycle ?? "unknown"
          state.basis = launchClassification?.basis ?? "unknown"
          launchClassification = nil
          state.pending = [Event(id: UUID().uuidString,receipt:nil)]
          openTime = nil
        }
        guard let opened = state.opened, let id = state.installation, now.timeIntervalSince(opened) < 86400
        else { purge(); return }
        endpoint = baseURL.appendingPathComponent("api/install-attribution/v1")
        headers = ["x-app-id":appID,"x-api-key":key,"Content-Type":"application/json"]
        common = ["schemaVersion":1,"installationId":id,"platform":"ios","appIdentifier":identifier,
                  "sdk":"LinkMeKit","sdkVersion":state.sdkVersion ?? Self.sdkVersion,"consent":["analytics":"granted"]]
        if let environment { common["environmentId"] = environment }
        for receipt in held where state.pending.count < 16 && !state.pending.contains(where: { $0.receipt == receipt }) {
          state.pending.append(Event(id: UUID().uuidString, receipt:receipt))
        }
        held.removeAll()
        try save()
        flush()
      } catch { granted = false }
    }
  }

  public func attach(_ receipt: String, appID: String) {
    queue.async { [self] in
      guard !appID.isEmpty, UUID(uuidString: receipt) != nil else { return }
      if awaitingFirstConfiguration && ownerApp == nil { ownerApp = appID }
      guard ownerApp == appID else { return }
      if awaitingFirstConfiguration || unknown {
        if held.count < 12 && !held.contains(receipt) { held.append(receipt) }
        return
      }
      guard granted, headers["x-app-id"] == appID, state.pending.count < 16,
            !state.pending.contains(where: { $0.receipt == receipt }) else { return }
      state.pending.append(Event(id: UUID().uuidString, receipt:receipt))
      do { try save(); flush() } catch { granted = false }
    }
  }
  public func stop() { queue.async { [self] in purge() } }

  private func flush() {
    guard granted, task == nil, let url = endpoint, let event = state.pending.first, let opened = state.opened else { return }
    let now = clock()
    guard now.timeIntervalSince(opened) < 86400 else { purge(); return }
    let expected = generation
    if let next = state.next, next > now {
      queue.asyncAfter(deadline: .now() + min(next.timeIntervalSince(now),86400 - now.timeIntervalSince(opened))) { [weak self] in
        guard let self, self.generation == expected else { return }
        self.flush()
      }
      return
    }
    var body = common
    body["eventId"] = event.id
    if let receipt = event.receipt {
      body["kind"] = "evidence"
      body["receipt"] = receipt
    } else {
      body["kind"] = "first_open"
      let format = ISO8601DateFormatter()
      format.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
      body["occurredAt"] = format.string(from:opened)
      body["lifecycle"] = state.lifecycle
      body["basis"] = state.basis
    }
    var request = URLRequest(url:url,timeoutInterval:15)
    request.httpMethod = "POST"
    request.allHTTPHeaderFields = headers
    request.httpBody = try? JSONSerialization.data(withJSONObject:body)
    task = session.dataTask(with:request) { [weak self] _,response,error in
      guard let self else { return }
      self.queue.async {
        guard expected == self.generation, self.state.pending.first?.id == event.id else { return }
        self.task = nil
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if error != nil || status == 0 || status == 408 || status == 429 || status >= 500 {
          self.state.retries += 1
          let backoff = min(3600, pow(2,Double(min(self.state.retries,12))))
          let delay = Double(http?.value(forHTTPHeaderField:"Retry-After") ?? "") ?? 0
          let retry = self.clock().addingTimeInterval(max(delay,backoff))
          guard retry.timeIntervalSince(opened) < 86400 else { self.purge(); return }
          self.state.next = retry
        } else {
          self.state.pending.removeFirst()
          self.state.next = nil
          self.state.retries = 0
        }
        do { try self.save(); self.flush() } catch { self.granted = false }
      }
    }
    task?.resume()
  }

  /// Dynamic bridge allows older cores to report unsupported without an unsafe fallback.
  @objc(attachInstall:)
  public static func attachInstall(_ args:NSDictionary) -> NSNumber {
    guard let receipt = args["receipt"] as? String, let app = args["appId"] as? String else { return false }
    shared.attach(receipt,appID:app)
    return true
  }

  @objc(configureInstall:)
  public static func configureInstall(_ args: NSDictionary) -> NSNumber {
    guard let raw = args["baseUrl"] as? String, let url = URL(string:raw), let app = args["appId"] as? String,
          let policy = args["consent"] as? String else { return false }
    shared.configure(baseURL:url,appID:app,ingestionKey:args["ingestionKey"] as? String,
      environment:args["environmentId"] as? String,consent:policy,lifecycle:args["lifecycle"] as? String ?? "unknown",
      basis:args["basis"] as? String ?? "host")
    return true
  }
}
