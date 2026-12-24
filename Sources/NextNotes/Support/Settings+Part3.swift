import AppKit
import Foundation
import NextNotesCore
import Observation

extension Settings {
    /// Check ownership before a fixture changes any preference.
    var usesHarnessPreferencesForTesting: Bool {
        AppStorageEnvironment.isIsolated && defaults === SelfTestHarnessDefaults.suite
            && defaults !== UserDefaults.standard
    }

    enum Keys {
        static let moduleDictationEnabled = "moduleDictationEnabled"
        static let moduleMeetingsEnabled = "moduleMeetingsEnabled"
        static let pushToTalkKey = "pushToTalkKey"
        static let commandModeEnabled = "commandModeEnabled"
        static let commandModeKey = "commandModeKey"
        static let cleanupEnabled = "cleanupEnabled"
        static let soundEnabled = "soundEnabled"
        static let engine = "engine"
        static let dictationLanguage = "dictationLanguage"
        static let cleanupEngine = "cleanupEngine"
        static let cleanupFixesGrammar = "cleanupFixesGrammar"
        static let cleanupTone = "cleanupTone"
        static let cleanupFormatsLists = "cleanupFormatsLists"
        static let cleanupContext = "cleanupContext"
        static let cleanupSkipsModelWhenBusy = "cleanupSkipsModelWhenBusy"
        /// The key `ScreenContextStore` wrote before this moved onto `Settings`. Unchanged on
        /// purpose: a renamed key is a silently reset preference.
        static let screenContextEnabled = "screenContextEnabled"
        static let legacySmartCleanup = "smartCleanup"
        static let compareMode = "compareMode"
        static let llmMetalEnabled = "llmMetalEnabled"
        static let hudPlacement = "hudPlacement"
        static let switchAwayBehavior = "switchAwayBehavior"
        static let dictationHistoryRetention = "dictationHistoryRetention"
        static let autoSendEnabled = "autoSendEnabled"
        static let autoSendApps = "autoSendApps"
        static let dictionaryLearning = "dictionaryLearning"
        static let dictionaryReviewDismissedFingerprint = "dictionaryReviewDismissedFingerprint"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let googleSource = "googleSource"
        static let meetingsKeepAudio = "meetingsKeepAudio"
        static let meetingsDiarize = "meetingsDiarize"
        static let meetingsDiarizeOfferDismissed = "meetingsDiarizeOfferDismissed"
        static let meetingsFinalPass = "meetingsFinalPass"
        static let meetingLiveUnderstanding = "meetingLiveUnderstanding"
        static let meetingsDeleteAudioAfterNotes = "meetingsDeleteAudioAfterNotes"
        static let notesAutoGenerate = "notesAutoGenerate"
        static let notesRelatedContext = "notesRelatedContext"
        static let agentModelProvider = "agentModelProvider"
        static let openRouterNotesModelID = "openRouterNotesModelID"
        static let openRouterAgentModelID = "openRouterAgentModelID"
        static let openRouterNotesContextTokens = "openRouterNotesContextTokens"
        static let openRouterAgentContextTokens = "openRouterAgentContextTokens"
        static let openRouterModelReasons = "openRouterModelReasons"
        static let meetingsAutoRecord = "meetingsAutoRecord"
        static let meetingLeadMinutes = "meetingLeadMinutes"
        static let meetingAutoRecordOverrides = "meetingAutoRecordOverrides"
        static let callDetectionEnabled = "callDetectionEnabled"
        static let callDetectionAutoRecord = "callDetectionAutoRecord"
        static let callAppAnswers = "callAppAnswers"
        static let callAppsSeen = "callAppsSeen"
        static let callAnswersOwnerMigrationV1 = "callAnswersOwnerMigrationV1"
        static let calendarEventKitEnabled = "calendarEventKitEnabled"
        static let calendarGoogleEnabled = "calendarGoogleEnabled"
        static let googleClientID = "googleClientID"
        static let googleClientSecret = "googleClientSecret"
        static let googleCalendarIDs = "googleCalendarIDs"
        static let agentEnabled = "agentEnabled"
        static let imessageEnabled = "imessageEnabled"
        static let agentAutoRunReadTools = "agentAutoRunReadTools"
        static let agentLiveDuringMeeting = "agentLiveDuringMeeting"
        static let voiceWakeEnabled = "voiceWakeEnabled"
        static let agentVoiceIdentifier = "agentVoiceIdentifier"
        static let agentVoiceEngine = "agentVoiceEngine"
        static let agentPersonaEnabled = PersonaStore.enabledDefaultsKey
        static let agentMemoryEnabled = MemorySnapshotCache.enabledDefaultsKey
        static let agentMemoryReviewModel = MemoryReviewModelChoice.defaultsKey
        static let agentSessionIdleMinutes = AgentSessionBoundary.idleDefaultsKey
        static let agentSchedulesEnabled = "agentSchedulesEnabled"
        static let agentQuietHoursStart = "agentQuietHoursStart"
        static let agentQuietHoursEnd = "agentQuietHoursEnd"
        static let agentNativeToolCalling = "agentNativeToolCalling"
        static let agentRoutineSpeech = "agentRoutineSpeech"
        static let agentLaunchAtLogin = "agentLaunchAtLogin"
        static let knowledgeIndexEnabled = KnowledgeIndexSettings.enabledKey
        static let knowledgeIncludeConversations = KnowledgeIndexSettings.includeConversationsKey
        static let knowledgeIncludeDictation = KnowledgeIndexSettings.includeDictationKey
        static let knowledgeIncludeRoutines = KnowledgeIndexSettings.includeRoutinesKey
        static let knowledgeEmbedder = KnowledgeIndexSettings.embedderKey
        static let knowledgeAgentToolsEnabled = KnowledgeToolGate.enabledKey
        static let knowledgeGraphEnabled = KnowledgeIndexSettings.graphKey
        static let knowledgeGraphCloudConsent = KnowledgeIndexSettings.graphCloudConsentKey
        static let visionCloudConsent = "visionCloudConsent"
        static let agentPocketVoice = "agentPocketVoice"
        static let wakePhrase = "wakePhrase"
        static let wakeSensitivity = "wakeSensitivity"
        static let listenWhileSleeping = "listenWhileSleeping"
        static let agentShortcutEnabled = "agentShortcutEnabled"
        static let agentShortcut = "agentShortcut"
        static let agentBackend = "agentBackend"
        static let agentResponsiveness = "agentResponsiveness"
        static let acpBackendID = "acpBackendID"
        static let agentAutoSearchFiles = "agentAutoSearchFiles"
        static let agentAllowComputerControl = "agentAllowComputerControl"
        static let composioEnabled = "composioEnabled"
        static let composioAPIKey = "composioAPIKey"
        static let composioURL = "composioURL"
        static let composioAllowlist = "composioAllowlist"
        static let mcpServersJSON = "mcpServersJSON"
    }

    var cleanupPreferences: CleanupPreferences {
        CleanupPreferences(
            tone: cleanupTone,
            formatsLists: cleanupFormatsLists,
            context: cleanupContext
        )
    }
}
