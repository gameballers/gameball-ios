//
//  ViewController.swift
//  Gameball
//
//  Created by Mahmoud Tarek on 29/07/2023.
//  Updated for v3.2.0 with widget event channel and dismissal controls
//  Updated for v4.0.0 with in-app messaging and purchase logging
//

import UIKit
import Gameball
import UserNotifications

class ViewController: UIViewController {

    // MARK: - Outlets

    @IBOutlet weak var launchWidgetBtn: UIButton!
    @IBOutlet weak var launchGuestWidgetBtn: UIButton!
    @IBOutlet weak var trackEventBtn: UIButton!

    @IBOutlet weak var apiKeyTextField: UITextField!
    @IBOutlet weak var apiUrlTextField: UITextField!
    @IBOutlet weak var widgetUrlTextField: UITextField!
    @IBOutlet weak var customerIdTextField: UITextField!
    @IBOutlet weak var langTextField: UITextField!
    @IBOutlet weak var shopTextField: UITextField!
    @IBOutlet weak var platformTextField: UITextField!
    @IBOutlet weak var openDetailTextField: UITextField!
    @IBOutlet weak var customerAttributesTextView: UITextView!
    @IBOutlet weak var hideNavigationSwitch: UISwitch!

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
    }

    private func setupUI() {
        // Disable buttons until SDK is initialized
        launchWidgetBtn.isEnabled = false
        // Not connected in Main.storyboard, so it may be nil
        launchGuestWidgetBtn?.isEnabled = true // Guest mode doesn't require initialization
        trackEventBtn.isEnabled = false

        // Set placeholder values for demo
        apiKeyTextField.placeholder = "Enter your API Key"
        customerIdTextField.placeholder = "Enter Customer ID"
        langTextField.placeholder = "en"
        shopTextField.placeholder = "Optional"
        platformTextField.placeholder = "iOS"
        openDetailTextField.placeholder = "rewards, achievements, etc."

        // Widget context (v4.2.0+): showProfile and in-app messaging with a context
        let widgetContextBtn = UIButton(type: .system, primaryAction: UIAction(title: "Widget context") { [weak self] _ in
            self?.present(UINavigationController(rootViewController: WidgetContextViewController()), animated: true)
        })
        widgetContextBtn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(widgetContextBtn)
        NSLayoutConstraint.activate([
            widgetContextBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            widgetContextBtn.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16)
        ])
    }

    // MARK: - Actions

    @IBAction func didTapInitSDK(_ sender: UIButton) {
        guard let apiKey = apiKeyTextField.text, !apiKey.isEmpty else {
            displayAlert(title: "Error", message: "Please enter API Key")
            return
        }

        guard let customerId = customerIdTextField.text, !customerId.isEmpty else {
            displayAlert(title: "Error", message: "Please enter Customer ID")
            return
        }

        // Step 1: Initialize SDK with GameballConfig
        let config = GameballConfig(
            apiKey: apiKey,
            lang: langTextField.text?.isEmpty == false ? langTextField.text! : "en",
            platform: platformTextField.text?.isEmpty == false ? platformTextField.text : nil,
            shop: shopTextField.text?.isEmpty == false ? shopTextField.text : nil,
            apiPrefix: apiUrlTextField.text?.isEmpty == false ? apiUrlTextField.text : nil
        )

        // Initialize SDK (completion is optional in v3.1.0+)
        GameballApp.getInstance().`init`(config: config) { [weak self] error in
            guard let self = self else { return }

            if let error = error {
                DispatchQueue.main.async {
                    self.displayAlert(title: "SDK Init Failed", message: error.localizedDescription)
                }
                return
            }

            print("✅ SDK initialized successfully")

            // Step 2: Initialize Customer with throwing initializer
            self.initializeCustomer(customerId: customerId)
        }
    }

    private func initializeCustomer(customerId: String) {
        // Parse customer attributes from text view
        let attributes = parseCustomerAttributes()

        do {
            // Create InitializeCustomerRequest with throwing initializer
            let request = try InitializeCustomerRequest(
                customerId: customerId,
                deviceToken: "fcm_token_here",  // Optional - for push notifications
                pushProvider: .firebase,        // Optional - .firebase or .huawei
                customerAttributes: attributes, // Optional
                referralCode: nil,              // Optional
                email: "customer@example.com",  // Optional
                mobile: "1234567890"            // Optional
            )

            // Send initialization request
            GameballApp.getInstance().initializeCustomer(request) { [weak self] response, errorMessage in
                guard let self = self else { return }

                DispatchQueue.main.async {
                    if let errorMessage = errorMessage {
                        self.displayAlert(title: "Customer Init Failed", message: errorMessage)
                    } else {
                        print("✅ Customer initialized successfully")
                        if let gameballId = response?.gameballId {
                            print("Gameball ID: \(gameballId)")
                        }

                        // Enable buttons after successful initialization
                        self.launchWidgetBtn.isEnabled = true
                        self.trackEventBtn.isEnabled = true

                        // Step 3 (v4.0.0+): Start in-app messaging for the identified customer.
                        // The view controller is the delegate (see the extension below); the SDK
                        // holds it weakly. Messages are drawn above the app, so no view is needed.
                        GameballApp.getInstance().inAppMessagingDelegate = self
                        GameballApp.getInstance().startInAppMessaging()
                    }
                }
            }
        } catch GameballError.emptyCustomerId {
            displayAlert(title: "Validation Error", message: "Customer ID cannot be empty")
        } catch GameballError.missingDeviceToken {
            displayAlert(title: "Validation Error", message: "Device token required when push provider is set")
        } catch GameballError.missingPushProvider {
            displayAlert(title: "Validation Error", message: "Push provider required when device token is set")
        } catch {
            displayAlert(title: "Error", message: error.localizedDescription)
        }
    }

    @IBAction func didTapLaunchWidget(_ sender: UIButton) {
        guard let customerId = customerIdTextField.text, !customerId.isEmpty else {
            displayAlert(title: "Error", message: "Please enter Customer ID")
            return
        }

        // Create ShowProfileRequest (non-throwing in v3.1.1+)
        let profileRequest = ShowProfileRequest(
            customerId: customerId,
            openDetail: openDetailTextField.text?.isEmpty == false ? openDetailTextField.text : nil,
            hideNavigation: hideNavigationSwitch.isOn,
            showCloseButton: true,
            closeButtonColor: "#FF6B6B",  // Custom color
            widgetUrlPrefix: widgetUrlTextField.text?.isEmpty == false ? widgetUrlTextField.text : nil,
            // v3.2.0: receive events posted by the widget as a [type, metadata] dictionary
            widgetEventCallback: { event in
                guard let event = event else { return }
                let type = event["type"] as? String ?? ""
                let metadata = event["metadata"] as? [String: Any] ?? [:]
                print("🎯 Widget event: \(type) — \(metadata)")
            }
        )

        // Show profile widget
        GameballApp.getInstance().showProfile(profileRequest, presentationStyle: .fullScreen)
    }

    @IBAction func didTapLaunchGuestWidget(_ sender: UIButton) {
        // FIXED in v3.1.1: Guest Mode - No customer ID required!
        let guestRequest = ShowProfileRequest(
            openDetail: openDetailTextField.text?.isEmpty == false ? openDetailTextField.text : nil,
            hideNavigation: hideNavigationSwitch.isOn,
            showCloseButton: true,
            closeButtonColor: "#4CAF50"  // Green color for guest mode
        )

        // Show profile widget in guest mode
        GameballApp.getInstance().showProfile(guestRequest, presentationStyle: .fullScreen)

        displayAlert(
            title: "Guest Mode",
            message: "Opening widget in guest mode - no authentication required!"
        )
    }

    @IBAction func didTapTrackEvent(_ sender: UIButton) {
        guard let customerId = customerIdTextField.text, !customerId.isEmpty else {
            displayAlert(title: "Error", message: "Please enter Customer ID")
            return
        }

        do {
            // Create Event with throwing initializer
            let event = try Event(
                events: [
                    "purchase": [
                        "amount": 100.00,
                        "currency": "USD",
                        "product_id": "prod_123",
                        "category": "electronics",
                        "quantity": 2,
                        "discount": 10.00,
                        "payment_method": "credit_card"
                    ]
                ],
                customerId: customerId,
                mobile: "1234567890",           // Optional
                email: "customer@example.com"   // Optional
            )

            // Send event
            GameballApp.getInstance().sendEvent(event) { [weak self] success, errorMessage in
                guard let self = self else { return }

                DispatchQueue.main.async {
                    if success {
                        self.displayAlert(title: "Success", message: "Event sent successfully!")
                    } else if let errorMessage = errorMessage {
                        self.displayAlert(title: "Event Failed", message: errorMessage)
                    }
                }
            }
        } catch GameballError.emptyCustomerId {
            displayAlert(title: "Validation Error", message: "Customer ID cannot be empty")
        } catch GameballError.emptyEvents {
            displayAlert(title: "Validation Error", message: "Events dictionary cannot be empty")
        } catch {
            displayAlert(title: "Error", message: error.localizedDescription)
        }
    }

    // MARK: - Helper Methods

    private func parseCustomerAttributes() -> CustomerAttributes? {
        guard let text = customerAttributesTextView.text,
              !text.isEmpty,
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let json = object as? [String: Any] else {
            return nil
        }

        // Create CustomerAttributes from JSON
        return CustomerAttributes(
            displayName: json["displayName"] as? String,
            firstName: json["firstName"] as? String,
            lastName: json["lastName"] as? String,
            email: json["email"] as? String,
            gender: json["gender"] as? String,
            mobile: json["mobile"] as? String,
            dateOfBirth: json["dateOfBirth"] as? String,
            joinDate: json["joinDate"] as? String,
            preferredLanguage: json["preferredLanguage"] as? String,
            customAttributes: json["customAttributes"] as? [String: String],
            additionalAttributes: json["additionalAttributes"] as? [String: String]
        )
    }

    private func displayAlert(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - Simple Usage Examples
// These methods demonstrate common SDK usage patterns

extension ViewController {

    // EXAMPLE 1: Simple Customer Initialization
    func example_simpleCustomerInit() {
        do {
            let request = try InitializeCustomerRequest(
                customerId: "customer_123",
                email: "user@example.com"
            )

            GameballApp.getInstance().initializeCustomer(request) { response, error in
                if let error = error {
                    print("❌ Error: \(error)")
                } else {
                    print("✅ Customer initialized: \(response?.gameballId ?? "")")
                }
            }
        } catch {
            print("❌ Validation error: \(error)")
        }
    }

    // EXAMPLE 2: Customer with Attributes
    func example_customerWithAttributes() {
        do {
            let attributes = CustomerAttributes(
                displayName: "John Doe",
                firstName: "John",
                lastName: "Doe",
                mobile: "1234567890",
                customAttributes: ["tier": "gold", "city": "New York"]
            )

            let request = try InitializeCustomerRequest(
                customerId: "customer_456",
                customerAttributes: attributes,
                email: "john@example.com"
            )

            GameballApp.getInstance().initializeCustomer(request) { response, error in
                if let error = error {
                    print("❌ Error: \(error)")
                } else {
                    print("✅ Customer with attributes initialized")
                }
            }
        } catch {
            print("❌ Validation error: \(error)")
        }
    }

    // EXAMPLE 3: Track Purchase Event
    func example_trackPurchase() {
        do {
            let event = try Event(
                events: [
                    "purchase": [
                        "amount": 99.99,
                        "currency": "USD",
                        "product_id": "prod_123"
                    ]
                ],
                customerId: "customer_123"
            )

            GameballApp.getInstance().sendEvent(event) { success, error in
                if success {
                    print("✅ Purchase event tracked")
                } else {
                    print("❌ Error: \(error ?? "Unknown")")
                }
            }
        } catch {
            print("❌ Validation error: \(error)")
        }
    }

    // EXAMPLE 4: Track Custom Event
    func example_trackCustomEvent() {
        do {
            let event = try Event(
                events: [
                    "video_watched": [
                        "video_id": "vid_789",
                        "duration": 120,
                        "category": "tutorial"
                    ]
                ],
                customerId: "customer_123"
            )

            GameballApp.getInstance().sendEvent(event) { success, error in
                print(success ? "✅ Event tracked" : "❌ Failed: \(error ?? "")")
            }
        } catch {
            print("❌ Validation error: \(error)")
        }
    }

    // EXAMPLE 5: Show Authenticated Profile Widget
    func example_showAuthenticatedProfile() {
        let request = ShowProfileRequest(
            customerId: "customer_123",
            showCloseButton: true,
            closeButtonColor: "#4CAF50"
        )

        GameballApp.getInstance().showProfile(request, presentationStyle: .fullScreen)
    }

    // EXAMPLE 6: Show Guest Profile Widget (v3.1.1+)
    func example_showGuestProfile() {
        let request = ShowProfileRequest(
            showCloseButton: true,
            closeButtonColor: "#FF6B6B"
        )

        GameballApp.getInstance().showProfile(request, presentationStyle: .pageSheet)
    }

    // EXAMPLE 7: Conditional Widget Display
    func example_conditionalWidget() {
        // Check if user is logged in
        if let customerId = UserDefaults.standard.string(forKey: "customerId") {
            // Show authenticated widget
            let request = ShowProfileRequest(customerId: customerId)
            GameballApp.getInstance().showProfile(request)
        } else {
            // Show guest mode widget
            let guestRequest = ShowProfileRequest()
            GameballApp.getInstance().showProfile(guestRequest)
        }
    }

    // EXAMPLE 8: Initialize with Push Notifications
    func example_initWithPushNotifications(fcmToken: String) {
        do {
            let request = try InitializeCustomerRequest(
                customerId: "customer_123",
                deviceToken: fcmToken,
                pushProvider: .firebase
            )

            GameballApp.getInstance().initializeCustomer(request) { response, error in
                print(error == nil ? "✅ Push enabled" : "❌ Error: \(error ?? "")")
            }
        } catch {
            print("❌ Validation error: \(error)")
        }
    }

    // EXAMPLE 9: Initialize with Referral Code
    func example_initWithReferral(referralCode: String) {
        do {
            let request = try InitializeCustomerRequest(
                customerId: "customer_789",
                referralCode: referralCode,
                email: "newuser@example.com"
            )

            GameballApp.getInstance().initializeCustomer(request) { response, error in
                print(error == nil ? "✅ Referral applied" : "❌ Error: \(error ?? "")")
            }
        } catch {
            print("❌ Validation error: \(error)")
        }
    }

    // EXAMPLE 10: SDK with Session Token (v3.1.0+)
    func example_initWithSessionToken() {
        let config = GameballConfig(
            apiKey: "your_api_key",
            lang: "en",
            sessionToken: "your_session_token"
        )

        GameballApp.getInstance().`init`(config: config) { error in
            print(error == nil ? "✅ SDK initialized with token" : "❌ Error: \(error?.localizedDescription ?? "")")
        }
    }

    // EXAMPLE 11: Override Session Token per Request
    func example_overrideSessionToken() {
        do {
            let request = try InitializeCustomerRequest(
                customerId: "customer_123"
            )

            // Override global session token for this specific request
            GameballApp.getInstance().initializeCustomer(
                request,
                completion: { response, error in
                    print("✅ Request completed with custom token")
                },
                sessionToken: "custom_token_for_this_request"
            )
        } catch {
            print("❌ Error: \(error)")
        }
    }

    // EXAMPLE 12: Show Widget with Specific Section
    func example_showWidgetSection() {
        let request = ShowProfileRequest(
            customerId: "customer_123",
            openDetail: "rewards", // Opens directly to rewards section
            showCloseButton: true
        )

        GameballApp.getInstance().showProfile(request, presentationStyle: .fullScreen)
    }

    // EXAMPLE 13: Receive Widget Events (v3.2.0+)
    func example_widgetEvents() {
        let request = ShowProfileRequest(
            customerId: "customer_123",
            widgetEventCallback: { event in
                guard let event = event else { return }                 // nil = malformed payload
                let type = event["type"] as? String                              // e.g. "gameCompleted"
                let metadata = event["metadata"] as? [String: Any] ?? [:]

                switch type {
                case "gameCompleted":
                    let hasWon = metadata["hasWon"] as? Bool ?? false
                    let rewardType = metadata["rewardType"] as? String       // "Default", "Bonus", "NoReward"…
                    let discountType = metadata["discountType"] as? String   // "FreeShipping", "Percentage"… (nil if not a coupon win)
                    let rewardName = metadata["rewardName"] as? String       // localized display name
                    let campaignType = metadata["campaignType"] as? String   // "spinTheWheel", "scratchCard"…
                    let campaignId = metadata["campaignId"] as? String              // "90340"
                    print("🎮 Game completed — won: \(hasWon), reward: \(rewardType ?? "-"), discount: \(discountType ?? "-"), campaign: \(campaignType ?? "-") #\(campaignId ?? "-")")
                default:
                    print("🎯 Widget event: \(type ?? "")")
                }
            }
        )

        GameballApp.getInstance().showProfile(request, presentationStyle: .fullScreen)
    }

    // EXAMPLE 14: Dismiss the Widget Programmatically (v3.2.0+)
    func example_hideProfile() {
        // Host-initiated dismiss — e.g. on logout. No-op when nothing is shown.
        GameballApp.getInstance().hideProfile()
    }

    // EXAMPLE 15: Language Control (v3.3.0+)
    func example_languageControl() {
        // Per-call: present this one widget in Arabic, regardless of the global language
        let request = ShowProfileRequest(
            customerId: "customer_123",
            lang: "ar"
        )
        GameballApp.getInstance().showProfile(request, presentationStyle: .fullScreen)

        // Global: switch the SDK language on demand — no re-init needed.
        // Future showProfile calls without a per-call lang use this.
        GameballApp.getInstance().setLanguage("ar")
    }

    // EXAMPLE 16: Report a Push Notification Tap (v3.3.0+)
    // Call from your notification handler, e.g. userNotificationCenter(_:didReceive:withCompletionHandler:)
    // As of v4.1.0 a tap counts once: calling this again for the same tap returns true and reports nothing.
    func example_handlePushClick(_ userInfo: [AnyHashable: Any]) {
        let isGameball = GameballApp.getInstance().handlePushClick(userInfo) { reported in
            print(reported ? "✅ Push click reported" : "❌ Push click report failed")
        }

        if !isGameball {
            // Not a Gameball notification — run your own handling.
        }
    }

    // EXAMPLE 17: In-App Messaging (v4.0.0+)
    func example_inAppMessaging() {
        let gameball = GameballApp.getInstance()

        // Console logs explaining why each campaign was shown or skipped.
        // On by default in DEBUG builds; set to true to see them in a release build.
        GameballInAppMessagingLogging = true

        // Optional: set a delegate (held weakly — keep your own strong reference)
        gameball.inAppMessagingDelegate = self

        // Uses the customer from initializeCustomer. Can be called before it;
        // messaging starts as soon as a customer is identified.
        gameball.startInAppMessaging()

        // Or name the customer explicitly:
        // gameball.startInAppMessaging(customerId: "customer_123")

        // Game campaigns (v4.1.0+) open over the app on their own trigger through the same
        // call: nothing more to integrate.

        print("In-app messaging started: \(gameball.isInAppMessagingStarted)")
    }

    // EXAMPLE 18: Log a Purchase (v4.0.0+)
    func example_logPurchase() {
        // Sends a `purchase` event to Gameball, whether or not in-app messaging has started.
        // While it is running, the same event triggers purchase campaigns.
        do {
            try GameballApp.getInstance().logPurchase(customerId: "customer_123",
                                                      productId: "sku-001",
                                                      price: 49.99,
                                                      currency: "USD",
                                                      quantity: 2,
                                                      properties: ["source": "app"]) { success, error in
                if success {
                    print("✅ Purchase logged")
                } else {
                    print("❌ Error: \(error ?? "Unknown")")
                }
            }
        } catch {
            print("❌ Validation error: \(error)")
        }
    }

    // EXAMPLE 19: Stop In-App Messaging on Logout (v4.0.0+)
    func example_stopInAppMessaging() {
        // Dismisses any message on screen, sends pending analytics and clears state.
        GameballApp.getInstance().stopInAppMessaging()
    }

    // EXAMPLE 20: Record Arriving Pushes for Influenced Opens (v4.1.0+)
    // Belongs in a Notification Service Extension's didReceive(_:withContentHandler:), not in the app.
    // Enable the same App Group for the app and the extension, and pass it to GameballConfig(appGroup:).
    // The extension only runs for pushes sent with mutable-content: 1.
    func example_handlePushReceived(_ request: UNNotificationRequest,
                                    contentHandler: @escaping (UNNotificationContent) -> Void) {
        GameballApp.handlePushReceived(request.content.userInfo, appGroup: "group.com.example.app")
        // Never changes or delays the notification: hand it back as usual.
        contentHandler(request.content)
    }
}

// MARK: - In-App Messaging Delegate (v4.0.0+)
// Every method has a default, so implement only what you need.

extension ViewController: GameballInAppMessagingDelegate {

    // Called immediately before a message would display.
    // Return .later to hold it for the next opportunity, or .discard to drop it.
    func gameballShouldDisplay(_ message: GameballInAppMessage) -> GameballDisplayDecision {
        return .show
    }

    // Return true when you handled the tap yourself; the SDK then does nothing further.
    // `button` is nil for a tap on the message surface.
    func gameballDidHandleAction(_ message: GameballInAppMessage,
                                button: GameballMessageButton?,
                                action: GameballClickAction) -> Bool {
        return false
    }

    // Called for every message selected, whatever happens to it next.
    func gameballDidSelectMessage(_ message: GameballInAppMessage) {
        print("📬 In-app message selected: \(message.id)")
    }

    // Called for a `navigate` action. `route` is a bare name with no leading slash.
    func gameballShouldNavigate(route: String, arguments: [String: Any]?) {
        print("➡️ Navigate to \(route) with \(arguments ?? [:])")
    }
}
