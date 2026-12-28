import XCTest
@testable import LinkMeKit

private final class StubURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (HTTPURLResponse, Data?))?
    static var onStart: ((URLRequest) -> Void)?
    static var responseDelay: TimeInterval = 0
    static var stallBody = false
    static var onStop: ((URLRequest) -> Void)?

    private var pendingWork: DispatchWorkItem?

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.onStart?(request)
        var work: DispatchWorkItem!
        work = DispatchWorkItem { [weak self] in
            guard let self, !work.isCancelled, let handler = Self.handler else { return }
            let (response, data) = handler(self.request)
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let data {
                self.client?.urlProtocol(self, didLoad: data)
            }
            if !Self.stallBody { self.client?.urlProtocolDidFinishLoading(self) }
        }
        pendingWork = work
        let delay = Self.responseDelay
        if delay == 0 {
            DispatchQueue.global().async(execute: work)
        } else {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    override func stopLoading() {
        Self.onStop?(request)
        pendingWork?.cancel()
        pendingWork = nil
    }
}

private final class ControlledTask: RequestTask, @unchecked Sendable {
    private let lock = NSLock()
    private var cancellations = 0
    private let onResume: () -> Void
    init(onResume: @escaping () -> Void) { self.onResume = onResume }
    func resume() { onResume() }
    func cancel() { lock.lock(); cancellations += 1; lock.unlock() }
    var cancelCount: Int { lock.lock(); defer { lock.unlock() }; return cancellations }
}

/// Intentionally ignores cancellation and can complete a request more than once.
private final class ControlledTransport: @unchecked Sendable {
    struct Operation {
        let request: URLRequest
        let task: ControlledTask
        let completion: NetworkCompletion
    }
    private let lock = NSLock()
    private var entries: [Operation] = []
    private var onStart: ((Int, URLRequest) -> Void)?
    var operations: [Operation] { lock.lock(); defer { lock.unlock() }; return entries }
    func reset() { lock.lock(); onStart = nil; entries.removeAll(); lock.unlock() }
    func setOnStart(_ handler: @escaping (Int, URLRequest) -> Void) {
        lock.lock(); onStart = handler; lock.unlock()
    }
    func makeTask(_ request: URLRequest, completion: @escaping NetworkCompletion) -> RequestTask {
        lock.lock()
        let index = entries.count
        let task = ControlledTask { [weak self] in
            guard let self else { return }
            self.lock.lock(); let callback = self.onStart; self.lock.unlock()
            callback?(index, request)
        }
        entries.append(Operation(request: request, task: task, completion: completion))
        lock.unlock()
        return task
    }
    func reply(_ index: Int, body: String, status: Int = 200) {
        let operation = operations[index]
        operation.completion(Data(body.utf8), HTTPURLResponse(url: operation.request.url!, statusCode: status, httpVersion: nil, headerFields: nil), nil)
    }
}

final class LinkMeKitTests: XCTestCase {
    private let baseURL = URL(string: "https://edge.example.test")!
    private var clients: [LinkMe] = []
    private var transports: [ControlledTransport] = []

    override func tearDown() {
        clients.forEach { $0.dispose() }
        clients.removeAll()
        transports.forEach { $0.reset() }
        transports.removeAll()
        LinkMe.shared.dispose()
        StubURLProtocol.handler = nil
        StubURLProtocol.onStart = nil
        StubURLProtocol.responseDelay = 0
        StubURLProtocol.stallBody = false
        StubURLProtocol.onStop = nil
        super.tearDown()
    }

    private func makeClient(timeout: TimeInterval = 15) -> LinkMe {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let client = LinkMe(
            urlSession: URLSession(configuration: configuration),
            requestTimeout: timeout
        )
        clients.append(client)
        return client
    }

    private func makeControlledClient(deliveryQueue: DispatchQueue = DispatchQueue(label: "test.linkme.delivery"),
                                      open: (@MainActor (URL) -> Void)? = nil) -> (LinkMe, ControlledTransport) {
        let transport = ControlledTransport()
        transports.append(transport)
        let client = LinkMe(makeTask: transport.makeTask, openExternalURL: open, deliveryQueue: deliveryQueue)
        clients.append(client)
        return (client, transport)
    }

