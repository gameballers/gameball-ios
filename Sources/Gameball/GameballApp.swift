//
//  GameballApp.swift
//  Gameball
//

import Foundation
import UIKit

/// Main Gameball SDK class with thread-safe singleton pattern
public class GameballApp {

    // MARK: - Singleton

    private static let shared = GameballApp()

    /// Get singleton instance
    public static func getInstance() -> GameballApp {
        return shared
    }

    // MARK: - Internal Bot Style (for UI components)

    /// Shared bot style configuration - used internally by UI components
    /// This is populated during SDK initialization
    static var clientBotStyle: ClientBotStyle?

    // MARK: - Private Properties

    private var isInitialized = false
    private var config: GameballConfig?
    private var customerId: String?
    private var sessionToken: String?
    private weak var presentedWidgetVC: UIViewController?

    private let queue = DispatchQueue(label: "com.gameball.sdk", qos: .utility)
    private let networkManager = NetworkManager.shared()
    private let logger = GameballLogger.shared

    private init() {}

    // MARK: - Public API

    /// Initialize the Gameball SDK
    /// - Parameters:
    ///   - config: SDK configuration
    ///   - completion: Optional completion handler called on main queue
    public func `init`(config: GameballConfig, completion: ((Error?) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self else { return }

            if self.isInitialized && self.config?.apiKey == config.apiKey {
                DispatchQueue.main.async {
                    completion?(nil)
                }
                return
            }

            self.config = config
            if let baseUrl = config.apiPrefix, !baseUrl.isEmpty {
                self.networkManager.registerBaseUrl(baseUrl: baseUrl)
            }

            // Store session token in memory (no persistence)
            self.sessionToken = config.sessionToken

            // Save global preferred language (used by LanguageHelper.resolveLanguage()'s fallback chain)
            // and update GB_Localizator/the network layer's current language to match.
            self.applyGlobalLanguage(config.lang)

            self.networkManager.registerAPIKey(APIKey: config.apiKey)

            // Mark as initialized immediately
            self.isInitialized = true

            // App opens, push taps and influenced opens; safe on every init
            Engagement.shared.start(appGroup: config.appGroup)

            // Fire bot settings request in background (fire-and-forget)
            self.loadBotSettings { _ in
                // Settings loaded in background, no action needed
            }

            DispatchQueue.main.async {
                completion?(nil)
            }
        }
    }

    /// Initialize customer with the SDK
    /// - Parameters:
    ///   - request: Customer initialization request
    ///   - completion: Completion handler with response object or error string
    ///   - sessionToken: Optional session token to override global token
    public func initializeCustomer(_ request: InitializeCustomerRequest,
                                   completion: @escaping (InitializeCustomerResponse?, String?) -> Void,
                                   sessionToken: String? = nil) {
        queue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async {
                    completion(nil, nil)
                }
                return
            }

            guard self.isInitialized else {
                DispatchQueue.main.async {
                    completion(nil, ServiceError.notInitialized.description)
                }
                return
            }

            // Set session token if provided, otherwise set to nil
            self.sessionToken = sessionToken

            // Another customer's pushes must never credit this customer's opens
            if UserDefaults.standard.string(forKey: UserDefaultsKeys.customerId.rawValue) != request.customerId {
                Engagement.shared.clearReceivedPushes()
            }

            self.customerId = request.customerId
            UserDefaults.standard.set(request.customerId, forKey: UserDefaultsKeys.customerId.rawValue)

            // In-app messaging: additive and guarded. No-op unless startInAppMessaging ran.
            InAppMessagingCoordinator.shared.notifyCustomerChanged(request.customerId)

            // Save customer preferred language if provided
            if let preferredLanguage = request.customerAttributes?.preferredLanguage,
               !preferredLanguage.isEmpty {
                UserDefaults.standard.set(LanguageHelper.normalizeLanguage(preferredLanguage), forKey: UserDefaultsKeys.customerPreferredLanguage.rawValue)
            }

