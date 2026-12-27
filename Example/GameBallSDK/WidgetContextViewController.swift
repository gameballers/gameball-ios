//
//  WidgetContextViewController.swift
//  GameBallSDK_Example
//
//  Tries the 4.2.0 widget context: showProfile, startInAppMessaging and setInAppMessagingWidgetContext.
//

import UIKit
import Gameball

final class WidgetContextViewController: UIViewController {

    private let defaults = UserDefaults.standard
    private let stack = UIStackView()
    private let pairsStack = UIStackView()
    private let preview = UILabel()
    private let logView = UILabel()

    private lazy var apiKey = field("API key", pref: "wc.apiKey")
    private lazy var apiPrefix = field("API prefix (blank = production)", pref: "wc.apiPrefix")
    private lazy var widgetUrlPrefix = field("Widget URL prefix (blank = production)", pref: "wc.widgetUrlPrefix")
    private lazy var customerId = field("Customer ID", pref: "wc.customerId", fallback: "widget-context-test")

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Widget context (4.2.0)"
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))

        let scroll = UIScrollView()
        scroll.keyboardDismissMode = .interactive
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -16)
        ])

        stack.addArrangedSubview(heading("Setup"))
        [apiKey, apiPrefix, widgetUrlPrefix, customerId].forEach { stack.addArrangedSubview($0) }
        stack.addArrangedSubview(button("Init and initialize customer") { [weak self] in self?.initialize() })

        stack.addArrangedSubview(heading("Widget context"))
        pairsStack.axis = .vertical
        pairsStack.spacing = 8
        stack.addArrangedSubview(pairsStack)
        let saved = defaults.dictionary(forKey: "wc.pairs") as? [String: String]
        if let saved = saved, !saved.isEmpty {
            saved.keys.sorted().forEach { addPair($0, saved[$0] ?? "") }
        } else {
            addPair("branch", "cairo")
        }
        stack.addArrangedSubview(button("Add a pair") { [weak self] in self?.addPair("", "") })
        preview.numberOfLines = 0
        preview.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        stack.addArrangedSubview(preview)

        stack.addArrangedSubview(heading("Calls"))
        stack.addArrangedSubview(button("showProfile with this context") { [weak self] in self?.showProfile() })
        stack.addArrangedSubview(button("startInAppMessaging with this context") { [weak self] in self?.startMessaging() })
        stack.addArrangedSubview(button("setInAppMessagingWidgetContext(this context)") { [weak self] in
            self?.setContext(self?.widgetContext())
        })
        stack.addArrangedSubview(button("setInAppMessagingWidgetContext(nil)") { [weak self] in self?.setContext(nil) })
        stack.addArrangedSubview(button("stopInAppMessaging") { [weak self] in
            GameballApp.getInstance().stopInAppMessaging()
            self?.log("stopInAppMessaging")
        })

        stack.addArrangedSubview(heading("Log"))
        logView.numberOfLines = 0
        logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        stack.addArrangedSubview(logView)
        updatePreview()
    }

    // MARK: - Calls

    private func initialize() {
        let key = text(apiKey), id = text(customerId)
        guard !key.isEmpty, !id.isEmpty else { return log("Enter an API key and a customer ID first") }
        let config = GameballConfig(apiKey: key, lang: "en",
                                    apiPrefix: text(apiPrefix).isEmpty ? nil : text(apiPrefix),
                                    widgetUrlPrefix: text(widgetUrlPrefix).isEmpty ? nil : text(widgetUrlPrefix))
        GameballApp.getInstance().`init`(config: config) { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let error = error { return self.log("init failed: \(error.localizedDescription)") }
                self.log("init done")
                do {
                    let request = try InitializeCustomerRequest(customerId: id)
                    GameballApp.getInstance().initializeCustomer(request) { _, error in
                        DispatchQueue.main.async {
                            self.log(error == nil ? "initializeCustomer(\(id)) succeeded" : "initializeCustomer(\(id)) failed: \(error!)")
                        }
                    }
                } catch {
                    self.log("initializeCustomer failed: \(error)")
                }
            }
        }
    }

    private func showProfile() {
        let context = widgetContext()
        GameballApp.getInstance().showProfile(ShowProfileRequest(customerId: text(customerId),
                                                                 showCloseButton: true,
                                                                 widgetContext: context))
        log("showProfile with \(describe(context))")
    }

    private func startMessaging() {
        let context = widgetContext()
        GameballApp.getInstance().startInAppMessaging(customerId: text(customerId), widgetContext: context)
        log("startInAppMessaging with \(describe(context)); started=\(GameballApp.getInstance().isInAppMessagingStarted)")
    }

    private func setContext(_ context: WidgetContext?) {
        GameballApp.getInstance().setInAppMessagingWidgetContext(context)
        log("setInAppMessagingWidgetContext(\(describe(context)))")
    }

    // MARK: - Pairs

    /// The pairs on screen as a WidgetContext; nil when every row is blank.
    private func widgetContext() -> WidgetContext? {
        let entries = readPairs()
        return entries.isEmpty ? nil : WidgetContext(entries)
    }

    private func readPairs() -> [String: String] {
        var out: [String: String] = [:]
        for case let row as UIStackView in pairsStack.arrangedSubviews {
            guard let k = row.arrangedSubviews[0] as? UITextField, let v = row.arrangedSubviews[1] as? UITextField else { continue }
            let key = (k.text ?? "").trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { out[key] = (v.text ?? "").trimmingCharacters(in: .whitespaces) }
        }
        return out
    }

    private func describe(_ context: WidgetContext?) -> String {
        guard context != nil else { return "no context" }
        return json(readPairs())
    }

    private func json(_ values: [String: String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func addPair(_ key: String, _ value: String) {
        let row = UIStackView()
        row.spacing = 8
        row.distribution = .fill
        let k = field("key", pref: nil, fallback: key)
        let v = field("value", pref: nil, fallback: value)
        [k, v].forEach { $0.addTarget(self, action: #selector(pairsChanged), for: .editingChanged) }
        let remove = UIButton(type: .system, primaryAction: UIAction(title: "Remove") { [weak self, weak row] _ in
            row?.removeFromSuperview()
            self?.updatePreview()
        })
        remove.setContentHuggingPriority(.required, for: .horizontal)
        row.addArrangedSubview(k)
        row.addArrangedSubview(v)
        row.addArrangedSubview(remove)
        k.widthAnchor.constraint(equalTo: v.widthAnchor).isActive = true
        pairsStack.addArrangedSubview(row)
        updatePreview()
    }

    @objc private func pairsChanged() { updatePreview() }

    private func updatePreview() {
        let pairs = readPairs()
        defaults.set(pairs, forKey: "wc.pairs")
        preview.text = pairs.isEmpty ? "Sends no context" : "Sends \(json(pairs))"
    }

    // MARK: - Views

    private func log(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        logView.text = "\(f.string(from: Date()))  \(line)\n" + (logView.text ?? "")
    }

    private func text(_ field: UITextField) -> String {
        (field.text ?? "").trimmingCharacters(in: .whitespaces)
    }

    private func field(_ placeholder: String, pref: String?, fallback: String = "") -> UITextField {
        let f = UITextField()
        f.placeholder = placeholder
        f.borderStyle = .roundedRect
        f.autocapitalizationType = .none
        f.autocorrectionType = .no
        f.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        if let pref = pref {
            f.text = defaults.string(forKey: pref) ?? fallback
            f.addAction(UIAction { [weak self, weak f] _ in self?.defaults.set(f?.text, forKey: pref) }, for: .editingChanged)
        } else {
            f.text = fallback
        }
        return f
    }

    private func heading(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .preferredFont(forTextStyle: .headline)
        return l
    }

    private func button(_ title: String, _ action: @escaping () -> Void) -> UIButton {
        var c = UIButton.Configuration.tinted()
        c.title = title
        let b = UIButton(configuration: c, primaryAction: UIAction { _ in action() })
        b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        return b
    }

    @objc private func close() { dismiss(animated: true) }
}
