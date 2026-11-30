import Testing
@testable import JarvisClient

@Test func voiceProcessingIsWantedOnlyWhenEveryOutputIsTheIPhonesOwn() {
    #expect(LiveEchoCancellation.wanted(outputs: [.builtInSpeaker]))
    #expect(LiveEchoCancellation.wanted(outputs: [.builtInReceiver]))
    #expect(!LiveEchoCancellation.wanted(outputs: [.external]))
    #expect(!LiveEchoCancellation.wanted(outputs: [.builtInSpeaker, .external]))
    #expect(!LiveEchoCancellation.wanted(outputs: []))
}

@Test func aRouteChangeRebuildsOnlyWhenTheSettingWouldChangeOrANewDeviceMayBeHidden() {
    // AirPods leaving: the speaker needs echo cancellation.
    #expect(LiveEchoCancellation.needsRebuild(voiceProcessing: false, outputs: [.builtInSpeaker], newDevice: false))
    #expect(!LiveEchoCancellation.needsRebuild(voiceProcessing: false, outputs: [.external], newDevice: true))
    // Wired headphones show up even under voice processing.
    #expect(LiveEchoCancellation.needsRebuild(voiceProcessing: true, outputs: [.external], newDevice: true))
    // AirPods connecting stay hidden behind the speaker while voice processing holds the route.
    #expect(LiveEchoCancellation.needsRebuild(voiceProcessing: true, outputs: [.builtInSpeaker], newDevice: true))
    #expect(!LiveEchoCancellation.needsRebuild(voiceProcessing: true, outputs: [.builtInSpeaker], newDevice: false))
}
