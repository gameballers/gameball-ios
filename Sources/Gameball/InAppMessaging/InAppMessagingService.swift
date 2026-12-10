//
//  InAppMessagingService.swift
//  Gameball
//

import UIKit

/// What the host wants done with a message that is about to display.
public enum GameballDisplayDecision {
    /// Show it now.
    case show
    /// Hold it and retry at the next opportunity — the host is mid-checkout, say.
    case later
    /// Do not show it, and do not retry. The occurrence is spent.
    case discard
}

/// How long the app may sit in the background before returning counts as a new session.
///
/// Thirty seconds, deliberately equal to the default display floor. A message can only display in
/// the foreground, so time-since-last-display is always at least time-spent-in-background —
/// aligning the two guarantees the floor can never suppress a warm session-start message. A lower
/// value reintroduces exactly that gap.
let iamSessionTimeout: TimeInterval = 30

/// The one owner of mutable in-app messaging state.
///
/// Every field below is confined to `queue`. Presentation hops to main; nothing else does. The
/// service is inert until `start()`, and every collaborator is injected so the whole lifecycle can
/// be driven from a fixture with no network, no window and no clock.
final class InAppMessagingService {

    // MARK: - Collaborators

    private let customerId: String
    private let source: MessageSource
    private let presenter: MessagePresenting
    private let analytics: MessageAnalytics
    private let cap: FrequencyCap
    private let cache: CampaignCache
    private let prefetcher: ArtworkPrefetcher
    private let variables: VariableSource
    private let router: MessageActionRouter
    private let now: () -> Date
    private let sessionTimeout: TimeInterval
    /// Backoff for a sync that failed in a way that could plausibly succeed. Empty disables the
    /// retry entirely, which is what a host that never wants a second request would pass.
    private let syncRetryDelays: [TimeInterval]

    /// Runs work after a delay. Injected so tests can fire the floor retry without waiting.
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    /// Whether a floor retry is already booked, so a burst of dismissals books one, not many.
    private var floorRetryScheduled = false
    /// The next-best campaign for the occurrence being presented, promoted to the deferred
    /// stack only once its winner has actually taken the screen. The winner is held by key: every
    /// game carries campaignId 0, so an id would match any game.
    private var runnerUpBehindWinner: (winner: CampaignKey, campaign: InAppMessageCampaign)?
    /// Retries taken for the current session. Reset when a session begins and when a sync lands.
    private var syncAttempt = 0
    /// Counts syncs, so one that lands after a newer one started is dropped.
    private var syncGeneration = 0
    /// Set by a re-sync until a sync lands, which then drops what waits for the old widget context.
    private var widgetContextChanged = false
    /// A session began and no sync has evaluated its start yet; a re-sync that overtakes the session's sync evaluates it instead.
    private var sessionStartPending = false

    // MARK: - State, confined to `queue`

    private let queue = DispatchQueue(label: "co.gameball.inappmessaging.service")
    private let queueKey = DispatchSpecificKey<UInt8>()

    private var started = false
    private var campaigns: [InAppMessageCampaign] = []

    /// Whether the held campaigns came from the cache rather than a live sync.
    ///
    /// Only games care. A message carries its own content, so a cached one is still correct; a
    /// game carries a pointer and fetches its content live, so a cached entry is a promise this
    /// SDK cannot keep — the campaign may have ended, and the widget would answer "this campaign
    /// is not available" to a customer who never asked for it.
    private var campaignsFromCache = false
    /// Games the customer finished since the last successful sync. Not offered again until the
    /// next one, which is where the server rechecks whether they can still play: a sync from
    /// before the play says nothing about that. Held in memory only, because every new session
    /// starts with a sync anyway.
    private var playedSinceSync: Set<CampaignKey> = []
    private var cooldown: TimeInterval = defaultDisplayCooldown
    /// The account's quiet window. `nil` until a sync says otherwise, which is also the
    /// value that means "never suppress on time of day".
    private var quietHours: QuietHours?
    /// Newest last. A stack rather than the specification's single slot (divergence D1): a
    /// deferral is cheap to keep, and losing an older message because a newer one arrived first
    /// is a silent drop nobody can debug.
    private var deferred: [InAppMessageCampaign] = []
    private var backgroundedAt: Date?

