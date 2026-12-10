//
//  GameballApp+InAppMessaging.swift
//  Gameball
//

import UIKit

/// Host callbacks for in-app messaging.
///
/// Every method has a default, so a host implements only what it needs. The hooks replace the
/// *action*, never the bookkeeping: the impression, the click and the dismissal are reported
/// whatever a hook returns.
public protocol GameballInAppMessagingDelegate: AnyObject {

    /// Asked immediately before a message would display.
    ///
    /// Return `.later` while the customer is mid-checkout, `.discard` to spend the occurrence.
    /// Defaults to `.show`.
    func gameballShouldDisplay(_ message: GameballInAppMessage) -> GameballDisplayDecision

    /// Return `true` when the host has handled the tap itself, so the SDK does nothing further.
    /// `button` is `nil` for a tap on the message surface. Defaults to `false`.
    func gameballDidHandleAction(_ message: GameballInAppMessage,
                                button: GameballMessageButton?,
                                action: GameballClickAction) -> Bool

    /// Called for every message *selected*, whatever happens to it next.
    func gameballDidSelectMessage(_ message: GameballInAppMessage)

    /// Called for a `navigate` action, for hosts whose router the SDK cannot drive.
    func gameballShouldNavigate(route: String, arguments: [String: Any]?)
}

public extension GameballInAppMessagingDelegate {
    func gameballShouldDisplay(_ message: GameballInAppMessage) -> GameballDisplayDecision {
        return .show
    }

    func gameballDidHandleAction(_ message: GameballInAppMessage,
                                button: GameballMessageButton?,
                                action: GameballClickAction) -> Bool {
        return false
    }

    func gameballDidSelectMessage(_ message: GameballInAppMessage) {}

    func gameballShouldNavigate(route: String, arguments: [String: Any]?) {}
}

/// Owns the in-app messaging service and the host's delegate.
///
/// Exists because a Swift extension cannot hold a stored property, and a computed property cannot
/// be `weak` — while the delegate *must* be weak, since `GameballApp` is an immortal singleton and
/// a strong reference would leak the host's view controller for the life of the app.
///
/// It also exists from first access rather than from `startInAppMessaging`, so assigning the
/// delegate before starting works and call ordering does not matter.
final class InAppMessagingCoordinator {

    static let shared = InAppMessagingCoordinator()

    weak var delegate: GameballInAppMessagingDelegate?

    private let lock = NSLock()
    private var service: InAppMessagingService?
    private var serviceCustomerId: String?
    /// Set when the host opted in before a customer was known. The module then starts itself as
    /// soon as `initializeCustomer` identifies one.
    private var wantsToStart = false
    private var observersRegistered = false
    private var currentWidgetContext: WidgetContext?

    /// Test-only override for the service assembly.
    ///
    /// Without it, exercising the public API means building a real `IAMHTTPClient` and talking to
    /// api.gameball.co, so the end-to-end suite could not drive the surface an integrator actually
    /// calls. The SDK never assigns this.
    var serviceBuilderOverride: ((String) -> InAppMessagingService)?

    private init() {}

    // MARK: - Opt in and out

    var isStarted: Bool {
        lock.lock()
        let current = service
        lock.unlock()
        return current?.isStarted ?? false
    }

    /// The widget context messaging runs with. Read at every sync and when a game opens, so a context changed after start reaches the next one.
    var widgetContext: WidgetContext? {
        lock.lock()
        defer { lock.unlock() }
        return currentWidgetContext
    }

    func start(customerId explicitId: String?, widgetContext: WidgetContext?) {
        lock.lock()
        let changed = currentWidgetContext?.toJson() != widgetContext?.toJson()
        currentWidgetContext = widgetContext
        lock.unlock()
        start(customerId: explicitId, widgetContextChanged: changed)
    }

    func start(customerId explicitId: String?, widgetContextChanged: Bool = false) {
        // Spelled out rather than written as `explicitId ?? GameballApp...currentCustomerId`.
        // That property synchronises on the app's own serial queue, and `notifyCustomerChanged`
        // runs *inside* that queue — reading it there deadlocks. `??` happens to short-circuit,
        // so the terse version is correct today, but it leaves the next edit one keystroke away
        // from a hang that only reproduces for customers who opted in.
        let resolved: String?
        if let explicitId = explicitId {
            resolved = explicitId
        } else {
            resolved = GameballApp.getInstance().currentCustomerId
        }

        lock.lock()
        wantsToStart = true
        let existing = service
        let existingId = serviceCustomerId
        lock.unlock()

        guard let customerId = resolved, !customerId.isEmpty else {
            iamLog("startInAppMessaging was called before a customer was identified; the module "
                 + "will start as soon as initializeCustomer runs")
            return
        }

        // Idempotent for the same customer.
        if let existing = existing, existingId == customerId, existing.isStarted {
            // The same customer keeps its session and gets no sync, so a changed context syncs here, as in setWidgetContext
            if widgetContextChanged { existing.resync() }
            return
        }

        // A different customer refetches and resets caps, so the host need not stop first.
        if let existing = existing, existingId != customerId {
            iamLog("customer changed from \(existingId ?? "none") to \(customerId); resetting")
            existing.stop()
            existing.resetStoredState()
        }

        let built = serviceBuilderOverride?(customerId) ?? buildService(customerId: customerId)
        lock.lock()
        service = built
        serviceCustomerId = customerId
        lock.unlock()

        registerLifecycleObservers()
        built.start()
    }

