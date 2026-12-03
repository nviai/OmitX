import Foundation

/// The assistant and automation engines behind the UI.
///
/// The views talk to these protocols rather than to the concrete types, so tests can swap in fakes
/// through `Engines`.

// MARK: - Assistant

@MainActor
protocol ChatEngine: AnyObject {
    /// A separate engine for one assistant panel: its own conversation, mode and confirmation sheet.
    ///
    /// Every window has its own panel, so nothing about a conversation may be shared — otherwise
    /// switching one window to Auto would make another window, still showing Propose, delete
    /// without confirmation.
    func makeSession() -> any ChatEngine
    var availability: ChatAvailability { get }
    func refreshAvailability()
    /// Connects the engine to the app. `onPropose` opens the confirmation sheet in Propose mode.
    func bind(state: AppState, onPropose: @escaping ([CleanItem]) -> Void)
    func setMode(_ mode: ChatMode)
    /// Answers one turn. `note` lets the engine report internal events (e.g. the context was reset).
    func respond(to text: String, note: @MainActor (String) -> Void) async throws -> String
    /// Starts a new conversation.
    func reset()
    /// Starts a new conversation seeded with a saved one, so the assistant remembers it.
    /// Returns false when the engine cannot (the UI then says the assistant does not remember).
    func restore(_ messages: [ChatMessage]) -> Bool
}

extension ChatEngine {
    /// Engines that keep no per-conversation state can serve every panel themselves.
    func makeSession() -> any ChatEngine { self }
}

// MARK: - Automation

/// Registration state of the background agent, decoupled from `SMAppService`.
enum AgentState: Equatable, Sendable {
    case enabled
    case disabled
    /// Registered, but not yet approved by the user in System Settings.
    case requiresApproval
    /// Running via `swift run`, without an .app bundle.
    case unavailable

    var isOn: Bool { self == .enabled }
}

@MainActor
protocol AutomationEngine: AnyObject {
    var agentState: AgentState { get }
    func setAgent(_ on: Bool) throws
    func openLoginItemsSettings()
    func requestNotificationPermission() async
    /// Dry-runs a rule; deletes nothing.
    func plan(_ rule: CleanRule, settings: EngineSettings) async -> RulePlan
}

// MARK: - Registry

@MainActor
enum Engines {
    /// Each assistant panel takes its own session from this — see `ChatEngine.makeSession()`.
    static var chat: any ChatEngine = FoundationModelsChat()
    static var automation: any AutomationEngine = LocalAutomationEngine()
}