    // Per-presentation, reset on every dismissal.
    private var showing: InAppMessageCampaign?
    private var didReportImpression = false
    private var didEngage = false

    // MARK: - Host hooks

    var beforeDisplay: ((GameballInAppMessage) -> GameballDisplayDecision)?
    var onActionHandled: ((GameballInAppMessage, GameballMessageButton?, GameballClickAction) -> Bool)?
    var onMessageSelected: ((GameballInAppMessage) -> Void)?

    init(customerId: String,
         source: MessageSource,
         presenter: MessagePresenting,
         analytics: MessageAnalytics,
         cap: FrequencyCap,
         cache: CampaignCache,
         prefetcher: ArtworkPrefetcher,
         variables: VariableSource,
         router: MessageActionRouter,
         now: @escaping () -> Date = Date.init,
         sessionTimeout: TimeInterval = iamSessionTimeout,
         syncRetryDelays: [TimeInterval] = defaultSyncRetryDelays,
         schedule: ((TimeInterval, @escaping () -> Void) -> Void)? = nil) {
        self.customerId = customerId
        self.source = source
        self.presenter = presenter
        self.analytics = analytics
        self.cap = cap
        self.cache = cache
        self.prefetcher = prefetcher
        self.variables = variables
        self.router = router
        self.now = now
        self.sessionTimeout = sessionTimeout
        self.syncRetryDelays = syncRetryDelays
        let queue = self.queue
        self.schedule = schedule ?? { delay, work in
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
        self.queue.setSpecific(key: queueKey, value: 1)
    }

    // MARK: - Test visibility

    var isStarted: Bool {
        return queue.sync { started }
    }

    var deferredMessages: [InAppMessageCampaign] {
        return queue.sync { deferred }
    }

    /// Drains the queue. Exposed so tests can assert without sleeping.
    func settle() {
        queue.sync {}
    }

    // MARK: - Lifecycle

    func start() {
        perform {
            guard !self.started else { return }
            self.started = true
            self.analytics.load()
            self.beginSession()
        }
    }

    func stop() {
        perform {
            guard self.started else { return }
            self.started = false

            self.analytics.flush()
            self.analytics.dispose()
            self.campaigns = []
            self.deferred = []
            self.playedSinceSync = []
            self.runnerUpBehindWinner = nil
            self.showing = nil
            self.prefetcher.reset()
            self.variables.clear()

            DispatchQueue.main.async { self.presenter.dismiss() }
        }
    }

    /// Discards everything persisted for this customer. Called when the host identifies someone
    /// else, before a service for the new customer is built.
    func resetStoredState() {
        perform {
            self.cap.reset()
            self.cache.clear()
            self.variables.clear()
            self.prefetcher.reset()
            self.deferred = []
            self.runnerUpBehindWinner = nil
        }
    }

    func onSessionStart() {
        perform {
            guard self.started else { return }
            self.beginSession()
        }
    }

    func onForeground() {
        perform {
            guard self.started else { return }
            let wasBackgrounded = self.backgroundedAt
            self.backgroundedAt = nil

            if let since = wasBackgrounded,
               self.now().timeIntervalSince(since) > self.sessionTimeout {
                self.beginSession()
                return
            }
            // A warm resume is not a new session; it is just another chance to show what is held.
            self.retryDeferred()
        }
    }

    func onBackground() {
        perform {
            guard self.started else { return }
            self.backgroundedAt = self.now()
            // Flushed here because the process may not come back.
            self.analytics.flush()
        }
    }

    /// A drawing surface appeared, or the host's widget closed.
    func onDisplayOpportunity() {
        perform {
            guard self.started else { return }
            self.retryDeferred()
        }
    }

    // MARK: - Occurrences

    func onCustomEvent(name: String, properties: [String: Any]) {
        perform {
            guard self.started else { return }
            // Values can change between two events in a session, so the cache is dropped here
            // as well as at the start of every session.
            self.variables.forgetCachedValues()
            self.evaluate(.event(name: name, properties: properties))
        }
    }

    /// A purchase is not a trigger type: it is folded into an event named `purchase` so filters
    /// work on its fields with the same syntax as any other event.
    ///
    /// Exactly one occurrence is produced (divergence D3). Firing both a purchase and a generic
    /// event would let two campaigns display for one act.
    func onPurchase(productId: String,
                    price: Double,
                    currency: String,
                    quantity: Int,
                    properties: [String: Any]?) {
        var folded = properties ?? [:]
        folded["productId"] = productId
        folded["price"] = price
        folded["currency"] = currency
        folded["quantity"] = quantity
        onCustomEvent(name: gameballPurchaseEventName, properties: folded)
    }

    // MARK: - Session

    /// Must run on `queue`.
    /// Asks again for a sync that failed in a way that asking again could fix.
    ///
    /// Deliberately narrow on three axes, because the exposure it covers is itself narrow:
    ///
    /// * **Only retryable failures.** `IAMHTTPClient` already separates 408/429/5xx and transport
    ///   errors from the 4xx that cannot change their answer. That classification was computed,
    ///   carried through two layers, and then read by nothing; this is the thing that reads it.
    /// * **Only when the session has nothing to show.** A cache hit means the session is not dark,
    ///   and retrying then would buy fresher campaigns at the price of a second session-start
    ///   occurrence — which can display a second message for one session start. Staleness is the
    ///   cheaper cost, and the next session clears it.
    /// * **Only twice.** A backend that is down stays down. Past the bound this stops and says so.
    ///
    /// Costs nothing on the happy path: no timer is scheduled when a sync succeeds.
    ///
    /// Must run on `queue`; returns whether a retry was booked.
    private func scheduleSyncRetry(after error: Error, generation: Int) -> Bool {
        guard let syncError = error as? IAMSyncError, case .retryable = syncError else { return false }

        // The cushion. `campaigns` is whatever survived the cache fallback just above.
        guard campaigns.isEmpty else { return false }

        guard syncAttempt < syncRetryDelays.count else {
            iamLog("sync has failed \(syncAttempt + 1) times and the session has no campaigns; "
                 + "leaving it to the next session")
            return false
        }

        let delay = syncRetryDelays[syncAttempt]
        syncAttempt += 1
        let attempt = syncAttempt
        iamLog("sync failed and nothing is cached; retrying in \(delay)s (attempt \(attempt + 1))")

        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.started, generation == self.syncGeneration else { return }
            self.source.fetch(customerId: self.customerId) { [weak self] result in
                self?.perform { self?.applySync(result, generation: generation) }
            }
        }
        return true
    }