    func stop() {
        lock.lock()
        wantsToStart = false
        let current = service
        lock.unlock()
        current?.stop()
    }

    /// Swaps the widget context, so later games, syncs and customer changes use it, then syncs again.
    func setWidgetContext(_ widgetContext: WidgetContext?) {
        lock.lock()
        let current = service
        lock.unlock()
        // Asked outside the lock: isStarted waits on the service's queue, where a sync reads this context under the lock
        guard let running = current, running.isStarted else {
            iamLog("setInAppMessagingWidgetContext was called before startInAppMessaging; ignoring it")
            return
        }

        lock.lock()
        // Apps may set it on every screen; the same context needs no new sync
        let changed = currentWidgetContext?.toJson() != widgetContext?.toJson()
        if changed { currentWidgetContext = widgetContext }
        lock.unlock()

        if changed { running.resync() }
    }

    // MARK: - Host wiring

    /// Called from `initializeCustomer`. No-op unless the host opted in.
    ///
    /// Never reads `GameballApp.currentCustomerId`: that takes the app's own serial queue, and this
    /// runs from inside it, so the read would deadlock.
    func notifyCustomerChanged(_ customerId: String) {
        lock.lock()
        let wanted = wantsToStart
        lock.unlock()
        guard wanted else { return }
        start(customerId: customerId)
    }

    /// Called from `sendEvent`. No-op unless the module was started.
    func notifyEvents(_ events: [String: [String: Any]]) {
        lock.lock()
        let current = service
        lock.unlock()
        guard let service = current, service.isStarted else { return }

        for (name, properties) in events {
            service.onCustomEvent(name: name, properties: properties)
        }
    }

    /// Test-only. Returns the coordinator to the state a fresh process would have.
    func resetForTesting() {
        lock.lock()
        let current = service
        service = nil
        serviceCustomerId = nil
        wantsToStart = false
        serviceBuilderOverride = nil
        currentWidgetContext = nil
        lock.unlock()

        current?.stop()
        delegate = nil
    }

    // MARK: - Assembly

    private func buildService(customerId: String) -> InAppMessagingService {
        let store = UserDefaultsIAMStore()
        let transport = IAMHTTPClient(apiKey: { NetworkManager.shared().APIKey },
                                     language: { LanguageHelper.resolveLanguage() })
        let prefetcher = ArtworkPrefetcher()

        // The presenter needs to hand itself to each view as its coordinator, so the reference is
        // captured after construction.
        var presenter: MessageWindowPresenter!
        presenter = MessageWindowPresenter(viewFactory: { context in
            let message = context.message
            return MessageViewFactory.make(
                context: context,
                image: message.imageURL.flatMap { prefetcher.image(for: $0) },
                icon: message.iconURL.flatMap { prefetcher.image(for: $0) },
                coordinator: presenter,
                widgetURL: { widget in GameballApp.inAppWidgetURL(openDetail: widget.openDetail) },
                // Takes the message away having never shown it: no impression is logged and the
                // cap is untouched, so the campaign gets another go at its next trigger rather
                // than being burned by a slow network.
                onWidgetFailed: { presenter.dismiss() })
        })

        let router = MessageActionRouter(
            openURL: { url, external in MessageActionRouter.liveOpenURL(url, external: external) },
            navigate: { route, arguments in
                InAppMessagingCoordinator.shared.delegate?
                    .gameballShouldNavigate(route: route, arguments: arguments)
            },
            dismiss: { presenter.dismiss() })

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

        let service = InAppMessagingService(
            customerId: customerId,
            source: HTTPMessageSource(transport: transport,
                                      appVersion: appVersion,
                                      sdkVersion: SDKInfo.version,
                                      locale: { LanguageHelper.resolveLanguage() },
                                      widgetContext: { InAppMessagingCoordinator.shared.widgetContext?.toJson() }),
            presenter: presenter,
            analytics: BatchedMessageAnalytics(transport: transport,
                                               store: store,
                                               customerId: customerId),
            cap: FrequencyCap(store: store, customerId: customerId),
            cache: CampaignCache(store: store),
            prefetcher: prefetcher,
            variables: VariableSource(transport: transport,
                                      store: store,
                                      customerId: customerId),
            router: router)

        // Each hook is bridged individually and guarded, so a host that returns something odd
        // loses its override rather than its messages.
        service.beforeDisplay = { message in
            guard let delegate = InAppMessagingCoordinator.shared.delegate else { return .show }
            return delegate.gameballShouldDisplay(message)
        }
        service.onActionHandled = { message, button, action in
            guard let delegate = InAppMessagingCoordinator.shared.delegate else { return false }
            return delegate.gameballDidHandleAction(message, button: button, action: action)
        }
        service.onMessageSelected = { message in
            InAppMessagingCoordinator.shared.delegate?.gameballDidSelectMessage(message)
        }

        return service
    }