    func testPastedLinksAreExplicitScopedAndNeverFallBack() {
        let (client, transport) = makeControlledClient()
        client.configure(config: .init(baseUrl: baseURL, appId: "app", enablePasteboard: true, sendDeviceInfo: false))
        #if canImport(UIKit)
        let quiet = expectation(description: "no implicit claim")
        client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); quiet.fulfill() }
        wait(for: [quiet], timeout: 1)
        let unscoped = expectation(description: "reject unscoped claim even if enabled")
        client.configure(config: .init(baseUrl: baseURL, allowInferredAttribution: true, sendDeviceInfo: false))
        client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); unscoped.fulfill() }
        wait(for: [unscoped], timeout: 1)
        client.configure(config: .init(baseUrl: baseURL, appId: "app", sendDeviceInfo: false))
        #endif
        for text in ["", "wrong linkme:cid=abcdef12", "linkme:cid=bad",
                     "https://li-nk.me.evil.test/?cid=abcdef12", "https://user@li-nk.me/?cid=abcdef12",
                     "http://li-nk.me/?cid=abcdef12", "https://li-nk.me/?cid=abcdef12&cid=abcdef13",
                     "https://li-nk.me/?cid=abcdef12%0A", String(repeating: "a", count: 2049)] {
            let rejected = expectation(description: "invalid text")
            client.claimPastedLink(text) { payload in XCTAssertNil(payload); rejected.fulfill() }
            wait(for: [rejected], timeout: 1)
        }
        XCTAssertTrue(transport.operations.isEmpty)
        transport.setOnStart { index, request in
            XCTAssertEqual(request.url?.absoluteString, "https://edge.example.test/api/deeplink?cid=abcdef12")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-app-id"), "app")
            transport.reply(index, body: #"{"path":"/welcome"}"#, status: index == 3 ? 404 : 200)
        }
        let routed = expectation(description: "only successful claims emitted")
        routed.expectedFulfillmentCount = 3
        let unsubscribe = client.addListener { payload in XCTAssertEqual(payload.path, "/welcome"); routed.fulfill() }
        for (index, text) in [" linkme:cid=abcdef12 ", "https://go.li-nk.me/?cid=abcdef12",
                              "https://edge.example.test/?cid=abcdef12&extra=discard", "linkme:cid=abcdef12"].enumerated() {
            let done = expectation(description: "explicit claim result")
            client.claimPastedLink(text) { payload in
                XCTAssertEqual(payload?.cid, index == 3 ? nil : "abcdef12")
                done.fulfill()
            }
            wait(for: [done], timeout: 1)
        }
        wait(for: [routed], timeout: 1)
        unsubscribe()
        XCTAssertEqual(transport.operations.count, 4)
    }

    func testConfigure() {
        let url = URL(string: "https://li-nk.me")!
        LinkMe.shared.configure(config: .init(
            baseUrl: url,
            appId: nil,
            appKey: nil,
            enablePasteboard: false,
            sendDeviceInfo: false,
            includeVendorId: false,
            includeAdvertisingId: false
        ))
        let payload = LinkPayload(path: "/welcome", isLinkMe: true, cid: "abc12345", duplicate: true)
        let encoded = try! JSONEncoder().encode(payload)
        let decoded = try! JSONDecoder().decode(LinkPayload.self, from: encoded)
        XCTAssertEqual(decoded.path, "/welcome")
        XCTAssertEqual(decoded.isLinkMe, true)
        XCTAssertEqual(decoded.cid, "abc12345")
        XCTAssertEqual(decoded.duplicate, true)
        XCTAssertNil(LinkMe.Config(baseUrl: url).requestTimeout)
        XCTAssertEqual(LinkMe.Config(baseUrl: url, requestTimeout: 0.25).requestTimeout, 0.25)
        for timeout in [0, -1, TimeInterval.nan, .infinity, 2_147_484] {
            XCTAssertEqual(LinkMe.Config(baseUrl: url, requestTimeout: timeout).requestTimeout, 15)
        }
    }

    func testListenerRemovalIsIdempotentAndIndependent() {
        let first = expectation(description: "first listener")
        let second = expectation(description: "second listener")
        let client = makeClient()
        client.configure(config: .init(baseUrl: baseURL, sendDeviceInfo: false))
        let removeFirst = client.addListener { _ in first.fulfill() }
        let removeSecond = client.addListener { _ in second.fulfill() }

        client._debugEmit(LinkPayload(path: "/one"))
        wait(for: [first, second], timeout: 1)
        removeFirst()
        removeFirst()
        removeSecond()
        removeSecond()
    }

    func testMetadataOnlyAttributionDoesNotReachRoutingListeners() throws {
        let data = try JSONSerialization.data(withJSONObject: ["navigationAllowed": false, "claimId": "inferred", "attributionStatus": "inferred"])
        XCTAssertEqual(try JSONDecoder().decode(LinkPayload.self, from: data).navigationAllowed, false)
        let malformed = Data(#"{"navigationAllowed":"false","path":"/must-not-route"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(LinkPayload.self, from: malformed))
        let received = expectation(description: "metadata response produced")
        let routed = expectation(description: "no routing callback")
        routed.isInverted = true
        StubURLProtocol.handler = { request in
            received.fulfill()
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let client = makeClient()
        client.configure(config: .init(baseUrl: baseURL, appId: "app", sendDeviceInfo: false))
        let remove = client.addListener { _ in routed.fulfill() }
        defer { remove() }
        client.handle(url: URL(string: "https://links.example.test/welcome")!)
        wait(for: [received, routed], timeout: 0.4)
    }

    func testClaimPolicyMetadataSurvivesUrlAnnotationAndDelivery() throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/link-payload.claim-policy-v2.json"))
        let delivered = expectation(description: "claim metadata delivered")
        StubURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
        }
        let client = makeClient()
        client.configure(config: .init(baseUrl: baseURL, appId: "app", sendDeviceInfo: false))
        let remove = client.addListener { payload in
            XCTAssertEqual(payload.claimMethod, "direct_cid")
            XCTAssertEqual(payload.matchConfidence, "high")
            XCTAssertEqual(payload.attributionStatus, "deterministic")
            XCTAssertEqual(payload.claimPolicyVersion, 2)
            XCTAssertEqual(payload.contractVersion, 1)
            XCTAssertNotNil(payload.claimId)
            delivered.fulfill()
        }
        defer { remove() }
        client.handle(url: URL(string: "https://links.example.test/welcome")!)
        wait(for: [delivered], timeout: 1)
    }

    func testSharedV1GoldenFixtureRoundTrips() throws {
        let fixtureURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/link-payload.valid.json")
        let payload = try JSONDecoder().decode(LinkPayload.self, from: Data(contentsOf: fixtureURL))
        XCTAssertEqual(payload.cid, "cid-golden-001")
        XCTAssertEqual(payload.linkId, "link-golden-001")
        XCTAssertEqual(payload.path, "/welcome/春")
        XCTAssertEqual(payload.params?["quote"], "He said \"go\"")
        XCTAssertEqual(payload.custom?["control"], "line\nfeed")
        XCTAssertEqual(payload.duplicate, false)
    }

    func testCrossPlatformUrlHandlerAcceptsForwardedUrl() {
        XCTAssertTrue(makeClient().handle(url: URL(string: "myapp://welcome?cid=abc12345")!))
    }

    func testUniversalLinkResolutionUsesInjectedTransportAndContractHeaders() {
        let requestReceived = expectation(description: "request received")
        let payloadReceived = expectation(description: "payload received")
        var capturedRequest: URLRequest?
        StubURLProtocol.handler = { request in
            capturedRequest = request
            requestReceived.fulfill()
            let body = Data(#"{"linkId":"link-1","path":"/welcome","cid":"cid-1"}"#.utf8)
            return (
                HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!,
                body
            )
        }

        let client = makeClient()
        client.configure(config: .init(
            baseUrl: baseURL,
            appId: "app-1",
            appKey: "key-1",
            sendDeviceInfo: false
        ))
        let removeListener = client.addListener { payload in
            XCTAssertEqual(payload.linkId, "link-1")
            XCTAssertEqual(payload.path, "/welcome")
            XCTAssertEqual(payload.isLinkMe, true)
            payloadReceived.fulfill()
        }
        defer { removeListener() }

        XCTAssertTrue(client.handle(url: URL(string: "https://links.example.test/welcome?source=mail")!))
        wait(for: [requestReceived, payloadReceived], timeout: 1)

        XCTAssertEqual(capturedRequest?.httpMethod, "POST")
        XCTAssertEqual(capturedRequest?.url?.path, "/api/deeplink/resolve-url")
        XCTAssertEqual(capturedRequest?.value(forHTTPHeaderField: "x-app-id"), "app-1")
        XCTAssertEqual(capturedRequest?.value(forHTTPHeaderField: "x-api-key"), "key-1")
        XCTAssertEqual(capturedRequest?.timeoutInterval, 15)
        if let data = capturedRequest.flatMap(Self.bodyData),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            XCTAssertEqual(json["url"] as? String, "https://links.example.test/welcome?source=mail")
        } else {
            XCTFail("Expected a JSON request body")
        }
    }

    func testHttpFailureDoesNotEmitPayload() {
        let requestReceived = expectation(description: "request received")
        let payloadReceived = expectation(description: "payload should not be delivered")
        payloadReceived.isInverted = true
        StubURLProtocol.handler = { request in
            requestReceived.fulfill()
            return (
                HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!,
                Data(#"{"error":"temporarily_unavailable"}"#.utf8)
            )
        }

        let client = makeClient()
        client.configure(config: .init(baseUrl: baseURL, sendDeviceInfo: false))
        let removeListener = client.addListener { _ in payloadReceived.fulfill() }
        defer { removeListener() }

        XCTAssertTrue(client.handle(url: URL(string: "https://links.example.test/failure")!))
        wait(for: [requestReceived, payloadReceived], timeout: 0.25)
    }

    func testRequestDeadlineCancelsSlowTransportWithoutDelivery() {
        let requestReceived = expectation(description: "request received")
        let payloadReceived = expectation(description: "payload should not be delivered")
        payloadReceived.isInverted = true
        StubURLProtocol.responseDelay = 0.2
        StubURLProtocol.onStart = { _ in requestReceived.fulfill() }
        StubURLProtocol.handler = { request in
            return (
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                Data(#"{"path":"/too-late"}"#.utf8)
            )
        }

        let client = makeClient(timeout: 0.05)
        client.configure(config: .init(baseUrl: baseURL, sendDeviceInfo: false))
        let removeListener = client.addListener { _ in payloadReceived.fulfill() }
        defer { removeListener() }

        XCTAssertTrue(client.handle(url: URL(string: "https://links.example.test/slow")!))
        wait(for: [requestReceived, payloadReceived], timeout: 0.35)
    }

    func testConfiguredDeadlineSettlesOnceDespiteIgnoredCancellationAndAllowsRecovery() {
        let (client, transport) = makeControlledClient()
        let started = expectation(description: "first request")
        transport.setOnStart { _, _ in started.fulfill() }
        client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false, requestTimeout: 0.03))
        let timedOut = expectation(description: "deadline completion exactly once")
        timedOut.assertForOverFulfill = true
        client.claimDeferredIfAvailable { payload in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertNil(payload)
            timedOut.fulfill()
        }
        wait(for: [started, timedOut], timeout: 1)
        XCTAssertEqual(transport.operations[0].request.timeoutInterval, 0.03)
        XCTAssertEqual(transport.operations[0].task.cancelCount, 1)
        transport.reply(0, body: #"{"path":"/late"}"#)
        transport.reply(0, body: #"{"path":"/duplicate"}"#)
        let initial = expectation(description: "no late payload")
        client.getInitialLink { payload in XCTAssertNil(payload); initial.fulfill() }
        wait(for: [initial], timeout: 1)

        let recovery = expectation(description: "recovery response")
        transport.setOnStart { index, _ in transport.reply(index, body: #"{"path":"/recovered"}"#) }
        client.claimDeferredIfAvailable { payload in
            XCTAssertEqual(payload?.path, "/recovered")
            recovery.fulfill()
        }
        wait(for: [recovery], timeout: 1)
        XCTAssertEqual(transport.operations[1].task.cancelCount, 0)
    }

    func testLifecycleChangesCancelPendingClaimsAndIgnoreLateRouting() {
        for change in ["configure", "identity", "dispose", "cancel"] {
            let (client, transport) = makeControlledClient(open: { _ in XCTFail("Old browser launch") })
            client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false))
            let started = expectation(description: "started \(change)")
            transport.setOnStart { _, _ in started.fulfill() }
            let completed = expectation(description: "cancelled \(change)")
            completed.assertForOverFulfill = true
            client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); completed.fulfill() }
            wait(for: [started], timeout: 1)
            switch change {
            case "configure": client.configure(config: .init(baseUrl: baseURL, appId: "app-b", allowInferredAttribution: true, sendDeviceInfo: false))
            case "identity": client.setUserId("new-user")
            case "dispose": client.dispose()
            default: client.cancelPendingRequests()
            }
            wait(for: [completed], timeout: 1)
            XCTAssertEqual(transport.operations[0].task.cancelCount, 1)
            transport.reply(0, body: #"{"path":"/old","forceRedirectWeb":true,"webFallbackUrl":"https://must-not-open.example"}"#)
            let checked = expectation(description: "late response ignored")
            client.getInitialLink { payload in XCTAssertNil(payload); checked.fulfill() }
            wait(for: [checked], timeout: 1)
        }
    }

    func testResponseAlreadyQueuedForDeliveryCannotCrossAppConfiguration() {
        let delivery = DispatchQueue(label: "test.held.delivery")
        let (client, transport) = makeControlledClient(deliveryQueue: delivery)
        client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false))
        let started = expectation(description: "request started")
        transport.setOnStart { _, _ in started.fulfill() }
        let completed = expectation(description: "stale delivery settled")
        client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); completed.fulfill() }
        wait(for: [started], timeout: 1)
        delivery.suspend()
        transport.reply(0, body: #"{"path":"/old-app"}"#)
        client.configure(config: .init(baseUrl: baseURL, appId: "app-b", allowInferredAttribution: true, sendDeviceInfo: false))
        delivery.resume()
        wait(for: [completed], timeout: 1)
        XCTAssertEqual(transport.operations[0].task.cancelCount, 0, "HTTP finished before reconfigure; delivery still needs a lifecycle guard")
    }

    func testScheduledBrowserLaunchIsCancelledByReconfiguration() {
        let (client, transport) = makeControlledClient(open: { _ in XCTFail("Stale scheduled browser launch") })
        client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false))
        let started = expectation(description: "request started")
        transport.setOnStart { _, _ in started.fulfill() }
        let responseProcessed = DispatchSemaphore(value: 0)
        client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); responseProcessed.signal() }
        wait(for: [started], timeout: 1)
        transport.reply(0, body: #"{"forceRedirectWeb":true,"webFallbackUrl":"https://browser.example/landing"}"#)
        // Hold main until the SDK has queued the browser operation, then revoke
        // its generation before main can perform that operation.
        XCTAssertEqual(responseProcessed.wait(timeout: .now() + 1), .success)
        client.configure(config: .init(baseUrl: baseURL, appId: "app-b", allowInferredAttribution: true, sendDeviceInfo: false))
        let drained = expectation(description: "main launch queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }

    func testForcedWebLaunchesOnceOnMainAndSuppressesRoutingAndCompletionPayload() {
        let opened = expectation(description: "one browser launch")
        opened.assertForOverFulfill = true
        let (client, transport) = makeControlledClient(open: { url in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(url.absoluteString, "https://browser.example/landing?utm_source=mail")
            opened.fulfill()
        })
        client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false))
        let remove = client.addListener { _ in XCTFail("Forced web routed to app") }
        defer { remove() }
        transport.setOnStart { index, _ in
            transport.reply(index, body: #"{"forceRedirectWeb":true,"webFallbackUrl":"https://browser.example/landing?utm_source=mail"}"#)
            transport.reply(index, body: #"{"forceRedirectWeb":true,"webFallbackUrl":"https://browser.example/landing?utm_source=mail"}"#)
        }
        let completed = expectation(description: "forced response")
        completed.assertForOverFulfill = true
        client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); completed.fulfill() }
        wait(for: [opened, completed], timeout: 1)
    }

    func testAppSwitchResetsInitialPayloadIdentityAndTrackingScope() {
        let (client, transport) = makeControlledClient()
        client.configure(config: .init(baseUrl: baseURL, appId: "app-a", appKey: "key-a", allowInferredAttribution: true, sendDeviceInfo: false))
        client.setUserId("user-a")
        transport.setOnStart { index, _ in transport.reply(index, body: #"{"path":"/old","cid":"old-cid","linkId":"old-link"}"#) }
        let first = expectation(description: "old claim")
        client.claimDeferredIfAvailable { payload in XCTAssertEqual(payload?.cid, "old-cid"); first.fulfill() }
        wait(for: [first], timeout: 1)
        client.configure(config: .init(baseUrl: baseURL, appId: "app-b", appKey: "key-b", allowInferredAttribution: true, sendDeviceInfo: false, requestTimeout: 2))
        let initial = expectation(description: "new initial state")
        client.getInitialLink { payload in XCTAssertNil(payload); initial.fulfill() }
        wait(for: [initial], timeout: 1)
        let tracked = expectation(description: "new app event")
        transport.setOnStart { index, request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-app-id"), "app-b")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "key-b")
            XCTAssertEqual(request.timeoutInterval, 2)
            let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            XCTAssertEqual(body["type"] as? String, "new-event")
            XCTAssertNil(body["userId"])
            XCTAssertNil(body["cid"])
            XCTAssertNil(body["linkId"])
            transport.reply(index, body: "{}")
            tracked.fulfill()
        }
        client.track(event: "new-event")
        wait(for: [tracked], timeout: 1)
    }

    func testReentrantLifecycleChangeStopsLaterListenersAndOldCompletion() {
        for change in ["configure", "identity", "dispose", "cancel"] {
            let (client, transport) = makeControlledClient()
            client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false))
            transport.setOnStart { index, _ in transport.reply(index, body: #"{"path":"/route"}"#) }
            let first = expectation(description: "first listener \(change)")
            let removeFirst = client.addListener { _ in
                switch change {
                case "configure": client.configure(config: .init(baseUrl: self.baseURL, appId: "app-b", allowInferredAttribution: true, sendDeviceInfo: false))
                case "identity": client.setUserId("new-user")
                case "dispose": client.dispose()
                default: client.cancelPendingRequests()
                }
                first.fulfill()
            }
            let removeLater = client.addListener { _ in XCTFail("Later listener received invalidated result") }
            let completed = expectation(description: "old completion settled")
            client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); completed.fulfill() }
            wait(for: [first, completed], timeout: 1)
            removeFirst(); removeFirst(); removeLater()
        }
    }

    func testPreconfigureURLIsProcessedOnceAndDoesNotReplayToNewListeners() {
        let (client, transport) = makeControlledClient()
        client.handle(url: URL(string: "https://links.example.test/?cid=cold1234")!)
        transport.setOnStart { index, request in
            XCTAssertEqual(request.url?.query, "cid=cold1234")
            transport.reply(index, body: #"{"path":"/cold"}"#)
        }
        let delivered = expectation(description: "cold URL delivery")
        let remove = client.addListener { payload in XCTAssertEqual(payload.path, "/cold"); delivered.fulfill() }
        client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false))
        wait(for: [delivered], timeout: 1)
        remove()
        let removeLater = client.addListener { _ in XCTFail("Unexpected listener replay") }
        let initial = expectation(description: "explicit initial replay")
        client.getInitialLink { payload in XCTAssertEqual(payload?.path, "/cold"); initial.fulfill() }
        wait(for: [initial], timeout: 1)
        removeLater()
        XCTAssertEqual(transport.operations.count, 1)
    }

    func testDeadlineCancelsURLSessionWithAResponseBodyThatNeverFinishes() {
        let stopped = expectation(description: "URLSession transport cancelled during body read")
        StubURLProtocol.stallBody = true
        StubURLProtocol.onStop = { _ in stopped.fulfill() }
        StubURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"path":"#.utf8))
        }
        let client = makeClient()
        client.configure(config: .init(baseUrl: baseURL, appId: "app-a", allowInferredAttribution: true, sendDeviceInfo: false, requestTimeout: 0.05))
        let completed = expectation(description: "stalled body settled once")
        completed.assertForOverFulfill = true
        client.claimDeferredIfAvailable { payload in XCTAssertNil(payload); completed.fulfill() }
        wait(for: [stopped, completed], timeout: 1)
    }

    func testConcurrentCompletionCancellationAndDeadlineSettleEachRequestOnce() {
        final class Counts: @unchecked Sendable {
            let lock = NSLock()
            var values: [Int: Int] = [:]
            func increment(_ index: Int) { lock.lock(); values[index, default: 0] += 1; lock.unlock() }
        }
        let counts = Counts()
        let completed = expectation(description: "one completion per racing request")
        completed.expectedFulfillmentCount = 100
        completed.assertForOverFulfill = true
        let group = DispatchGroup()
        var scopes: [RequestScope] = []
        for index in 0..<100 {
            let transport = ControlledTransport()
            transports.append(transport)
            let scope = RequestScope(urlSession: .shared, makeTask: transport.makeTask)
            scopes.append(scope)
            var request = URLRequest(url: baseURL)
            request.timeoutInterval = 0.001
            scope.start(request) { _, _, _ in counts.increment(index); completed.fulfill() }
            group.enter()
            DispatchQueue.global().async { transport.reply(0, body: "{}"); group.leave() }
            group.enter()
            DispatchQueue.global().async { scope.cancelAll(); group.leave() }
        }
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(group.wait(timeout: .now() + 1), .success)
        scopes.forEach { $0.cancelAll() }
        counts.lock.lock()
        let result = counts.values
        counts.lock.unlock()
        XCTAssertEqual(result.count, 100)
        XCTAssertTrue(result.values.allSatisfy { $0 == 1 })
    }

    #if canImport(UIKit)
    func testUIKitMetadataForAQueuedURLIsCollectedOnMainWithoutVendorIdentifier() {
        let (client, transport) = makeControlledClient()
        let received = expectation(description: "UIKit metadata on main")
        transport.setOnStart { index, request in
            XCTAssertTrue(Thread.isMainThread)
            let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let device = body["device"] as! [String: Any]
            XCTAssertEqual(device["platform"] as? String, "ios")
            XCTAssertNotNil(device["osVersion"])
            XCTAssertNotNil(device["deviceModel"])
            XCTAssertNil(device["device_id"])
            transport.reply(index, body: #"{"path":"/metadata"}"#)
            received.fulfill()
        }
        let delivered = expectation(description: "metadata request delivered")
        let remove = client.addListener { _ in delivered.fulfill() }
        client.handle(url: URL(string: "https://links.example.test/metadata")!)
        client.configure(config: .init(baseUrl: baseURL, sendDeviceInfo: true, includeVendorId: false))
        wait(for: [received, delivered], timeout: 1)
        remove()
    }
    #endif

    private func lifecycleArgs(_ action: String, owner: String = "owner-a", generation: Int = 1,
                               extra: [String: Any] = [:]) -> NSDictionary {
        var args: [String: Any] = ["contractVersion": 1, "ownerId": owner, "clientGeneration": generation, "action": action]
        if action == "configure" {
            args.merge(["baseUrl": baseURL.absoluteString, "appId": "app-a", "appKey": "key-a", "allowInferredAttribution": true, "sendDeviceInfo": false,
                        "includeVendorId": false, "requestTimeoutMs": 750]) { _, new in new }
        }
        args.merge(extra) { _, new in new }
        return args as NSDictionary
    }

    private func lifecycleCall(_ client: LinkMe, _ args: NSDictionary) -> NSDictionary {
        let object: NSObject = client
        XCTAssertTrue(object.responds(to: NSSelectorFromString("linkmeLifecycle:")))
        return object.perform(NSSelectorFromString("linkmeLifecycle:"), with: args)!.takeUnretainedValue() as! NSDictionary
    }

    private func lifecycleRead(_ client: LinkMe, _ args: NSDictionary, _ completion: @escaping (NSDictionary) -> Void) {
        let object: NSObject = client
        let callback: @convention(block) (NSDictionary) -> Void = completion
        object.perform(NSSelectorFromString("linkmeLifecycleRead:completion:"), with: args, with: callback)
    }

    func testLifecycleObjectiveCSelectorsValidateBeforeMutationAndReplayControlOnce() {
        let (client, transport) = makeControlledClient()
        let version = client.perform(NSSelectorFromString("linkmeLifecycleVersion"))!.takeUnretainedValue() as! NSNumber
        XCTAssertEqual(version.intValue, 1)
        let configure = lifecycleArgs("configure")
        XCTAssertEqual(lifecycleCall(client, configure)["ok"] as? Bool, true)
        let started = expectation(description: "owned HTTP started")
        transport.setOnStart { _, _ in started.fulfill() }
        let completed = expectation(description: "read completed")
        lifecycleRead(client, lifecycleArgs("claimDeferredIfAvailable")) { frame in
            XCTAssertEqual(frame["ok"] as? Bool, true)
            XCTAssertEqual(frame["ownerId"] as? String, "owner-a")
            XCTAssertEqual(frame["clientGeneration"] as? Int, 1)
            XCTAssertEqual((frame["payload"] as? NSDictionary)?["path"] as? String, "/owned")
            completed.fulfill()
        }
        wait(for: [started], timeout: 1)
        XCTAssertEqual(transport.operations[0].request.timeoutInterval, 0.75)
        XCTAssertEqual(lifecycleCall(client, configure)["duplicate"] as? Bool, true)
        XCTAssertEqual(transport.operations[0].task.cancelCount, 0)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", extra: ["appId": "changed"]))["error"] as? String, "generation_conflict")
        for invalid in [0, -1, 1.5, "15"] as [Any] {
            XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", generation: 2, extra: ["requestTimeoutMs": invalid]))["error"] as? String, "invalid_args")
        }
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", generation: 2, extra: ["sendDeviceInfo": "false"]))["error"] as? String, "invalid_args")
        transport.reply(0, body: #"{"path":"/owned"}"#)
        wait(for: [completed], timeout: 1)
    }

    func testLifecycleFramesStampOwnerAndGenerationAtPublicationAndRemovalIsIdempotent() {
        let (client, _) = makeControlledClient()
        let first = expectation(description: "first frame")
        let second = expectation(description: "second frame")
        var frames: [NSDictionary] = []
        let callback: @convention(block) (NSDictionary) -> Void = { frame in
            frames.append(frame)
            if frames.count == 1 { first.fulfill() } else if frames.count == 2 { second.fulfill() }
            else { XCTFail("Removed or unowned listener fired") }
        }
        let token = client.perform(NSSelectorFromString("linkmeLifecycleListen:"), with: callback)!.takeUnretainedValue() as! NSString
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure"))["ok"] as? Bool, true)
        client._debugEmit(LinkPayload(path: "/first", claimId: "receipt", claimMethod: "direct_cid", navigationAllowed: true))
        wait(for: [first], timeout: 1)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("cancelPendingRequests", generation: 2))["ok"] as? Bool, true)
        client._debugEmit(LinkPayload(path: "/second"))
        wait(for: [second], timeout: 1)
        XCTAssertEqual(frames[0]["clientGeneration"] as? Int, 1)
        XCTAssertEqual(frames[1]["clientGeneration"] as? Int, 2)
        XCTAssertEqual(frames[0]["ownerId"] as? String, "owner-a")
        XCTAssertEqual((frames[0]["payload"] as? NSDictionary)?["claimId"] as? String, "receipt")
        client.perform(NSSelectorFromString("linkmeLifecycleUnlisten:"), with: token)
        client.perform(NSSelectorFromString("linkmeLifecycleUnlisten:"), with: token)
        client._debugEmit(LinkPayload(path: "/removed"))
        let barrier = expectation(description: "delivery drained")
        client.getInitialLink { _ in barrier.fulfill() }
        wait(for: [barrier], timeout: 1)
        XCTAssertEqual(frames.count, 2)
    }

    func testLifecycleCancellationDropsOldReadAndDuplicateCancelDoesNotCancelNewWork() {
        let (client, transport) = makeControlledClient()
        _ = lifecycleCall(client, lifecycleArgs("configure"))
        var started = expectation(description: "old request")
        transport.setOnStart { _, _ in started.fulfill() }
        let old = expectation(description: "old response withheld")
        lifecycleRead(client, lifecycleArgs("claimDeferredIfAvailable")) { frame in
            XCTAssertEqual(frame["error"] as? String, "owner_changed")
            XCTAssertNil(frame["payload"])
            old.fulfill()
        }
        wait(for: [started], timeout: 1)
        let cancel = lifecycleArgs("cancelPendingRequests", generation: 2)
        XCTAssertEqual(lifecycleCall(client, cancel)["ok"] as? Bool, true)
        wait(for: [old], timeout: 1)
        XCTAssertEqual(transport.operations[0].task.cancelCount, 1)
        transport.reply(0, body: #"{"path":"/late"}"#)
        started = expectation(description: "new request")
        let fresh = expectation(description: "fresh response")
        lifecycleRead(client, lifecycleArgs("claimDeferredIfAvailable", generation: 2)) { frame in
            XCTAssertEqual(frame["ok"] as? Bool, true)
            XCTAssertEqual(frame["ownerId"] as? String, "owner-a")
            XCTAssertEqual(frame["clientGeneration"] as? Int, 2)
            let payload = frame["payload"] as? NSDictionary
            XCTAssertEqual(payload?["path"] as? String, "/fresh")
            XCTAssertNil(payload?["ownerId"])
            fresh.fulfill()
        }
        wait(for: [started], timeout: 1)
        XCTAssertEqual(lifecycleCall(client, cancel)["duplicate"] as? Bool, true)
        XCTAssertEqual(transport.operations[1].task.cancelCount, 0)
        transport.reply(1, body: #"{"path":"/fresh","ownerId":"attacker","clientGeneration":999}"#)
        wait(for: [fresh], timeout: 1)
    }

    func testLifecycleOwnershipConflictsStaleCommandsAndDisposeReplayCannotRestoreOldContext() {
        let (client, _) = makeControlledClient()
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure"))["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", owner: "owner-b"))["error"] as? String, "owner_conflict")
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("cancelPendingRequests", owner: "owner-b", generation: 2))["error"] as? String, "owner_changed")
        let foreign = expectation(description: "foreign read denied")
        lifecycleRead(client, lifecycleArgs("getInitialLink", owner: "owner-b")) { frame in
            XCTAssertEqual(frame["error"] as? String, "owner_changed"); XCTAssertNil(frame["payload"]); foreign.fulfill()
        }
        wait(for: [foreign], timeout: 1)
        let identity = lifecycleArgs("setUserId", generation: 2, extra: ["userId": "user-a"])
        XCTAssertEqual(lifecycleCall(client, identity)["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, identity)["duplicate"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("setUserId", generation: 2, extra: ["userId": "user-b"]))["error"] as? String, "generation_conflict")
        let disposal = lifecycleArgs("dispose", generation: 3)
        XCTAssertEqual(lifecycleCall(client, disposal)["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, disposal)["duplicate"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", generation: 1))["error"] as? String, "stale_generation")
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", owner: "owner-b"))["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("dispose", owner: "owner-b", generation: 2))["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", generation: 2))["error"] as? String, "stale_generation")
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", generation: 4))["ok"] as? Bool, true)
    }

    func testLifecycleHeaderValidationAndDirectNativeControlWithdrawsWrapperOwnership() {
        let (client, _) = makeControlledClient()
        for fields: [String: Any] in [["contractVersion": true], ["clientGeneration": true], ["clientGeneration": 1.5], ["clientGeneration": -1], ["ownerId": ""], ["ownerId": String(repeating: "x", count: 129)]] {
            XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", extra: fields))["error"] as? String, "invalid_args")
        }
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure"))["ok"] as? Bool, true)
        client.setUserId("native-host-user")
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("track", extra: ["event": "old-owner"]))["error"] as? String, "owner_changed")
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("configure", generation: 2))["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("setUserId", generation: 3, extra: ["userId": " "]))["error"] as? String, "invalid_args")
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("setAdvertisingConsent", generation: 3, extra: ["granted": 1]))["error"] as? String, "invalid_args")
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("setAdvertisingConsent", generation: 3, extra: ["granted": false]))["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("setReady", generation: 3))["ok"] as? Bool, true)
        XCTAssertEqual(lifecycleCall(client, lifecycleArgs("track", generation: 2, extra: ["event": "stale"]))["error"] as? String, "stale_generation")
    }

    private static func bodyData(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: 4096)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data.isEmpty ? nil : data
    }
}