    private func beginSession() {
        // A new session starts the count over: the previous session's failures say nothing about
        // this one, and a customer who relaunches after an outage deserves the full allowance.
        syncAttempt = 0

        // Personalisation is resolved per trigger, and a new session is a trigger. Dropping the
        // cache here matters for exactly one case, which is also the common one: a customer who
        // backgrounds the app for longer than the session timeout and comes back. The session
        // timeout is 30s and the value cache lives 60s, so without this the second session is
        // served from the first session's values — and anything earned in between, including on
        // another channel, is invisible. On a cold launch there is nothing cached and this costs
        // nothing.
        variables.forgetCachedValues()

        sessionStartPending = true
        // Issued first so the request is in flight while local state is read: the stored history
        // gates the decision, not the request.
        sync()
        cap.load()
    }

    /// Syncs again for a new widget context: drops what the old one held and cached, keeps history and what still waits, starts no session.
    func resync() {
        perform {
            guard self.started else { return }
            iamLog("widget context changed; syncing again")
            self.campaigns = []
            self.campaignsFromCache = false
            self.cache.clear()
            self.variables.setPersistableTokens([])
            self.syncAttempt = 0
            self.widgetContextChanged = true
            self.sync()
        }
    }

    /// Fetches and applies the campaigns, then evaluates a pending session start. Must run on `queue`.
    private func sync() {
        syncGeneration += 1
        let generation = syncGeneration
        source.fetch(customerId: customerId) { [weak self] result in
            guard let self = self else { return }
            self.perform { self.applySync(result, generation: generation) }
        }
    }