    /// The widget SDK has no lifecycle observer, so this is new internal machinery. Registered once.
    private func registerLifecycleObservers() {
        lock.lock()
        let already = observersRegistered
        observersRegistered = true
        lock.unlock()
        guard !already else { return }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(handleDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        // A rotation is a display opportunity: a fullscreen authored for one orientation
        // waits in the deferred stack until the device matches it.
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        center.addObserver(self, selector: #selector(handleOrientationChange),
                           name: UIDevice.orientationDidChangeNotification, object: nil)
    }

    @objc private func handleOrientationChange() {
        lock.lock()
        let current = service
        lock.unlock()
        current?.onDisplayOpportunity()
    }

    @objc private func handleDidBecomeActive() {
        lock.lock()
        let current = service
        lock.unlock()
        current?.onForeground()
    }

    @objc private func handleDidEnterBackground() {
        lock.lock()
        let current = service
        lock.unlock()
        current?.onBackground()
    }
}

// MARK: - Public surface

public extension GameballApp {

    /// Whether in-app messaging is running.
    var isInAppMessagingStarted: Bool {
        return InAppMessagingCoordinator.shared.isStarted
    }

    /// The host's in-app messaging callbacks. Held **weakly**.
    ///
    /// May be assigned before or after `startInAppMessaging` — ordering does not matter.
    weak var inAppMessagingDelegate: GameballInAppMessagingDelegate? {
        get { return InAppMessagingCoordinator.shared.delegate }
        set { InAppMessagingCoordinator.shared.delegate = newValue }
    }

    /// Opts in to in-app messaging.
    ///
    /// Idempotent for the same customer: a second call keeps the session, and syncs again only
    /// when its widget context changed. A different customer refetches and resets caps, so the
    /// host need not stop first. Safe to call before `initializeCustomer`: the module starts as
    /// soon as a customer is identified.
    ///
    /// - Parameters:
    ///   - customerId: Defaults to the customer already identified with the SDK.
    ///   - widgetContext: The widget context messages are synced for and the games they open get; without one, items targeted at a context are hidden. Change it later with `setInAppMessagingWidgetContext(_:)`.
    func startInAppMessaging(customerId: String? = nil, widgetContext: WidgetContext? = nil) {
        InAppMessagingCoordinator.shared.start(customerId: customerId, widgetContext: widgetContext)
    }

    /// Changes the widget context and syncs messages again for it, e.g. when the customer picks another branch; ignored until `startInAppMessaging`.
    func setInAppMessagingWidgetContext(_ widgetContext: WidgetContext?) {
        InAppMessagingCoordinator.shared.setWidgetContext(widgetContext)
    }

    /// Opts out: dismisses what is showing, flushes telemetry, clears per-customer state.
    func stopInAppMessaging() {
        InAppMessagingCoordinator.shared.stop()
    }

    /// Logs a purchase.
    ///
    /// Sends an event to Gameball through `sendEvent`, under the reserved name `purchase` with
    /// these fields as its metadata — whether or not in-app messaging is running. When it is,
    /// the purchase also reaches campaigns, which can filter on `productId`, `price`, `currency`
    /// and `quantity` with the same syntax as any other event.
    ///
    /// - Parameters:
    ///   - customerId: Who bought. Required for the same reason `Event` requires it.
    ///   - productId: Identifier of the item bought.
    ///   - price: Unit price.
    ///   - currency: ISO currency code, e.g. `USD`.
    ///   - quantity: Number of units. Defaults to 1.
    ///   - properties: Extra metadata, also available to campaign filters.
    ///   - completion: Called with the send result, as `sendEvent`'s completion is.
    ///   - sessionToken: Passed to `sendEvent`, where it has the same meaning.
    /// - Throws: `GameballError.emptyCustomerId` when `customerId` is empty. Nothing is sent.
    func logPurchase(customerId: String,
                     productId: String,
                     price: Double,
                     currency: String,
                     quantity: Int = 1,
                     properties: [String: Any]? = nil,
                     completion: ((Bool, String?) -> Void)? = nil,
                     sessionToken: String? = nil) throws {
        var metadata: [String: Any] = [
            "productId": productId,
            "price": price,
            "currency": currency,
            "quantity": quantity
        ]
        // Merged last, so a property named like one of the fields above replaces it.
        properties?.forEach { metadata[$0.key] = $0.value }

        let event = try Event(events: [gameballPurchaseEventName: metadata], customerId: customerId)

        // In-app messaging is notified from inside `sendEvent`, by the hook every event goes
        // through, and deliberately not a second time here. A purchase reaches the trigger engine
        // as the event named `purchase` carrying exactly this metadata, so notifying it directly
        // as well would evaluate every purchase twice.
        sendEvent(event, completion: { success, error in completion?(success, error) },
                  sessionToken: sessionToken)
    }
}

extension GameballApp {