            self.networkManager.initializeCustomer(
                request: request,
                sessionToken: self.sessionToken,
                completion: { response, error in
                    DispatchQueue.main.async {
                        completion(response, error?.description)
                    }
                }
            )
        }
    }

    /// Show profile widget with automatic presentation
    /// - Parameters:
    ///   - request: Profile display request
    ///   - presentationStyle: Modal presentation style (default: .fullScreen)
    ///   - sessionToken: Optional session token to override global token
    public func showProfile(_ request: ShowProfileRequest, presentationStyle: UIModalPresentationStyle = .fullScreen, sessionToken: String? = nil) {
        // Set session token if provided (on background queue for thread safety)
        queue.async { [weak self] in
            self?.sessionToken = sessionToken
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }

            guard self.isInitialized, let config = self.config else {
                print("Error: SDK not initialized")
                return
            }

            // Resolve language using priority order (explicit request.lang takes precedence)
            let resolvedLanguage = LanguageHelper.resolveLanguage(override: request.lang)

            let viewController = self.prepareProfileViewController(
                apiKey: config.apiKey,
                customerId: request.customerId,
                lang: resolvedLanguage,
                openDetail: request.openDetail,
                hideNavigation: request.hideNavigation,
                showCloseButton: request.showCloseButton,
                closeButtonColor: request.closeButtonColor,
                widgetUrlPrefix: request.widgetUrlPrefix,
                mobile: request.mobile,
                email: request.email,
                widgetContext: request.widgetContext,
                externalLinkCallback: request.externalLinkCallback,
                widgetEventCallback: request.widgetEventCallback,
                sessionToken: self.sessionToken
            )

            viewController.modalPresentationStyle = presentationStyle

            // One profile at a time: presenting over an open one would stack a second
            if let shown = self.presentedWidgetVC, shown.presentingViewController != nil {
                print("Gameball: showProfile ignored, the profile is already shown")
                return
            }

            // The front-most controller, not the root: UIKit refuses to present from a controller
            // that is already presenting, so a profile opened from a modal screen never appeared
            MessageActionRouter.topmostViewController()?.present(viewController, animated: true)
            self.presentedWidgetVC = viewController

            // showProfile opens a webview (never hits the backend), so it is invisible server-side — log it here.
            // Full request as-is (externalLinkCallback omitted — not serializable).
            self.logger.log("sdk.showProfile", params: GameballLogger.compact([
                "customerId": request.customerId,
                "openDetail": request.openDetail,
                "hideNavigation": request.hideNavigation,
                "showCloseButton": request.showCloseButton,
                "closeButtonColor": request.closeButtonColor,
                "widgetUrlPrefix": request.widgetUrlPrefix,
                "mobile": request.mobile,
                "email": request.email,
                "lang": request.lang,
                "widgetContext": request.widgetContext?.toJson()
            ]))
        }
    }

    /// Dismisses the currently shown profile widget. No-op when nothing is shown. Counterpart to showProfile.
    public func hideProfile() {
        DispatchQueue.main.async { [weak self] in
            guard let vc = self?.presentedWidgetVC, vc.presentingViewController != nil else { return }
            vc.dismiss(animated: true)
        }
    }

    /// Changes the SDK's global language on demand, without re-calling `init`. Affects everything
    /// that isn't overridden per-call: future `showProfile` presentations that don't pass their own
    /// `lang`, and `initializeCustomer`/`sendEvent` requests.
    /// A `showProfile` call with an explicit `lang` still takes precedence over this for that one
    /// presentation — this only changes the fallback used when no per-call override is given.
    /// Also becomes the customer's preferred language and is synced to the last initialized customer's profile.
    /// - Parameter lang: A supported language code (e.g. "en", "ar"). Any other code falls back to "en".
    public func setLanguage(_ lang: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let language = self.applyGlobalLanguage(lang)

            // Customer language is read before the global one, so set it too
            UserDefaults.standard.set(language, forKey: UserDefaultsKeys.customerPreferredLanguage.rawValue)

            guard self.isInitialized,
                  let customerId = UserDefaults.standard.string(forKey: UserDefaultsKeys.customerId.rawValue),
                  let request = try? InitializeCustomerRequest(
                      customerId: customerId,
                      customerAttributes: CustomerAttributes(preferredLanguage: language)
                  ) else { return }

            // Pass the current session token: initializeCustomer replaces the stored one
            self.initializeCustomer(request, completion: { _, _ in }, sessionToken: self.sessionToken)
        }
    }

    /// Handle a tap on a push notification, called from the host app's own notification handler
    /// with the notification's payload (e.g. `userInfo` from `userNotificationCenter(_:didReceive:)` —
    /// FCM flattens its data payload to the top level there).
    ///
    /// Returns `true` when the notification is a Gameball one. When it also carries a click token,
    /// the tap is reported to Gameball to count the campaign click; the optional `completion`
    /// receives that report's result.
    ///
    /// A tap is counted once per app process (by click token, else FCM's message id): calling this
    /// again for the same tap returns `true` and reports nothing more. Neither the tapped push nor
    /// the app open the tap causes ever counts as an influenced open.
    /// - Parameter payload: The notification's data payload.
    /// - Parameter completion: Optional callback receiving whether the report succeeded.
    /// - Parameter sessionToken: Optional session token for this request.
    ///                           If provided, overrides the global sessionToken.
    ///                           If not provided, nullifies the global sessionToken.
    @discardableResult
    public func handlePushClick(_ payload: [AnyHashable: Any], completion: ((Bool) -> Void)? = nil, sessionToken: String? = nil) -> Bool {
        guard let push = GameballPush(payload: payload) else {
            return false
        }

        // Set session token if provided, otherwise set to nil
        let isInitialized = queue.sync { () -> Bool in
            self.sessionToken = sessionToken
            return self.config != nil
        }

        guard isInitialized else {
            completion?(false)
            return true
        }

        // Logged, and reported as clicked when it carries a click token. The same tap reaching the
        // SDK twice counts once: a repeat reports nothing and succeeds.
        if !Engagement.shared.onTap(push, sessionToken: sessionToken, completion: completion) {
            completion?(true)
        }
        return true
    }

    // MARK: - Configuration Access

    public var currentConfig: GameballConfig? {
        return queue.sync {
            return config
        }
    }

    /// The widget host the host app configured, if any.
    ///
    /// Internal: in-app messaging composes its own widget url and has no caller to take a
    /// per-call prefix from, so it reads the configured one here.
    internal var configuredWidgetUrlPrefix: String? { config?.widgetUrlPrefix }

    public var currentCustomerId: String? {
        return queue.sync {
            return customerId
        }
    }

    public var initialized: Bool {
        return queue.sync {
            return isInitialized
        }
    }

    /// The session token in use. Internal: in-app messaging's widget url and the reports the SDK
    /// makes on its own (an influenced open) have no caller to take one from.
    internal var currentSessionToken: String? {
        return queue.sync {
            return sessionToken
        }
    }


    // MARK: - Private Implementation

    /// Persists `lang` as the SDK-wide preferred language (for `LanguageHelper.resolveLanguage()`'s
    /// fallback chain) and updates `GB_Localizator`/the network layer's current language in the
    /// same call, so the two never drift apart the way the close-button bug happened when only
    /// one of the two was kept in sync. Backs the public `setLanguage(_:)`. Must be called on `queue`.
    @discardableResult
    private func applyGlobalLanguage(_ lang: String) -> String {
        let code = LanguageHelper.normalizeLanguage(lang)

        UserDefaults.standard.set(code, forKey: UserDefaultsKeys.globalPreferredLanguage.rawValue)

        let language: Languages = (code == "ar") ? .arabic : .english
        self.networkManager.setLanguage(language: language)
        return code
    }

    private func loadBotSettings(completion: @escaping (Error?) -> Void) {
        // Use only the path - the base URL is added automatically by the URL extension
        let path = APIEndPoints.getBotStyle
        let params: [String: Any] = ["c": "mobile"]
        networkManager.load(path: path, method: RequestMethod.GET, params: params, modelType: GetClientBotStyleResponse.self) { (data, error) in
            if data != nil {
                GameballApp.clientBotStyle = (data as? GetClientBotStyleResponse)?.response
                self.networkManager.clientBotSettings = true
            }
            completion(error)
        }
    }

    private func prepareProfileViewController(
        apiKey: String,
        customerId: String?,
        lang: String,
        openDetail: String?,
        hideNavigation: Bool?,
        showCloseButton: Bool?,
        closeButtonColor: String?,
        widgetUrlPrefix: String?,
        mobile: String?,
        email: String?,
        widgetContext: WidgetContext?,
        externalLinkCallback: ((String) -> Void)?,
        widgetEventCallback: (([String: Any]?) -> Void)?,
        sessionToken: String?
    ) -> UIViewController {
        var bundle: Bundle?
        #if COCOAPODS
            bundle = Bundle(for: GB_WEBVIEWWIDGETViewController.self)
        #else
            bundle = Bundle.module
        #endif

        let viewController = GB_WEBVIEWWIDGETViewController(nibName: String(describing: GB_WEBVIEWWIDGETViewController.self), bundle: bundle)
        viewController.APIKEY = apiKey
        viewController.customerId = customerId
        viewController.color = GameballApp.clientBotStyle?.botMainColor
        viewController.lang = lang
        viewController.openDetail = openDetail
        viewController.hideNavigation = hideNavigation
        viewController.showCloseBtn = showCloseButton ?? true
        viewController.closeButtonColor = closeButtonColor
        viewController.pullToDismiss = false
        viewController.widgetApiPrefix = widgetUrlPrefix
        viewController.mobile = mobile
        viewController.email = email
        viewController.widgetContext = widgetContext?.toJson()
        viewController.externalLinkCallback = externalLinkCallback
        viewController.widgetEventCallback = widgetEventCallback
        viewController.sessionToken = sessionToken

        return viewController
    }
}

// MARK: - Convenience Extensions

extension GameballApp {

    /// Quick SDK initialization
    public func `init`(apiKey: String, language: String, completion: ((Error?) -> Void)? = nil) {
        let config = GameballConfig(apiKey: apiKey, lang: language)
        self.`init`(config: config, completion: completion)
    }


    /// Send event
    /// - Parameters:
    ///   - event: Event to send
    ///   - completion: Completion handler with success flag and error string
    ///   - sessionToken: Optional session token to override global token
    public func sendEvent(_ event: Event, completion: @escaping (Bool, String?) -> Void, sessionToken: String? = nil) {
        queue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async {
                    completion(false, nil)
                }
                return
            }

            guard self.isInitialized else {
                DispatchQueue.main.async {
                    completion(false, ServiceError.notInitialized.description)
                }
                return
            }

            // Set session token if provided, otherwise set to nil
            self.sessionToken = sessionToken

            self.networkManager.sendEvent(event: event, sessionToken: self.sessionToken) { success, error in
                DispatchQueue.main.async {
                    completion(success, error?.description)
                }
            }

            // In-app messaging: additive and guarded. No-op unless startInAppMessaging ran.
            InAppMessagingCoordinator.shared.notifyEvents(event.events)
        }
    }

}