    /// Must run on `queue`.
    private func applySync(_ result: Result<SyncResult, Error>, generation: Int) {
        // A newer sync started meanwhile, for a newer context or session; its answer wins
        guard generation == syncGeneration else { return }

        var retrying = false
        switch result {
        case .success(let value):
            // A successful sync always wins, including an empty one — a customer whose campaigns
            // were switched off must stop seeing them.
            campaigns = value.campaigns
            campaignsFromCache = false
            // The server has rechecked every game it sent: one it still sends may be played again.
            playedSinceSync = []
            cooldown = value.cooldown
            quietHours = value.quietHours
            syncAttempt = 0
            if let payload = value.rawPayload {
                cache.save(payload: payload, customerId: customerId)
            }

        case .failure(let error):
            iamLog("sync failed (\(error)); falling back to the cache")
            // Applied only on failure. That is the backend's rule, and it also removes the race
            // where a slow cache read lands after a fast sync and clobbers fresher campaigns.
            if let cached = cache.load(customerId: customerId, now: now()) {
                campaignsFromCache = true
                campaigns = cached.campaigns
                cooldown = cached.cooldown
                quietHours = cached.quietHours
            }
            retrying = scheduleSyncRetry(after: error, generation: generation)
        }

        if widgetContextChanged {
            widgetContextChanged = false
            dropWaitingNoLongerOffered()
        }

        // Narrow what personalisation may write to disk to the tokens actually referenced.
        var tokens: Set<String> = []
        for campaign in campaigns {
            tokens.formUnion(TokenSubstitution.tokens(in: campaign.message))
        }
        variables.setPersistableTokens(tokens)

        let held = campaigns
        prefetcher.warm(campaigns: held) { [weak self] in
            // A booked retry judges the session start in this answer's place
            guard let self = self, !retrying else { return }
            self.perform {
                // Overtaken while the artwork loaded: the newest answer judges a session start still pending
                guard generation == self.syncGeneration, self.sessionStartPending else { return }
                self.sessionStartPending = false
                self.evaluate(.sessionStart)
            }
        }
    }

    /// What waits was chosen for the old widget context: it stays only if the new sync still offers it. Must run on `queue`.
    private func dropWaitingNoLongerOffered() {
        let offered = Set(campaigns.map { $0.key })
        deferred = deferred.filter { waiting in
            guard offered.contains(waiting.key) else {
                iamLog("dropping deferred \(waiting.key): the new widget context does not offer it")
                return false
            }
            return true
        }
        if let stash = runnerUpBehindWinner, !offered.contains(stash.campaign.key) {
            runnerUpBehindWinner = nil
        }
    }

    // MARK: - Evaluation

    /// Must run on `queue`.
    private func evaluate(_ occurrence: TriggerOccurrence) {
        guard started else { return }
        // Snapshotted before anything displays, and reused for the runner-up below: both
        // campaigns fired on the same occurrence and are judged against the same state.
        // Judged after the winner's impression, the winner's own display would start the
        // floor that rules its runner-up out.
        let capBefore = cap.state

        // Dropped rather than deferred: whatever keeps a game from opening now — a cached set,
        // above all — is lifted only by a later live sync, never by waiting.
        let eligible = campaigns.filter { candidate in
            guard let reason = whyGameCannotOpen(candidate) else { return true }
            iamLog("\(candidate.key) skipped: \(reason)")
            return false
        }

        guard let selected = selectCampaign(occurrence: occurrence,
                                            campaigns: eligible,
                                            capState: capBefore,
                                            now: now(),
                                            cooldown: cooldown,
                                            quietHours: quietHours,
                                            isArtworkReady: { [weak self] campaign in
                                                self?.prefetcher.isReady(campaign) ?? false
                                            }) else {
            return
        }

        // Selection happened, so the host is told about it either way — and told once, because
        // the retry path below does not re-announce.
        notifySelected(selected.message)

        // Asked *before* the host, not after. The hook's contract is "what the host wants done
        // with a message that is about to display", and a message that cannot have the slot is not
        // about to display: consulting anyway runs the host's side effects, discards its answer,
        // and spends a personalisation request, all for a message that was never going to appear.
        guard showing == nil else {
            deferCampaign(selected, because: "another message is showing")
            return
        }

        stashRunnerUp(for: occurrence, behind: selected, among: eligible, capState: capBefore)
        decideThenPresent(selected)
    }

