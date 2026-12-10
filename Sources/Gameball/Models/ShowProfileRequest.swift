//
//  ShowProfileRequest.swift
//  Gameball
//

import Foundation

/// Profile display request
public struct ShowProfileRequest {
    public let customerId: String?
    public let openDetail: String?
    public let hideNavigation: Bool?
    public let showCloseButton: Bool?
    public let closeButtonColor: String?
    public let widgetUrlPrefix: String?
    public let mobile: String?
    public let email: String?
    public let lang: String?
    public let widgetContext: WidgetContext?
    public let externalLinkCallback: ((String) -> Void)?
    public let widgetEventCallback: (([String: Any]?) -> Void)?

    /// Initialize profile display request
    /// - Parameters:
    ///   - customerId: Optional customer identifier. When not provided, opens the guest view
    ///   - openDetail: Optional specific section to open (e.g., "achievements", "leaderboard")
    ///   - hideNavigation: Optional flag to hide navigation in widget
    ///   - showCloseButton: Optional flag to show close button (defaults to true)
    ///   - closeButtonColor: Optional close button color as hex string (e.g., "#FF0000", defaults to "#CECECE")
    ///   - widgetUrlPrefix: Optional custom widget URL (currently unused)
    ///   - mobile: Optional customer mobile number
    ///   - email: Optional customer email address
    ///   - lang: Optional 2-letter language code to use for this widget presentation (e.g., "en", "ar"). When not provided, falls back to the SDK's existing language resolution (customer preferred language, then global preferred language, then device locale)
    ///   - widgetContext: Optional widget context for this presentation only; without one, items targeted at a context are hidden
    ///   - externalLinkCallback: Optional handler for links tagged gbExternalBrowser=true; when set, the link is delegated to it instead of being opened by the SDK in the system browser
    ///   - widgetEventCallback: Optional handler that receives widget events as a [type, metadata] dictionary posted via window.WidgetEvent.postEvent
    public init(
        customerId: String? = nil,
        openDetail: String? = nil,
        hideNavigation: Bool? = nil,
        showCloseButton: Bool? = nil,
        closeButtonColor: String? = nil,
        widgetUrlPrefix: String? = nil,
        mobile: String? = nil,
        email: String? = nil,
        lang: String? = nil,
        widgetContext: WidgetContext? = nil,
        externalLinkCallback: ((String) -> Void)? = nil,
        widgetEventCallback: (([String: Any]?) -> Void)? = nil
    ) {
        self.customerId = customerId
        self.openDetail = openDetail
        self.hideNavigation = hideNavigation
        self.showCloseButton = showCloseButton
        self.closeButtonColor = closeButtonColor
        self.widgetUrlPrefix = widgetUrlPrefix
        self.mobile = mobile
        self.email = email
        self.lang = lang
        self.widgetContext = widgetContext
        self.externalLinkCallback = externalLinkCallback
        self.widgetEventCallback = widgetEventCallback
    }
}