extension LinkMeKitTests {
    func testNativeInstallEntryPointsAreVisibleToBothWrappers() throws {
        let owner = try XCTUnwrap(NSClassFromString("LinkMeInstall") as? NSObject.Type)
        XCTAssertTrue(owner === LinkMeInstall.self)
        // React Native calls class methods. Flutter probes the configured instance.
        for name in ["configureInstall:", "attachInstall:"] {
            let selector = NSSelectorFromString(name)
            XCTAssertTrue(owner.responds(to: selector), name)
        }
        for name in ["configureInstall:", "recoverInstallReference:"] {
            let selector = NSSelectorFromString(name)
            let core = LinkMe.shared as NSObject
            guard core.responds(to: selector) else { return XCTFail(name) }
            let invalid = core.perform(selector, with: NSDictionary())?.takeUnretainedValue()
            XCTAssertEqual((invalid as? NSNumber)?.boolValue, false)
        }
    }

    func testConsentCannotBackfillAcrossLaunchesAndWithdrawalPurgesPendingEvidence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let queue = DispatchQueue(label: "test.install.marker")
        func owner() -> LinkMeInstall { LinkMeInstall(directory: directory, session: session, queue: queue) }
        func set(_ subject: LinkMeInstall, _ consent: String, app: String = "app") {
            subject.configure(baseURL: baseURL, appID: app, ingestionKey: "fixture", consent: consent,
                              lifecycle: "fresh", identifier: "test.app")
            queue.sync {}
        }
        func verifyMarkers(_ count: Int) throws {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, count)
            for file in files {
                let record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
                XCTAssertNil(record["installation"])
                XCTAssertNil(record["opened"])
                XCTAssertEqual((record["pending"] as? [Any])?.count, 0)
            }
        }

        StubURLProtocol.onStart = { _ in XCTFail("Attempted retroactive upload") }
        let first = owner()
        set(first, "unknown")
        first.attach(UUID().uuidString, appID: "app")
        queue.sync {}
        try verifyMarkers(1)
        let next = owner()
        set(next, "granted")
        try verifyMarkers(1)

        let started = expectation(description: "explicitly consented upload")
        let stopped = expectation(description: "withdrawal cancels in-flight work")
        StubURLProtocol.onStart = { _ in started.fulfill() }
        StubURLProtocol.onStop = { _ in stopped.fulfill() }
        StubURLProtocol.stallBody = true
        StubURLProtocol.handler = { req in
            (HTTPURLResponse(url: req.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!, nil)
        }
        set(next, "granted", app: "second")
        wait(for: [started], timeout: 3)
        next.attach(UUID().uuidString, appID: "second")
        set(next, "denied", app: "second")
        wait(for: [stopped], timeout: 3)
        try verifyMarkers(2)
        set(owner(), "granted", app: "second")
        try verifyMarkers(2)
    }

    func testOfflineRetryAfterRestartPreservesIdentityAndRespectsServerBackoff() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let queue = DispatchQueue(label: "test.install.retry")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var first: LinkMeInstall? = LinkMeInstall(directory: directory, session: session, queue: queue, clock: { now })
        let limited = expectation(description: "rate limited")
        let retried = expectation(description: "same immutable first open")
        var original: NSDictionary?
        StubURLProtocol.handler = { request in
            let data = Self.bodyData(request) ?? Data()
            let json = (try? JSONSerialization.jsonObject(with: data)) as? NSDictionary
            XCTAssertNotNil(json)
            if let original {
                XCTAssertEqual(original, json)
                retried.fulfill()
                return (HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!, nil)
            }
            original = json
            limited.fulfill()
            return (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil,
                                    headerFields: ["Retry-After": "60"])!, nil)
        }
        first?.configure(baseURL: baseURL, appID: "app", ingestionKey: "fixture", consent: "granted",
                         lifecycle: "fresh", identifier: "test.app")
        wait(for: [limited], timeout: 3)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil).first)
        let checkpoint = expectation(for: NSPredicate { _, _ in
            guard let bytes = try? Data(contentsOf: file),
                  let record = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return false }
            return record["next"] as? Double == now.timeIntervalSinceReferenceDate + 60
        }, evaluatedWith: nil)
        wait(for: [checkpoint], timeout: 3)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("fixture"))
        first = nil
        let restarted = LinkMeInstall(directory: directory, session: session, queue: queue,
                                      clock: { now.addingTimeInterval(61) })
        restarted.configure(baseURL: baseURL, appID: "app", ingestionKey: "rotated", consent: "granted",
                            lifecycle: "returning", identifier: "test.app")
        wait(for: [retried], timeout: 3)
        restarted.stop()
        queue.sync {}
    }

    func testColdRecoveryBeforeConfigurationIsOnlyHeldForTheSameAppAndLaunch() throws {
        for sameApp in [true, false] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:dir) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [StubURLProtocol.self]
            let queue = DispatchQueue(label: "test.install.cold")
            let owner = LinkMeInstall(directory:dir,session:URLSession(configuration:configuration),queue:queue)
            let receipt = UUID().uuidString
            for _ in 0..<2 { owner.attach(receipt, appID: sameApp ? "app" : "other") }
            queue.sync {}
            XCTAssertFalse(FileManager.default.fileExists(atPath:dir.path))
            owner.configure(baseURL:baseURL,appID:"app",ingestionKey:nil,consent:"unknown",
                            lifecycle:"fresh",basis:"marker",identifier:"test.app")
            queue.sync {}
            let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).first)
            XCTAssertFalse(try String(contentsOf:file,encoding:.utf8).contains(receipt))
            StubURLProtocol.stallBody = true
            StubURLProtocol.handler = { request in
                (HTTPURLResponse(url:request.url!,statusCode:202,httpVersion:nil,headerFields:nil)!,nil)
            }
            owner.configure(baseURL:baseURL,appID:"app",ingestionKey:"test",consent:"granted",identifier:"test.app")
            queue.sync {}
            let data = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? [String:Any])
            XCTAssertEqual(data["lifecycle"] as? String, "fresh")
            XCTAssertEqual(data["basis"] as? String, "marker")
            let pending = try XCTUnwrap(data["pending"] as? [[String:Any]])
            XCTAssertEqual(pending.compactMap { $0["receipt"] as? String },sameApp ? [receipt] : [])
            owner.stop()
            queue.sync {}
        }
    }

    func testConsentAndEvidenceShareOneInstallation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:dir) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let owner = LinkMeInstall(directory:dir,session:URLSession(configuration:configuration))
        let sent = expectation(description:"exactly one first open followed by evidence")
        sent.expectedFulfillmentCount = 2
        let receipt = UUID().uuidString
        var id: String?
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path,"/api/install-attribution/v1")
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var bytes = [UInt8](repeating:0,count:4096)
                let n = stream.read(&bytes,maxLength:4096)
                if n > 0 { body.append(contentsOf:bytes.prefix(n)) }
            }
            let json = (try? JSONSerialization.jsonObject(with:body)) as? [String:Any]
            XCTAssertNotNil(json?["installationId"])
            if let id {
                XCTAssertEqual(json?["installationId"] as? String,id)
                XCTAssertEqual(json?["receipt"] as? String,receipt)
            } else {
                id = json?["installationId"] as? String
                XCTAssertEqual(json?["lifecycle"] as? String,"fresh")
                XCTAssertEqual(json?["kind"] as? String,"first_open")
            }
            sent.fulfill()
            return (HTTPURLResponse(url:request.url!,statusCode:202,httpVersion:nil,headerFields:nil)!,nil)
        }
        for consent in ["unknown","granted","granted"] {
            owner.configure(baseURL:baseURL,appID:"app",ingestionKey:"test",consent:consent,lifecycle:"fresh",identifier:"test.app")
        }
        owner.attach(receipt,appID:"app")
        wait(for:[sent],timeout:3)
    }

    func testAccountRecoveryDoesNotCrossLogoutOrExposeTheLastInviteToAnotherUser() {
        let (client, transport) = makeControlledClient()
        client.configure(config: .init(baseUrl: baseURL, appId: "app", sendDeviceInfo: false))
        client.setUserId("one")
        let received = expectation(description: "initial recovery")
        let reply = #"{"receipt":"cc7155dc-204c-4550-86a4-b68bc99f7aad","payload":{"path":"/invite"}}"#
        transport.setOnStart { index, _ in if index == 0 { transport.reply(index, body: reply) } }
        client.recoverInstall(method: "account", reference: String(repeating: "a", count: 48)) {
            XCTAssertEqual($0?.path, "/invite")
            received.fulfill()
        }
        wait(for: [received], timeout: 2)
        let cancelled = expectation(description: "in flight at logout")
        let pending = String(repeating: "b", count: 48)
        client.recoverInstall(method: "account", reference: pending) { payload in
            XCTAssertNil(payload)
            cancelled.fulfill()
        }
        client.setUserId(nil)
        client.setUserId("two")
        transport.reply(1, body: reply)
        let cleared = expectation(description: "no private initial payload")
        client.getInitialLink { payload in XCTAssertNil(payload); cleared.fulfill() }
        let blocked = expectation(description: "no stale retry")
        client.recoverInstall(method: "account", reference: pending) { payload in
            XCTAssertNil(payload)
            blocked.fulfill()
        }
        wait(for: [cancelled, cleared, blocked], timeout: 2)
        XCTAssertEqual(transport.operations.count, 2)
    }

    func testOnlyConfirmedAccountRecoveryReportsCrossDevice() {
        let (client, transport) = makeControlledClient()
        client.configure(config: .init(baseUrl: baseURL, appId: "app", sendDeviceInfo: false))
        let finished = expectation(description: "account and browser")
        finished.expectedFulfillmentCount = 2
        transport.setOnStart { index, request in
            let data = try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            XCTAssertNotNil(data)
            if data?["method"] as? String == "account" {
                XCTAssertEqual(data?["crossDevice"] as? Bool, true)
            } else {
                XCTAssertNil(data?["crossDevice"])
            }
            transport.reply(index, body: #"{"receipt":"cc7155dc-204c-4550-86a4-b68bc99f7aad","payload":{"path":"/invite"}}"#)
        }
        for (method, symbol) in [("account", "a"), ("browser", "b")] {
            client.recoverInstall(method: method, reference: String(repeating: symbol, count: 48), crossDevice: true) { payload in
                XCTAssertEqual(payload?.path, "/invite")
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 3)
    }

    func testNewCodeUsesOnlyExplicitHandoffAndSuppressesDuplicate() {
        let (client,transport) = makeControlledClient()
        client.configure(config:.init(baseUrl:baseURL,appId:"app",sendDeviceInfo:false))
        let route = expectation(description:"one route")
        let code = "linkme:cid="+String(repeating:"a",count:40)
        transport.setOnStart { index,request in
            XCTAssertEqual(request.url?.path,"/api/install-handoff/v1")
            transport.reply(index,body:#"{"receipt":"cc7155dc-204c-4550-86a4-b68bc99f7aad","payload":{"path":"/invite"}}"#)
        }
        client.claimPastedLink(code) { payload in
            XCTAssertEqual(payload?.path,"/invite")
            client.claimPastedLink(code) { second in
                XCTAssertNil(second)
                route.fulfill()
            }
        }
        wait(for:[route],timeout:3)
        XCTAssertEqual(transport.operations.count,1)
    }
}