    /// Why a game may not be opened now, or `nil` when it may. Always `nil` for a message.
    ///
    /// A message carries its own content, so a cached one is still correct; a game carries a
    /// pointer and fetches its content live, so a cached entry is a promise this SDK cannot keep.
    /// And a game the customer has finished waits for the next sync to say it may be played
    /// again. Must run on `queue`.
    private func whyGameCannotOpen(_ campaign: InAppMessageCampaign) -> String? {
        guard campaign.message.isWidget else { return nil }
        if campaignsFromCache {
            return "the campaign set came from the cache, and a game must be confirmed live "
                 + "before it is opened"
        }
        if playedSinceSync.contains(campaign.key) {
            return "it was played, and only the next sync can offer it again"
        }
        return nil
    }

    /// Why a game that waited may no longer open, or `nil` when it still may. Always `nil` for a
    /// message.
    ///
    /// A wait can outlast a sync — the deferred stack survives one — so the game is judged
    /// against the campaigns held now, not the set it was selected from: the latest sync must
    /// still carry it, and that entry must not have expired. Must run on `queue`.
    private func whyWaitingGameCannotOpen(_ campaign: InAppMessageCampaign) -> String? {
        guard campaign.message.isWidget else { return nil }
        if let reason = whyGameCannotOpen(campaign) { return reason }
        guard let current = campaigns.first(where: { $0.key == campaign.key }) else {
            return "the latest sync no longer has it"
        }
        return current.hasExpired(at: now()) ? "it has expired" : nil
    }

    /// Picks the next-best campaign for this occurrence and holds it until the winner has
    /// actually taken the screen — `promoteRunnerUp` then puts it on the deferred stack, so
    /// dismissing a High message reveals the Normal one that fired on the same trigger
    /// instead of losing it — which is what the dashboard's copy promises. Only a winner
    /// that displayed earns a runner-up: a winner that was itself
    /// deferred or discarded must not be displaced or doubled by it. Whether the runner-up
    /// may still display when its turn comes is decided then, by the repeat, floor and
    /// quiet-hours checks every retry goes through. Chosen from `eligible`, what the occurrence
    /// itself could open, so it can never be a game the winner's own selection ruled out.
    /// Must run on `queue`.
    private func stashRunnerUp(for occurrence: TriggerOccurrence,
                               behind winner: InAppMessageCampaign,
                               among eligible: [InAppMessageCampaign],
                               capState: CapState) {
        runnerUpBehindWinner = nil
        let others = eligible.filter { $0.key != winner.key }
        guard let runnerUp = selectCampaign(occurrence: occurrence,
                                            campaigns: others,
                                            capState: capState,
                                            now: now(),
                                            cooldown: cooldown,
                                            quietHours: quietHours,
                                            isArtworkReady: { [weak self] campaign in
                                                self?.prefetcher.isReady(campaign) ?? false
                                            }) else { return }
        runnerUpBehindWinner = (winner.key, runnerUp)
    }

    /// Must run on `queue`, once `winner` is on screen.
    private func promoteRunnerUp(behind winner: InAppMessageCampaign) {
        guard let stash = runnerUpBehindWinner, stash.winner == winner.key else { return }
        runnerUpBehindWinner = nil
        deferCampaign(stash.campaign, because: "\(winner.key) took this trigger first")
    }

