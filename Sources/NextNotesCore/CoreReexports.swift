// Re-export layered domain core modules so umbrella `import NextNotesCore`
// callers continue working while each domain module builds and tests independently.
@_exported import NextNotesAgentCore
@_exported import NextNotesLicensingCore
@_exported import NextNotesSafetyCore
@_exported import NextNotesUXCore
@_exported import NextNotesVoiceCore