    /// Builds the widget URL for a campaign an in-app message opens.
    ///
    /// The campaign supplies only `openDetail`. Everything identifying — api key, customer,
    /// locale, platform, session token, widget context — comes from SDK state, which is why the
    /// campaign payload never carries a URL.
    ///
    /// The host is resolved as configured, then production. `showProfile` takes one per call and
    /// still overrides it there; messaging has no caller to take one from, so without the
    /// configured value a host aimed at a non-production environment would get production here —
    /// which renders as "this campaign is not available" and is indistinguishable from a campaign
    /// that does not exist.
    ///
    /// Navigation is hidden: the message is a card showing one campaign, not the profile, so the
    /// widget's own chrome would offer a way out of the thing the customer was just handed.
    static func inAppWidgetURL(openDetail: String) -> URL? {
        let app = GameballApp.getInstance()
        return inAppWidgetURL(base: app.configuredWidgetUrlPrefix ?? NetworkManager.shared().widgetUrl,
                              customerId: app.currentCustomerId,
                              language: LanguageHelper.resolveLanguage(),
                              apiKey: NetworkManager.shared().APIKey,
                              sessionToken: app.currentSessionToken,
                              openDetail: openDetail,
                              widgetContext: InAppMessagingCoordinator.shared.widgetContext?.toJson())
    }

    /// The same URL from explicit values rather than SDK state, so the composition is testable.
    static func inAppWidgetURL(base: String,
                               customerId: String?,
                               language: String,
                               apiKey: String,
                               sessionToken: String?,
                               openDetail: String,
                               widgetContext: String? = nil) -> URL? {
        guard var components = URLComponents(string: base) else {
            iamLog("could not compose a widget url from base '\(base)'")
            return nil
        }

        var items = [
            URLQueryItem(name: "customerId", value: customerId),
            URLQueryItem(name: "lang", value: language),
            URLQueryItem(name: "apiKey", value: apiKey),
            URLQueryItem(name: "os", value: "iOS"),
            URLQueryItem(name: "sdk", value: SDKInfo.version),
            URLQueryItem(name: "openDetail", value: openDetail),
            URLQueryItem(name: "hideNavigation", value: "true")
        ]
        if let token = sessionToken, !token.isEmpty {
            items.append(URLQueryItem(name: "sessionToken", value: token))
        }
        if let widgetContext = widgetContext {
            items.append(URLQueryItem(name: "context", value: widgetContext))
        }
        // Each value encoded once, leaving only the unreserved characters raw — what the profile
        // widget has done since 3.3.2. `queryItems` leaves a `+` raw, and the widget reads that as
        // a space, so a customer id such as `name+tag@example.com` reached it as someone else.
        components.percentEncodedQueryItems = items.map {
            URLQueryItem(name: $0.name,
                         value: $0.value?.addingPercentEncoding(withAllowedCharacters: widgetQueryValueAllowed))
        }

        let url = components.url
        // Logged because it is otherwise invisible: a campaign that opens on "this campaign is not
        // available" looks identical whether the id is wrong, the customer cannot play it, or the
        // host is pointed at a different widget environment than its api key belongs to. Logged
        // without the api key and the session token, which no console line should carry.
        iamLog("opening widget \(url.map(redactedForLog) ?? "(could not compose)")")
        return url
    }

    /// `url` as a log line, with the value of every credential in its query replaced.
    static func redactedForLog(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "(a url that could not be read back)"
        }
        components.percentEncodedQueryItems = components.percentEncodedQueryItems?.map { item in
            guard widgetQueryCredentials.contains(item.name), item.value != nil else { return item }
            return URLQueryItem(name: item.name, value: "redacted")
        }
        return components.string ?? "(a url that could not be read back)"
    }

    /// Query items a log line never shows the value of.
    private static let widgetQueryCredentials: Set<String> = ["apiKey", "sessionToken"]

    /// The unreserved characters of RFC 3986, the only ones a widget query value carries raw. The
    /// same set the profile widget encodes with.
    private static let widgetQueryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}