    /// Consults the host, then acts on the answer.
    ///
    /// Shared by the first evaluation and by every retry. A deferral used to bypass this and
    /// present directly, which honoured `.later` exactly once — so a host that was still busy at
    /// the retry got the message anyway, which is the one thing `.later` exists to prevent.
    ///
    /// Must run on `queue`.
    private func decideThenPresent(_ campaign: InAppMessageCampaign) {
        resolveDecision(for: campaign.message) { [weak self] decision in
            guard let self = self else { return }
            switch decision {
            case .show:
                self.resolveTokensThenPresent(campaign)
            case .later:
                self.runnerUpBehindWinner = nil
                self.deferCampaign(campaign, because: "the host asked to show it later")
            case .discard:
                self.runnerUpBehindWinner = nil
                // Spent, not held: nothing retries, and because the cap is only recorded at
                // impression it is eligible again next session with no manual reset.
                iamLog("\(campaign.key) discarded by the host")
            }
        }
    }

    /// Asks the host, on main, and continues on `queue`.
    ///
    /// Deliberately **not** `DispatchQueue.main.sync`. The host can call `isInAppMessagingStarted`
    /// from main at any moment, which takes `queue.sync` — a synchronous hop the other way would
    /// then deadlock the app outright: main waiting on the queue, the queue waiting on main.
    private func resolveDecision(for message: GameballInAppMessage,
                                 then continuation: @escaping (GameballDisplayDecision) -> Void) {
        guard let hook = beforeDisplay else {
            continuation(.show)
            return
        }
        DispatchQueue.main.async { [weak self] in
            let decision = hook(message)
            self?.perform { continuation(decision) }
        }
    }

    private func notifySelected(_ message: GameballInAppMessage) {
        guard let hook = onMessageSelected else { return }
        DispatchQueue.main.async { hook(message) }
    }

    /// Must run on `queue`.
    private func resolveTokensThenPresent(_ campaign: InAppMessageCampaign) {
        let tokens = TokenSubstitution.tokens(in: campaign.message)
        guard !tokens.isEmpty else {
            present(campaign, message: campaign.message)
            return
        }
        variables.values(neededTokens: tokens) { [weak self] values in
            guard let self = self else { return }
            self.perform {
                let personalised = TokenSubstitution.apply(values: values, to: campaign.message)
                // Applied whatever came back, including nothing: a token still unresolved here is
                // a raw template placeholder, and this is the only thing between it and the screen.
                self.present(campaign, message: TokenSubstitution.clearUnresolved(in: personalised))
            }
        }
    }

