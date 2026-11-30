import EarqCore
import Foundation
import Testing

@Test func pinkLoudnessIncludesPreampTiltAndAveragesStereoPower() throws {
    let flat = Profile(name: "flat", preampDb: -7.5)
    let a = try #require(ProfileStore.dspDescriptor(flat, preampDb: flat.preampDb))
    #expect(abs((try #require(EQMath.loudnessDb(a))) + 7.5) < 1e-9)

    // Well above its corner a high shelf is effectively a constant +6 dB gain.
    // Boost only the left ear; with unity right ear the expected power gain is (4 + 1)/2.
    let boost = Band(id: "left", type: .highshelf, fcHz: 1, gainDb: 6, q: 0.707, channel: .left)
    var profile = Profile(name: "left", bands: [boost])
    let b = try #require(ProfileStore.dspDescriptor(profile, preampDb: 0))
    #expect(abs((try #require(EQMath.loudnessDb(b))) - 3.96) < 0.03)

    profile.bands[0].enabled = false
    profile.tilt = Tilt(db: 6)
    let c = try #require(ProfileStore.dspDescriptor(profile, preampDb: 0))
    let d = try #require(ProfileStore.dspDescriptor(Profile(name: "tilt", tilt: profile.tilt), preampDb: 0))
    let tilted = try #require(EQMath.loudnessDb(c))
    #expect(tilted > 0.1)
    #expect(tilted == EQMath.loudnessDb(d))
}