    /// Must run on `queue`.
    private func present(_ campaign: InAppMessageCampaign, message: GameballInAppMessage) {
        // The service owns the one-at-a-time rule rather than discovering it from the presenter.
        // Asking the presenter first and reacting to `.alreadyShowing` would mean overwriting the
        // live presentation's accounting before learning it had failed — losing the showing
        // message's impression. The presenter's obstacle stays as a backstop for races.
        guard showing == nil else {
            deferCampaign(campaign, because: "another message is showing")
            return
        }

        let context = PresentationContext(message: message)
        let handlers = PresentationHandlers(
            onShown: { [weak self] in self?.handleShown(campaign) },
            onButtonPressed: { [weak self] button in
                self?.handleClick(campaign, message: message, button: button)
            },
            onMessagePressed: { [weak self] in
                self?.handleClick(campaign, message: message, button: nil)
            },
            onDismissed: { [weak self] in self?.handleDismissed(campaign) },
            onGameCompleted: { [weak self] in self?.handleGameCompleted(campaign) }
        )

        // Set *before* presenting, not after: a view that honours reduce motion reports
        // `didPresent` synchronously from inside `present`, and the impression would be dropped
        // as a stale callback if the accounting were not already in place.
        showing = campaign
        didReportImpression = false
        didEngage = false

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let obstacle = self.presenter.present(context: context, handlers: handlers)
            guard let obstacle = obstacle else {
                self.perform { self.promoteRunnerUp(behind: campaign) }
                return
            }
            self.perform {
                // Safe to clear: nothing else can have been showing, because of the guard above.
                self.showing = nil
                // The winner did not take the screen, so its runner-up is dropped for this fire.
                self.runnerUpBehindWinner = nil
                switch obstacle {
                case .noSurface:
                    self.deferCampaign(campaign, because: "there is no drawing surface yet")
                case .alreadyShowing:
                    self.deferCampaign(campaign, because: "another message is showing")
                case .notMainThread:
                    self.deferCampaign(campaign, because: "presentation was attempted off main")
                case .orientationMismatch:
                    self.deferCampaign(campaign, because: "waiting for a matching orientation")
                }
            }
        }
    }

    // MARK: - Deferral

    /// Must run on `queue`. Deduplicated and moved to the top, so a repeat deferral of the same
    /// campaign does not grow the stack. Deduplicated by key, not by campaignId: every game
    /// carries campaignId 0, so the second game to wait would evict the first.
    private func deferCampaign(_ campaign: InAppMessageCampaign, because reason: String) {
        deferred.removeAll { $0.key == campaign.key }
        deferred.append(campaign)
        iamLog("deferring \(campaign.key): \(reason)")
    }

    /// Must run on `queue`.
    private func retryDeferred() {
        guard started else { return }

        // A waiting game is rechecked before anything else, and every stale one on top is
        // dropped rather than only the first: the opportunity is still unused, so the next
        // candidate is entitled to it.
        while let top = deferred.last, let reason = whyWaitingGameCannotOpen(top) {
            iamLog("dropping deferred \(top.key): \(reason)")
            deferred.removeLast()
        }
        guard let candidate = deferred.last else { return }

        // Re-validated, because the world moved while it waited.
        guard isRepeatEligible(campaign: candidate, capState: cap.state, now: now()) else {
            iamLog("dropping deferred \(candidate.key): it has since been shown")
            deferred.removeLast()
            return
        }
        guard !isWithinFloor(capState: cap.state, now: now(), cooldown: cooldown) else {
            // Kept, not dropped: a message deferred before another displayed must not slip
            // through inside the floor, but it deserves the next opportunity — and that
            // opportunity is booked for the moment the floor lapses, not left to the next
            // dismissal, which for a runner-up behind a quickly dismissed winner could be
            // the rest of the session.
            iamLog("holding deferred \(candidate.key): inside the display floor")
            scheduleFloorRetry()
            return
        }
        // The replay path needs its own gate. A message deferred at 21:59 and released by a
        // dismissal at 22:01 would otherwise be the one thing quiet hours cannot stop.
        // Dropped rather than held, for the same reason the evaluator suppresses instead of
        // deferring: a quiet window is hours long, and a message released at 08:00 would
        // arrive as a non sequitur to whatever it was answering the night before.
        if let quietHours = quietHours, quietHours.contains(now()) {
            iamLog("dropping deferred \(candidate.key): it is now inside quiet hours")
            deferred.removeLast()
            return
        }

        // The same rule as the first evaluation: do not consult the host about a slot that is
        // already taken. Held rather than removed, so the campaign keeps its place in the stack.
        guard showing == nil else {
            iamLog("holding deferred \(candidate.key): another message is showing")
            return
        }

        // Removed before the decision, which is asynchronous: the removal is the claim on this
        // candidate, and `deferCampaign` de-duplicates by campaign key if the host says `.later`
        // again and it goes back on the stack.
        deferred.removeLast()
        decideThenPresent(candidate)
    }

    /// Books one retry for the moment the display floor lapses. Must run on `queue`.
    private func scheduleFloorRetry() {
        guard !floorRetryScheduled, let last = cap.state.lastDisplayAt else { return }
        let remaining = max(0, cooldown - now().timeIntervalSince(last))
        floorRetryScheduled = true
        schedule(remaining) { [weak self] in
            guard let self = self else { return }
            self.perform {
                self.floorRetryScheduled = false
                self.retryDeferred()
            }
        }
    }

    // MARK: - Presentation callbacks

    private func handleShown(_ campaign: InAppMessageCampaign) {
        perform {
            guard self.showing?.key == campaign.key else { return }
            self.didReportImpression = true

            // Recorded here, not at selection: a message deferred or discarded must not burn its
            // slot, and `impressions = clicks + dismissals` only holds if this is the anchor.
            self.cap.recordDisplay(campaign: campaign.key, at: self.now())

            guard !campaign.isTest else {
                iamLog("\(campaign.key) is a test send; reporting nothing")
                return
            }

            // A game campaign is not a message campaign. Engagement is recorded through the
            // challenge flow when the customer plays it, and an event sent here would attribute
            // against a campaign id that is not a message — campaignId is 0 on every game entry.
            // The display history above is still recorded; only the reporting stops.
            guard !campaign.message.isWidget else {
                iamLog("\(campaign.key) displayed; reporting nothing, as engagement is recorded "
                     + "through the challenge flow")
                return
            }
            self.analytics.log(MessageEvent(campaignId: campaign.campaignId,
                                            variationId: campaign.variationId,
                                            dispatchId: campaign.dispatchId,
                                            type: .impression,
                                            occurredAt: self.now()))
        }
    }

    private func handleClick(_ campaign: InAppMessageCampaign,
                             message: GameballInAppMessage,
                             button: GameballMessageButton?) {
        let action = button?.action ?? message.clickAction
        perform {
            self.didEngage = true

            guard let action = action else {
                self.logClick(campaign, buttonId: button?.id, url: nil)
                return
            }

            self.resolveHostHandling(message: message, button: button,
                                     action: action) { [weak self] handled in
                guard let self = self else { return }
                guard !handled else {
                    self.logClick(campaign, buttonId: button?.id, url: nil)
                    return
                }
                // Routing opens browsers and pushes routes, so it belongs on main.
                DispatchQueue.main.async {
                    let url = self.router.perform(action)
                    self.perform { self.logClick(campaign, buttonId: button?.id, url: url) }
                }
            }
        }
    }

    /// Must run on `queue`.
    private func logClick(_ campaign: InAppMessageCampaign, buttonId: String?, url: String?) {
        guard campaign.reportsTelemetry else { return }
        analytics.log(MessageEvent(campaignId: campaign.campaignId,
                                   variationId: campaign.variationId,
                                   dispatchId: campaign.dispatchId,
                                   type: .click,
                                   occurredAt: now(),
                                   buttonId: buttonId,
                                   url: url))
    }

    /// Asks the host whether it handled the action itself. Async for the same deadlock reason as
    /// `resolveDecision`.
    private func resolveHostHandling(message: GameballInAppMessage,
                                     button: GameballMessageButton?,
                                     action: GameballClickAction,
                                     then continuation: @escaping (Bool) -> Void) {
        guard let hook = onActionHandled else {
            continuation(false)
            return
        }
        DispatchQueue.main.async { [weak self] in
            let handled = hook(message, button, action)
            self?.perform { continuation(handled) }
        }
    }

    /// The open game reports that the customer finished it. It stays on screen, on its result,
    /// until they close it; what changes is that it is not offered again before the next sync.
    private func handleGameCompleted(_ campaign: InAppMessageCampaign) {
        perform {
            guard campaign.message.isWidget else { return }
            self.playedSinceSync.insert(campaign.key)
            iamLog("\(campaign.key) was played; it is not offered again until the next sync")
        }
    }

    private func handleDismissed(_ campaign: InAppMessageCampaign) {
        perform {
            let reportDismissal = self.didReportImpression && !self.didEngage

            self.showing = nil
            self.didReportImpression = false
            self.didEngage = false

            if reportDismissal && campaign.reportsTelemetry {
                // Only when shown and not engaged, so the dismissal that follows a tap is not
                // also counted as "shown and ignored".
                self.analytics.log(MessageEvent(campaignId: campaign.campaignId,
                                                variationId: campaign.variationId,
                                                dispatchId: campaign.dispatchId,
                                                type: .dismiss,
                                                occurredAt: self.now()))
            }

            self.retryDeferred()
        }
    }

    // MARK: - Queue

    /// Runs `work` with the queue's exclusivity, inline when already on it.
    ///
    /// The inline case is load-bearing: a stub collaborator answers synchronously from inside a
    /// queue block, and re-dispatching there would order the state change behind a read already
    /// waiting — making a completed presentation look pending.
    private func perform(_ work: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            work()
        } else {
            queue.async(execute: work)
        }
    }
}
